import Foundation
import Network
import os.log

/// 一条已解密的 HTTP 连接：**流式**转发，逐字节对齐上下游分帧。
///
/// 为什么是流式而不是「整条收完再发」：
/// 整条缓冲有三个致命后果——大文件会顶爆扩展内存、SSE/长轮询永远等不到结束、
/// 以及最要命的「解码了 body 却保留了 chunked 头」。流式转发天然绕开这三件事。
///
/// 三条硬规则：
/// 1. chunked 响应：原始 chunk 字节原样转发，客户端看到的分帧是合法的；
/// 2. 无长度响应：一直转发到上游 EOF，然后主动给客户端送 EOF，不让它干等；
/// 3. 固定长度响应：按 Content-Length 计数转发，多出来的字节留给下一条响应（keep-alive）。
final class HTTPSession {

    // MARK: - 不可变

    private let client: NWConnection
    private let host: String
    private let port: Int
    private let scheme: String
    private let alreadyStarted: Bool
    private let queue: DispatchQueue

    /// 单条记录最多留这么多字节供界面展示。
    /// 原来是 1 MB —— 一个页面十几条响应就是十几 MB 常驻内存，而 Network Extension
    /// 进程的内存上限只有十几 MB 量级，很容易被系统直接掐掉（现象：VPN 还显示已连接，
    /// 但扩展已经不响应、代理也不监听了）。收到 256 KB 足够看清 JSON / 小页面的内容。
    private let captureLimit = 256 * 1024
    /// 请求体上限（超过就放弃这条）
    private let maxRequestBody = 4 * 1024 * 1024

    // MARK: - 客户端状态

    private var started = false
    private var clientClosed = false
    private var clientGone = false
    private var busy = false
    private var inbound = Data()
    private var gotFirstRequest = false

    // MARK: - 当前请求

    private var flow: CapturedFlow?
    private var reqMethod = "GET"
    private var reqKeepAlive = true
    private var reqWantsUpgrade = false
    private var sentContinue = false

    // MARK: - 上游

    private var upstream: NWConnection?
    private var upstreamKey = ""
    private var upstreamUsable = false
    private var upstreamRetried = false
    private var pendingRequest: Data?

    // MARK: - 响应

    private var respBuffer = Data()
    private var respHead: HTTPParser.Head?
    private var respFraming: HTTPParser.BodyFraming = .none
    private var respRemaining = 0
    private var respScanner: HTTPParser.ChunkedScanner?
    private var respRaw = Data()
    private var respTruncated = false
    private var respKeepAlive = true
    private var respDone = false
    private var pipeMode = false

    // MARK: - 生命周期

    init(connection: NWConnection,
         host: String,
         port: Int,
         scheme: String,
         initialBuffer: Data,
         alreadyStarted: Bool = false,
         queue sharedQueue: DispatchQueue? = nil) {
        self.client = connection
        self.host = host
        self.port = port
        self.scheme = scheme
        self.alreadyStarted = alreadyStarted
        self.inbound = initialBuffer
        // 连接的回调队列由 start(queue:) 决定且不能中途更换。
        // 明文 HTTP 是「别的对象先 start 了这条连接再交给这里」，所以必须把那个队列传进来，
        // 否则客户端回调和上游回调会落在两个队列上，状态就成竞态了。
        self.queue = sharedQueue ?? DispatchQueue(label: "com.zaka.packetlens.session.\(UUID().uuidString)")
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.begin()
            case .failed(let error):
                // 握手就失败：CA 没被信任、或者目标 App 做了证书固定。
                // 记一笔，同一域名再挂一次就自动转直通，先保住人家的网。
                self.recordHandshakeFailure(error.localizedDescription)
                self.clientGone = true
                self.closeUpstream()
            case .cancelled:
                self.clientGone = true
                self.closeUpstream()
            default:
                break
            }
        }

        if alreadyStarted {
            queue.async { [weak self] in self?.begin() }
        } else {
            client.start(queue: queue)
        }
    }

    private func begin() {
        guard !started, !clientGone else { return }
        started = true
        receiveFromClient()
        pump()

        // 握完手却一个请求都没上来：多半是客户端把我们的证书拒了。
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self else { return }
            guard !self.gotFirstRequest, !self.clientGone, self.scheme == "https" else { return }
            self.recordHandshakeFailure("握手后无请求")
            self.clientGone = true
            self.closeUpstream()
            self.client.cancel()
        }
    }

    private func recordHandshakeFailure(_ reason: String) {
        guard scheme == "https", !gotFirstRequest else { return }
        os_log("会话失败 %{public}@: %{public}@", log: mitmLog, type: .info, host, reason)
        // 客户端不接受我们签的证书 —— 要么没装根证书，要么这个 App 做了证书固定。
        // 两种情况从服务端看是一样的，所以给一个中性的原因，别硬判成某一个。
        TLSFrontendManager.shared.recordFailure(host, reason: reason, kind: .tlsHandshakeFailed)
    }

    // MARK: - 读客户端

    private func receiveFromClient() {
        guard !clientClosed, !clientGone else { return }

        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, !data.isEmpty {
                if self.pipeMode {
                    self.sendToUpstream(data)
                } else {
                    self.inbound.append(data)
                    self.pump()
                }
            }

            if isComplete || error != nil {
                self.clientClosed = true
                if self.pipeMode {
                    self.sendUpstreamEOF()
                    return
                }
                if !self.busy {
                    self.finishClient()
                }
                return
            }

            self.receiveFromClient()
        }
    }

    // MARK: - 请求分帧

    private func pump() {
        guard !busy, !clientGone, !pipeMode else { return }

        // 客户端硬发 HTTP/2 前言：这一路我们解不了。
        // 把这个域名记成失败，下一轮这个域名直接走直通，用户不会看到打不开的网站。
        if inbound.count >= 14, inbound.starts(with: Data("PRI * HTTP/2.0".utf8)) {
            TLSFrontendManager.shared.recordFailure(host, reason: "客户端强制 HTTP/2", kind: .forcedHTTP2)
            abandon("客户端强制 HTTP/2，该域名已改为直通")
            return
        }

        guard let head = HTTPParser.parseHead(from: inbound) else {
            if inbound.count > 256 * 1024 {
                abandon("请求头过大")
            }
            return
        }

        guard let line = HTTPParser.requestLine(head) else {
            abandon("请求行无法解析")
            return
        }

        let method = line.method
        let path = HTTPParser.originForm(line.target)

        // 客户端带 Expect: 100-continue 时，它会等我们的 100 才肯发 body。
        // 不先回这一句就会死锁：我们等 body，它等我们。
        if !sentContinue,
           let expect = head.value("expect")?.lowercased(),
           expect.contains("100-continue") {
            sentContinue = true
            sendToClient(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        var body = Data()
        var consumed = head.headLength
        var bodyWasChunked = false

        switch HTTPParser.framing(for: head, isResponse: false, requestMethod: method) {
        case .none:
            break

        case .fixed(let n):
            guard n <= maxRequestBody else {
                // 以前这里直接 502，用户的 App 当场报错、上传断掉。
                // 现在改成把这条连接降级成原始转发：内容看不到，但业务不断。
                degradeToRawPipe(kind: .oversized,
                                 note: "请求体 \(n) 字节超过上限，本条未解析（原始转发）")
                return
            }
            guard inbound.count >= head.headLength + n else { return }
            body = inbound.subdata(in: head.headLength..<(head.headLength + n))
            consumed = head.headLength + n

        case .chunked:
            let rest = inbound.subdata(in: head.headLength..<inbound.count)
            guard let parsed = HTTPParser.parseChunked(from: rest) else {
                if rest.count > maxRequestBody {
                    abandon("请求体过大")
                }
                return
            }
            body = parsed.body
            consumed = head.headLength + parsed.consumed
            bodyWasChunked = true

        case .untilClose:
            // HTTP/1.0 那种不带长度的请求：解析器没法界定边界，
            // 但整条连接照原样转发没有任何问题，不该让用户看到 502。
            degradeToRawPipe(kind: .protocolError,
                             note: "请求不带长度标识，本条未解析（原始转发）")
            return
        }

        inbound.removeSubrange(0..<consumed)

        reqMethod = method
        reqKeepAlive = HTTPMessageWriter.requestKeepsAlive(head)
        reqWantsUpgrade = head.has("upgrade")
        upstreamRetried = false

        var newFlow = CapturedFlow(scheme: scheme, host: host, port: port, path: path, method: method)
        newFlow.requestHeaders = head.headers
        newFlow.requestBody = body.isEmpty ? nil : body
        if bodyWasChunked {
            newFlow.note = "请求体为 chunked，已解码重发"
        }
        flow = newFlow

        busy = true
        gotFirstRequest = true
        TLSFrontendManager.shared.recordSuccess(host)

        let payload = HTTPMessageWriter.requestHead(head,
                                                  method: method,
                                                  path: path,
                                                  keepAlive: reqKeepAlive,
                                                  bodyLength: body.count,
                                                  hadBody: !body.isEmpty,
                                                  wantsUpgrade: reqWantsUpgrade) + body

        resetResponseState()
        pendingRequest = payload
        sendRequest()
    }

    private func resetResponseState() {
        respBuffer.removeAll(keepingCapacity: true)
        respHead = nil
        respFraming = .none
        respRemaining = 0
        respScanner = nil
        respRaw = Data()
        respTruncated = false
        respKeepAlive = true
        respDone = false
    }

    // MARK: - 上游

    private func sendRequest() {
        guard let payload = pendingRequest else { return }
        let key = "\(scheme)://\(host):\(port)"

        if upstreamUsable, let conn = upstream, upstreamKey == key {
            transmit(payload, on: conn)
            return
        }

        closeUpstream()
        openUpstream { [weak self] conn in
            guard let self = self, self.busy else { return }
            self.upstreamKey = key
            self.transmit(payload, on: conn)
        }
    }

    private func transmit(_ payload: Data, on conn: NWConnection) {
        conn.send(content: payload, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }

            if let error = error {
                // 复用的上游可能刚好被对端关掉：重连一次再试，别把这条请求判死
                if !self.upstreamRetried {
                    self.upstreamRetried = true
                    self.closeUpstream()
                    self.sendRequest()
                } else {
                    self.failCurrentRequest("发送请求失败: \(error.localizedDescription)")
                }
                return
            }

            self.readFromUpstream(conn)
        })
    }

    private func openUpstream(completion: @escaping (NWConnection) -> Void) {
        let params: NWParameters

        if scheme == "https" {
            let tls = NWProtocolTLS.Options()
            // 抓包工具的常规取舍：上游证书不阻断（否则看不到自签/过期站点的流量）
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
                complete(true)
            }, queue)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            // 只谈 http/1.1：我们不做 h2 帧层，谈成 h2 反而整条抓不到
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")

            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 15
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 15
            params = NWParameters(tls: nil, tcp: tcp)
        }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            failCurrentRequest("端口无效: \(port)")
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        upstream = conn
        upstreamUsable = false

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.upstreamUsable = true
                completion(conn)
            case .failed(let error):
                guard self.upstream === conn else { return }
                self.upstreamUsable = false
                // 空闲时上游被对端关掉是常态（keep-alive 超时），这时候没有请求要失败
                if self.busy {
                    self.failCurrentRequest("连接上游失败: \(error.localizedDescription)", kind: .upstream)
                } else if self.pipeMode {
                    self.finishClient()
                }
            case .cancelled:
                if self.upstream === conn {
                    self.upstreamUsable = false
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readFromUpstream(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131072) { [weak self] data, _, isComplete, error in
            guard let self = self, self.busy else { return }

            if let data = data, !data.isEmpty {
                self.respBuffer.append(data)
                self.consumeResponse()
            }

            guard self.busy, !self.respDone else { return }

            if isComplete || error != nil {
                self.handleUpstreamEOF(error: error)
                return
            }

            self.readFromUpstream(conn)
        }
    }

    // MARK: - 响应分帧（核心状态机）

    private func consumeResponse() {
        while busy && !respDone {
            if respHead == nil {
                guard let head = HTTPParser.parseHead(from: respBuffer) else {
                    // 头部超过上限还没结束：这条响应已经没救了，别让缓冲无限涨
                    if respBuffer.count > 256 * 1024 {
                        failCurrentRequest("响应头过大")
                    }
                    return
                }

                // 100-continue 这类中间响应：原样给客户端，继续等下一条
                if HTTPParser.isInformational(HTTPParser.statusCode(from: head.startLine)) {
                    sendToClient(HTTPMessageWriter.rawHead(head))
                    respBuffer.removeSubrange(0..<head.headLength)
                    continue
                }

                respHead = head
                let status = HTTPParser.statusCode(from: head.startLine)

                // 101 Switching Protocols：之后就是原始双向字节流（WebSocket），不解析内容
                if status == 101 {
                    sendToClient(HTTPMessageWriter.rawHead(head))
                    respBuffer.removeSubrange(0..<head.headLength)
                    enterPipeMode()
                    return
                }

                respFraming = HTTPParser.framing(for: head, isResponse: true, requestMethod: reqMethod)
                respKeepAlive = HTTPMessageWriter.responseKeepsAlive(head)
                if case .untilClose = respFraming { respKeepAlive = false }
                if case .chunked = respFraming { respScanner = HTTPParser.ChunkedScanner() }
                if case .fixed(let n) = respFraming { respRemaining = n }

                sendToClient(HTTPMessageWriter.responseHead(head, keepAlive: respKeepAlive))
                respBuffer.removeSubrange(0..<head.headLength)

                if case .none = respFraming {
                    finishResponse()
                    return
                }
                continue
            }

            switch respFraming {
            case .none:
                finishResponse()
                return

            case .fixed(let total):
                _ = total
                if respRemaining == 0 {
                    finishResponse()
                    return
                }
                if respBuffer.isEmpty { return }
                let take = min(respRemaining, respBuffer.count)
                let chunk = respBuffer.subdata(in: 0..<take)
                respBuffer.removeSubrange(0..<take)
                respRemaining -= take
                capture(chunk)
                sendToClient(chunk)
                if respRemaining == 0 {
                    finishResponse()
                    return
                }

            case .chunked:
                if respBuffer.isEmpty { return }
                guard let scanner = respScanner else {
                    finishResponse()
                    return
                }
                let result = scanner.feed(respBuffer)
                let take = min(max(result.consumed, 0), respBuffer.count)
                if take > 0 {
                    let chunk = respBuffer.subdata(in: 0..<take)
                    respBuffer.removeSubrange(0..<take)
                    // 原始 chunk 字节原样转发 —— 客户端按 chunked 解析，完全一致
                    capture(chunk)
                    sendToClient(chunk)
                }
                if result.finished {
                    finishResponse()
                    return
                }
                if take == 0 { return }

            case .untilClose:
                if respBuffer.isEmpty { return }
                let all = respBuffer
                respBuffer.removeAll(keepingCapacity: true)
                capture(all)
                sendToClient(all)
            }
        }
    }

    private func capture(_ data: Data) {
        guard respRaw.count < captureLimit else {
            respTruncated = true
            return
        }
        let room = captureLimit - respRaw.count
        if data.count > room {
            respRaw.append(data.subdata(in: 0..<room))
            respTruncated = true
        } else {
            respRaw.append(data)
        }
    }

    // MARK: - 收尾

    private func finishResponse() {
        guard !respDone else { return }
        respDone = true
        sentContinue = false

        if var record = flow, let head = respHead {
            record.statusCode = HTTPParser.statusCode(from: head.startLine)

            let encoding = head.value("content-encoding")

            // respRaw 存的是**线上原始字节**：chunked 响应里含 chunk 长度行，
            // 展示前必须先解块，否则界面上看到的是一堆 "5b\r\n" 这种垃圾。
            var payload = respRaw
            if case .chunked = respFraming,
               let parsed = HTTPParser.parseChunked(from: respRaw) {
                payload = parsed.body
            }
            let decoded = ContentDecoder.decode(payload, encoding: encoding)

            // 展示层用解压后的裸数据；content-length 也按裸数据算，避免界面上的长度对不上
            var displayHeaders = head.headers.filter {
                let name = $0.name.lowercased()
                return name != "content-encoding" && name != "transfer-encoding" && name != "content-length"
            }
            displayHeaders.append(HeaderPair(name: "Content-Length", value: "\(decoded.count)"))

            record.responseHeaders = displayHeaders
            record.responseBody = decoded.isEmpty ? nil : decoded
            record.status = .completed
            record.finishedAt = Date()
            record.transport = .decrypted
            // 截断不能装作没发生：HAR 和详情页都要能看出「这不是全部」
            if respTruncated {
                record.responseTruncated = true
                if let cl = head.value("content-length"), let declared = Int(cl) {
                    record.responseFullSize = declared
                } else {
                    record.responseFullSize = max(decoded.count, respRaw.count)
                }
            }

            var notes: [String] = []
            if let encoding = encoding, !encoding.isEmpty {
                notes.append("已解压 (\(encoding))")
            }
            if respTruncated {
                notes.append("内容过大，仅保留前 \(captureLimit / 1024)KB")
            }
            if case .untilClose = respFraming {
                notes.append("无长度响应，已转发至上游关闭")
            }
            if let existing = record.note, !existing.isEmpty {
                notes.insert(existing, at: 0)
            }
            record.note = notes.isEmpty ? nil : notes.joined(separator: "；")

            FlowStore.shared.write(record)
            FlowStore.shared.notifyUpdate()
        }

        flow = nil
        respHead = nil
        respScanner = nil
        respRaw = Data()
        pendingRequest = nil

        let canContinue = reqKeepAlive && respKeepAlive && !clientClosed && !clientGone

        if !respKeepAlive {
            upstreamUsable = false
            closeUpstream()
        }

        busy = false

        if canContinue {
            pump()
        } else {
            finishClient()
        }
    }

    private func failCurrentRequest(_ message: String, kind: BypassReason = .unknown) {
        os_log("会话失败 %{public}@: %{public}@", log: mitmLog, type: .error, host, message)

        if var record = flow {
            record.status = .failed
            record.errorMessage = message
            record.transport = .failed
            record.bypassReason = kind
            record.finishedAt = Date()
            FlowStore.shared.write(record)
            FlowStore.shared.notifyUpdate()
        }
        flow = nil
        busy = false
        pendingRequest = nil
        sentContinue = false

        // 只有在还没开始回写响应的时候，才可能补一条 502 出去
        if respHead == nil, !respDone, !clientGone, !pipeMode {
            let body = Data("PacketLens: \(message)".utf8)
            var resp = Data("HTTP/1.1 502 Bad Gateway\r\n".utf8)
            resp.append(Data("Content-Type: text/plain; charset=utf-8\r\n".utf8))
            resp.append(Data("Content-Length: \(body.count)\r\n".utf8))
            resp.append(Data("Connection: close\r\n\r\n".utf8))
            resp.append(body)
            sendToClient(resp)
        }

        closeUpstream()
        finishClient()
    }

    /// 协议层直接放弃（请求还没成型，不需要走完整的响应流程）
    private func abandon(_ message: String, kind: BypassReason = .protocolError) {
        failCurrentRequest(message, kind: kind)
    }

    private func handleUpstreamEOF(error: Error?) {
        guard !respDone, !clientGone else { return }

        if pipeMode {
            finishClient()
            return
        }

        // 无长度响应：EOF 就是消息结束的标志
        if respHead != nil, case .untilClose = respFraming {
            finishResponse()
            return
        }

        if respHead == nil && error == nil {
            failCurrentRequest("上游没有返回任何响应")
            return
        }

        failCurrentRequest(error?.localizedDescription ?? "响应未收完，上游连接已断开", kind: .upstream)
    }

    private func finishClient() {
        guard !clientGone else { return }
        clientGone = true
        client.send(content: nil,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] _ in
                        self?.client.cancel()
                        self?.closeUpstream()
                    })
    }

    private func closeUpstream() {
        upstream?.cancel()
        upstream = nil
        upstreamUsable = false
    }

    // MARK: - 降级成原始转发

    /// 请求解析不了或者太大：不中断连接，改成原始双向转发。
    /// 业务不断，代价是这条连接不再解析、详情页只有一条说明。
    private func degradeToRawPipe(kind: BypassReason, note: String) {
        guard let head = HTTPParser.parseHead(from: inbound),
              let line = HTTPParser.requestLine(head) else {
            abandon(note, kind: kind)
            return
        }

        var record = CapturedFlow(scheme: scheme, host: host, port: port,
                                  path: HTTPParser.originForm(line.target),
                                  method: line.method)
        record.requestHeaders = head.headers
        record.transport = .passthrough
        record.bypassReason = kind
        record.note = note
        record.status = .completed      // 连接还在正常转发，只是这条看不到内容
        record.finishedAt = Date()
        FlowStore.shared.write(record)
        FlowStore.shared.notifyUpdate()

        let raw = inbound
        inbound.removeAll(keepingCapacity: true)
        pendingRequest = nil
        busy = false
        flow = nil
        pipeMode = true
        sentContinue = false

        closeUpstream()
        openUpstream { [weak self] conn in
            guard let self = self else { return }
            conn.send(content: raw, completion: .contentProcessed { _ in })
            self.pumpUpstreamRaw()
        }
    }

    // MARK: - 双向原始转发（WebSocket）

    private func enterPipeMode() {
        pipeMode = true
        busy = false

        if var record = flow {
            record.status = .completed
            record.finishedAt = Date()
            record.transport = .tunnel
            let existing = record.note.map { $0 + "；" } ?? ""
            record.note = existing + "已建立隧道，之后为原始双向转发（不再解析内容）"
            FlowStore.shared.write(record)
            FlowStore.shared.notifyUpdate()
        }
        flow = nil

        if !inbound.isEmpty {
            let pending = inbound
            inbound.removeAll(keepingCapacity: true)
            sendToUpstream(pending)
        }

        pumpUpstreamRaw()
    }

    private func pumpUpstreamRaw() {
        guard let conn = upstream else {
            finishClient()
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.sendToClient(data)
            }
            if isComplete || error != nil {
                self.finishClient()
                return
            }
            self.pumpUpstreamRaw()
        }
    }

    private func sendToUpstream(_ data: Data) {
        guard let conn = upstream else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendUpstreamEOF() {
        guard let conn = upstream else { return }
        conn.send(content: nil,
                  contentContext: .finalMessage,
                  isComplete: true,
                  completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: - 写客户端

    private func sendToClient(_ data: Data) {
        guard !clientGone else { return }
        client.send(content: data, completion: .contentProcessed { _ in })
    }
}
