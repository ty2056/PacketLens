import Foundation
import Network
import Security
import os.log

/// 一条已解密的 HTTP 连接：解析请求 → 转发上游 → 抓取响应 → 回写客户端。
final class HTTPSession {

    private let connection: NWConnection
    private let host: String
    private let port: Int
    private let scheme: String
    private let queue = DispatchQueue(label: "com.zaka.packetlens.session.\(UUID().uuidString)")

    private var inboundBuffer = Data()
    private var busy = false
    private var closed = false

    // 当前请求上下文
    private var currentFlow: CapturedFlow?
    private var currentMethod: String = "GET"
    private var currentPath: String = "/"
    private var currentHead: HTTPParser.Head?
    private var currentRequestBody = Data()
    private var upstream: NWConnection?

    private var responseBuffer = Data()
    private var responseHead: HTTPParser.Head?
    private var responseBodyLength: HTTPParser.BodyLength = .none

    init(connection: NWConnection, host: String, port: Int, scheme: String, initialBuffer: Data, alreadyStarted: Bool = false) {
        self.connection = connection
        self.host = host
        self.port = port
        self.scheme = scheme
        self.inboundBuffer = initialBuffer
        self.alreadyStarted = alreadyStarted
    }

    private let alreadyStarted: Bool

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.receive()
                self.drain()
            case .failed:
                // TLS 握手失败最常见的原因：CA 没被信任，或 App 做了证书固定。
                // 记一笔，同一域名连挂三次就自动改走直通，别把人家 App 彻底掐死。
                if self.scheme == "https" {
                    TLSFrontendManager.shared.markFailure(self.host)
                }
                self.shutdown()
            case .cancelled:
                self.shutdown()
            default:
                break
            }
        }

        if alreadyStarted {
            // 连接已由上游 session 启动，直接开始读写
            receive()
            drain()
        } else {
            connection.start(queue: queue)
        }

        // 握手完成却一直没请求上来：多半是客户端拒了我们的证书（用户还没装 CA），
        // 十秒后补记一次失败。
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self else { return }
            if self.scheme == "https", self.currentHead == nil, !self.busy, !self.closed {
                TLSFrontendManager.shared.markFailure(self.host)
            }
        }
    }

    // MARK: - 读取客户端

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.inboundBuffer.append(data)
                self.drain()
            }
            if isComplete || error != nil {
                self.closed = true
                if !self.busy {
                    self.shutdown()
                }
                return
            }
            self.receive()
        }
    }

    // MARK: - 请求解析

    private func drain() {
        guard !busy, !closed else { return }

        // 客户端无视 ALPN 硬发 HTTP/2 前言：这一路我们解析不了，
        // 直接把这个域名标记成直通，免得它从此一直打不开。
        if inboundBuffer.starts(with: Data("PRI * HTTP/2.0".utf8)) {
            TLSFrontendManager.shared.markFailure(host)
            shutdown()
            return
        }

        guard let head = HTTPParser.parseHead(from: inboundBuffer) else { return }

        let parts = head.startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { shutdown(); return }

        let method = String(parts[0]).uppercased()
        var target = String(parts[1])

        // absolute-form（明文代理场景）
        if target.lowercased().hasPrefix("http://") || target.lowercased().hasPrefix("https://") {
            if let url = URL(string: target) {
                target = url.path.isEmpty ? "/" : url.path
                if let q = url.query { target += "?" + q }
            }
        }

        var body = Data()
        var consumed = head.headLength

        switch HTTPParser.bodyLength(for: head, isResponse: false, requestMethod: method) {
        case .none:
            break
        case .fixed(let n):
            guard inboundBuffer.count >= head.headLength + n else { return }
            body = inboundBuffer.subdata(in: head.headLength..<(head.headLength + n))
            consumed = head.headLength + n
        case .chunked:
            let rest = inboundBuffer.subdata(in: head.headLength..<inboundBuffer.count)
            guard let parsed = HTTPParser.parseChunked(from: rest) else { return }
            body = parsed.body
            consumed = head.headLength + parsed.consumed
        case .untilClose:
            return
        }

        let rawRequest = inboundBuffer.subdata(in: 0..<consumed)
        inboundBuffer.removeSubrange(0..<consumed)

        currentMethod = method
        currentPath = target
        currentHead = head
        currentRequestBody = body

        var flow = CapturedFlow(scheme: scheme, host: host, port: port, path: target, method: method)
        flow.requestHeaders = head.headers
        flow.requestBody = body.isEmpty ? nil : body
        currentFlow = flow

        busy = true
        forward(rawRequest: rawRequest, head: head)
    }

    // MARK: - 转发上游

    private func forward(rawRequest: Data, head: HTTPParser.Head) {
        let params: NWParameters

        if scheme == "https" {
            let tlsOptions = NWProtocolTLS.Options()
            // 抓包工具的常规取舍：上游证书不阻断，但记录
            sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in
                complete(true)
            }, queue)
            sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
            sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 15
            params = NWParameters(tls: tlsOptions, tcp: tcp)
        } else {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 15
            params = NWParameters(tls: nil, tcp: tcp)
        }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            finishWithError("端口无效")
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        upstream = conn
        responseBuffer = Data()
        responseHead = nil

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                let rewritten = self.rewriteRequestHead(head)
                var payload = rewritten
                if !self.currentRequestBody.isEmpty {
                    payload.append(self.currentRequestBody)
                }
                conn.send(content: payload, completion: .contentProcessed { error in
                    if error != nil {
                        self.finishWithError("发送请求失败")
                        return
                    }
                    self.readResponse(conn)
                })
            case .failed(let error):
                self.finishWithError("连接上游失败: \(error.localizedDescription)")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// 改写请求头：去掉代理相关头、统一 Accept-Encoding 便于解压
    private func rewriteRequestHead(_ head: HTTPParser.Head) -> Data {
        var out = Data(head.startLine.utf8)
        out.append(Data("\r\n".utf8))

        var wroteEncoding = false
        for h in head.headers {
            let lower = h.name.lowercased()
            if lower == "proxy-connection" || lower == "proxy-authorization" { continue }
            if lower == "accept-encoding" {
                out.append(Data("Accept-Encoding: gzip, deflate\r\n".utf8))
                wroteEncoding = true
                continue
            }
            out.append(Data("\(h.name): \(h.value)\r\n".utf8))
        }
        if !wroteEncoding {
            out.append(Data("Accept-Encoding: gzip, deflate\r\n".utf8))
        }
        out.append(Data("\r\n".utf8))
        return out
    }

    // MARK: - 读响应

    private func readResponse(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131072) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, !data.isEmpty {
                self.responseBuffer.append(data)
                if self.tryCompleteResponse(final: false) { return }
            }

            if isComplete || error != nil {
                if !self.tryCompleteResponse(final: true) {
                    self.finishWithError(error?.localizedDescription ?? "连接提前关闭")
                }
                return
            }
            self.readResponse(conn)
        }
    }

    /// 尝试拼出完整响应
    @discardableResult
    private func tryCompleteResponse(final: Bool) -> Bool {
        if responseHead == nil {
            guard let head = HTTPParser.parseHead(from: responseBuffer) else {
                return false
            }
            responseHead = head
            responseBodyLength = HTTPParser.bodyLength(for: head, isResponse: true, requestMethod: currentMethod)
        }

        guard let head = responseHead else { return false }
        let headLen = head.headLength

        var body = Data()
        var complete = false

        switch responseBodyLength {
        case .none:
            complete = true
        case .fixed(let n):
            if responseBuffer.count >= headLen + n {
                body = responseBuffer.subdata(in: headLen..<(headLen + n))
                complete = true
            }
        case .chunked:
            let rest = responseBuffer.subdata(in: headLen..<responseBuffer.count)
            if let parsed = HTTPParser.parseChunked(from: rest) {
                body = parsed.body
                complete = true
            }
        case .untilClose:
            if final {
                body = responseBuffer.subdata(in: headLen..<responseBuffer.count)
                complete = true
            }
        }

        guard complete else { return false }

        deliverResponse(head: head, body: body)
        return true
    }

    // MARK: - 交付

    private func deliverResponse(head: HTTPParser.Head, body: Data) {
        let rawBody = body
        let encoding = head.value("content-encoding")
        let decoded = ContentDecoder.decode(rawBody, encoding: encoding)

        // 回写给客户端：原样，不能动一个字节
        var out = Data(head.startLine.utf8)
        out.append(Data("\r\n".utf8))
        for h in head.headers {
            out.append(Data("\(h.name): \(h.value)\r\n".utf8))
        }
        out.append(Data("\r\n".utf8))
        out.append(rawBody)

        connection.send(content: out, completion: .contentProcessed { _ in })

        // 记录
        if var flow = currentFlow {
            flow.statusCode = HTTPParser.statusCode(from: head.startLine)
            flow.responseHeaders = head.headers.filter {
                let l = $0.name.lowercased()
                return l != "content-encoding" && l != "transfer-encoding" && l != "content-length"
            }
            if !decoded.isEmpty {
                flow.responseBody = decoded
                flow.responseHeaders.append(HeaderPair(name: "Content-Length", value: "\(decoded.count)"))
            }
            flow.status = .completed
            flow.finishedAt = Date()
            if encoding != nil {
                flow.note = "已解压 (\(encoding!))"
            }
            FlowStore.shared.write(flow)
            FlowStore.shared.notifyUpdate()
        }

        upstream?.cancel()
        upstream = nil
        currentFlow = nil
        responseHead = nil
        responseBuffer = Data()
        busy = false

        if !inboundBuffer.isEmpty {
            drain()
        }
    }

    private func finishWithError(_ message: String) {
        os_log("session error: %{public}@", log: mitmLog, type: .error, message)

        if var flow = currentFlow {
            flow.status = .failed
            flow.errorMessage = message
            flow.finishedAt = Date()
            FlowStore.shared.write(flow)
            FlowStore.shared.notifyUpdate()
        }

        let body = Data("PacketLens: \(message)".utf8)
        var resp = Data("HTTP/1.1 502 Bad Gateway\r\n".utf8)
        resp.append(Data("Content-Type: text/plain; charset=utf-8\r\n".utf8))
        resp.append(Data("Content-Length: \(body.count)\r\n".utf8))
        resp.append(Data("Connection: close\r\n\r\n".utf8))
        resp.append(body)

        connection.send(content: resp, completion: .contentProcessed { [weak self] _ in
            self?.shutdown()
        })

        upstream?.cancel()
        upstream = nil
        currentFlow = nil
        busy = false
    }

    private func shutdown() {
        upstream?.cancel()
        upstream = nil
        connection.cancel()
    }
}
