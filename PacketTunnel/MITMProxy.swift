import Foundation
import Network
import Security
import os.log

let mitmLog = OSLog(subsystem: "com.zaka.packetlens", category: "mitm")

// MARK: - 明文代理入口

/// 系统代理把流量发到这里（HTTP 直连 / HTTPS CONNECT）。
final class MITMProxy {

    static let shared = MITMProxy()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.zaka.packetlens.proxy")
    private(set) var listenPort: UInt16 = 0

    private init() {}

    static func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(domain: "PacketLens", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 启动本地代理。
    ///
    /// 只有在 listener 真正 .ready 之后才回调成功：还没 ready 就把系统代理指过来，
    /// 等于把整机流量灌进黑洞（就是"开了抓包全手机没网"）。
    func start(port: UInt16, completion: @escaping (Result<UInt16, Error>) -> Void) {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // 关键：这里绝对不能设 acceptLocalOnly。
        // 系统代理的连接来自别的 App，在扩展进程里会被判成"非本地"而整个拒掉，
        // 表现就是"开了抓包全机断网 + 一个包都抓不到"。
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(.failure(MITMProxy.makeError("端口无效")))
            return
        }

        // 显式绑定到 127.0.0.1 而不是 0.0.0.0：VPN 激活后
        // 其他 App 发往 127.0.0.1:port 的连接只有绑定 loopback 才能稳定接住。
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            completion(.failure(error))
            return
        }

        let lock = NSLock()
        var settled = false
        // 只允许结算一次：ready / failed / 超时，谁先到算谁
        let settle: (Result<UInt16, Error>) -> Void = { [weak self] result in
            lock.lock()
            let already = settled
            settled = true
            lock.unlock()
            guard !already else { return }
            if case .success(let p) = result {
                self?.listenPort = p
            }
            completion(result)
        }

        listener.stateUpdateHandler = { [weak self] state in
            os_log("proxy listener -> %{public}@", log: mitmLog, type: .info, String(describing: state))
            switch state {
            case .ready:
                settle(.success(port))
            case .failed(let error):
                self?.listener?.cancel()
                self?.listener = nil
                settle(.failure(error))
            default:
                break
            }
        }

        listener.newConnectionHandler = { connection in
            MITMPlainSession(connection: connection).start()
        }

        listener.start(queue: queue)
        self.listener = listener

        queue.asyncAfter(deadline: .now() + 4) {
            settle(.failure(MITMProxy.makeError("代理监听超时（端口 \(port) 可能被占用）")))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

// MARK: - 明文连接处理（CONNECT 分流）

final class MITMPlainSession {

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.zaka.packetlens.plain.\(UUID().uuidString)")
    private var buffer = Data()
    private var tunneling = false
    private var inner: NWConnection?
    private var handedOff = false
    private var tunnelHost = ""
    private var tunnelPort = 443

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive()
            case .failed, .cancelled:
                self?.teardown()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
                self.handle()
            }
            if isComplete || error != nil {
                self.teardown()
                return
            }
            if !self.tunneling && !self.handedOff {
                self.receive()
            }
        }
    }

    private func handle() {
        guard !tunneling, !handedOff else { return }
        guard let head = HTTPParser.parseHead(from: buffer) else { return }

        let parts = head.startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { teardown(); return }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        if method == "CONNECT" {
            startTunnel(target: target)
        } else {
            // 明文 HTTP：整条连接交给 HTTPSession
            handedOff = true
            let parsed = parseAbsoluteTarget(target)
            let session = HTTPSession(connection: connection,
                                      host: parsed.host,
                                      port: parsed.port,
                                      scheme: "http",
                                      initialBuffer: buffer,
                                      alreadyStarted: true)
            session.start()
        }
    }

    private func parseAbsoluteTarget(_ target: String) -> (host: String, port: Int) {
        if let url = URL(string: target), let h = url.host {
            return (h, url.port ?? 80)
        }
        // 形如 example.com:80/path
        let withoutScheme = target.replacingOccurrences(of: "http://", with: "")
        let head = withoutScheme.split(separator: "/").first.map(String.init) ?? withoutScheme
        if let (h, p) = URLTools.parseHostPort(head, defaultPort: 80) {
            return (h, p)
        }
        return (target, 80)
    }

    private func startTunnel(target: String) {
        tunneling = true

        // 关键：CONNECT 这段请求头到这里就作废了，绝不能跟着后面的 TLS 字节流一起转发。
        // 之前没清，上游收到的第一坨数据是明文 CONNECT 头 —— 握手立刻失败，
        // 表现就是"开了抓包所有 HTTPS 全断，而且一条都抓不到"。
        buffer.removeAll(keepingCapacity: false)

        guard let (host, targetPort) = URLTools.parseHostPort(target, defaultPort: 443) else {
            teardown()
            return
        }
        tunnelHost = host
        tunnelPort = targetPort

        // 直通判定：这个域名被标成"只转发不解密"时就不要做 MITM。
        // 证书没被信任、或者目标 App 做了证书固定（pinning）时解密必然失败，
        // 硬解密的后果是那个 App 完全连不上网——比抓不到包更糟。
        if TLSFrontendManager.shared.isBypassed(host) {
            os_log("直通 %{public}@:%{public}@", log: mitmLog, type: .info, host, String(targetPort))
            passthrough(host: host, port: targetPort)
            return
        }

        guard let tlsPort = TLSFrontendManager.shared.port(for: host) else {
            os_log("无法为 %{public}@ 创建 TLS 前端，降级为直通", log: mitmLog, type: .error, host)
            passthrough(host: host, port: targetPort)
            return
        }

        let ack = Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: PacketLens\r\n\r\n".utf8)
        connection.send(content: ack, completion: .contentProcessed { [weak self] error in
            guard let self = self, error == nil else {
                self?.teardown()
                return
            }
            self.connectInner(tlsPort: tlsPort)
        })
    }

    /// 不解密，原样把字节转发到目标端口。
    /// 保命通道：宁可不抓，也不能让 App 断网。
    private func passthrough(host: String, port: Int) {
        let ack = Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: PacketLens\r\n\r\n".utf8)
        connection.send(content: ack, completion: .contentProcessed { [weak self] error in
            guard let self = self, error == nil else {
                self?.teardown()
                return
            }
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
                self.teardown()
                return
            }
            self.connectUpstream(host: host, port: nwPort)
        })
    }

    private func connectInner(tlsPort: UInt16) {
        guard let port = NWEndpoint.Port(rawValue: tlsPort) else {
            teardown()
            return
        }
        connectUpstream(host: "127.0.0.1", port: port)
    }

    private func connectUpstream(host: String, port: NWEndpoint.Port) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = 15
        }

        let inner = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        self.inner = inner

        inner.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.pipeBothWays()
            case .failed, .cancelled:
                self.teardown()
            default:
                break
            }
        }
        inner.start(queue: queue)
    }

    private func pipeBothWays() {
        guard let inner = inner else { return }

        if !buffer.isEmpty {
            let pending = buffer
            buffer.removeAll()
            inner.send(content: pending, completion: .contentProcessed { _ in })
        }

        pumpClientToInner(inner)
        pumpInnerToClient(inner)
    }

    private func pumpClientToInner(_ inner: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard self != nil else { return }
            if let data = data, !data.isEmpty {
                inner.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                inner.send(content: nil, contentContext: .finalMessage, isComplete: true,
                           completion: .contentProcessed { _ in inner.cancel() })
                return
            }
            self?.pumpClientToInner(inner)
        }
    }

    private func pumpInnerToClient(_ inner: NWConnection) {
        inner.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.connection.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                self.connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                     completion: .contentProcessed { _ in self.teardown() })
                return
            }
            self.pumpInnerToClient(inner)
        }
    }

    private func teardown() {
        connection.cancel()
        inner?.cancel()
        inner = nil
    }
}

// MARK: - TLS 前端管理（按域名分配端口）

/// 每个被抓的域名一个 TLS listener，天然知道该签哪张证书，避免多连接竞态。
final class TLSFrontendManager {

    static let shared = TLSFrontendManager()

    private let queue = DispatchQueue(label: "com.zaka.packetlens.tlsfrontend")
    private var hostToPort: [String: UInt16] = [:]
    private var listeners: [UInt16: NWListener] = [:]
    private var order: [UInt16] = []
    private var cursor: UInt16 = 18888

    /// 手动加进直通名单的域名（只转发、不解密）
    private var bypassHosts = Set<String>()
    /// 解密失败计数：同一域名连挂 3 次就自动进直通，先保住网
    private var failureCount: [String: Int] = [:]
    /// 全局只转发模式：证书没装好时的救命开关
    private var bypassAll = false

    private let basePort: UInt16 = 18888
    private let maxPort: UInt16 = 28888
    private let maxListeners = 200

    private init() {}

    // MARK: - 直通（不解密）判定

    func isBypassed(_ host: String) -> Bool {
        queue.sync {
            let key = host.lowercased()
            if bypassAll || bypassHosts.contains(key) { return true }
            return (failureCount[key] ?? 0) >= 3
        }
    }

    /// 某域名解密/转发失败时记一笔，连续失败就自动降级成直通，避免把 App 彻底掐死
    func markFailure(_ host: String) {
        queue.async {
            let key = host.lowercased()
            let n = (self.failureCount[key] ?? 0) + 1
            self.failureCount[key] = n
            if n == 3 {
                os_log("域名 %{public}@ 连续解密失败，自动切直通", log: mitmLog, type: .error, key)
                if let port = self.hostToPort[key] {
                    self.listeners[port]?.cancel()
                    self.listeners[port] = nil
                    self.hostToPort[key] = nil
                }
            }
        }
    }

    func addBypass(_ host: String) {
        queue.sync { _ = self.bypassHosts.insert(host.lowercased()) }
    }

    func removeBypass(_ host: String) {
        queue.sync {
            self.bypassHosts.remove(host.lowercased())
            self.failureCount[host.lowercased()] = 0
        }
    }

    func setBypassAll(_ on: Bool) {
        queue.sync { self.bypassAll = on }
    }

    func bypassSnapshot() -> (all: Bool, hosts: [String], failed: [String: Int]) {
        queue.sync {
            (bypassAll, bypassHosts.sorted(), failureCount.filter { $0.value > 0 })
        }
    }

    func clearBypass() {
        queue.sync {
            bypassHosts.removeAll()
            failureCount.removeAll()
            bypassAll = false
        }
    }

    func port(for host: String) -> UInt16? {
        queue.sync {
            let key = host.lowercased()
            if let existing = hostToPort[key] {
                return existing
            }

            guard let port = allocatePort() else { return nil }
            guard startListener(host: key, port: port) else { return nil }

            hostToPort[key] = port
            order.append(port)

            while order.count > maxListeners {
                let oldest = order.removeFirst()
                listeners[oldest]?.cancel()
                listeners[oldest] = nil
                hostToPort = hostToPort.filter { $0.value != oldest }
            }

            return port
        }
    }

    private func allocatePort() -> UInt16? {
        var attempts = 0
        while listeners[cursor] != nil {
            cursor += 1
            if cursor > maxPort { cursor = basePort }
            attempts += 1
            if attempts > 500 { return nil }
        }
        return cursor
    }

    private func startListener(host: String, port: UInt16) -> Bool {
        guard let identity = try? CertificateFactory.shared.identity(for: host) else {
            os_log("签证书失败 %{public}@", log: mitmLog, type: .error, host)
            return false
        }
        guard let secIdentity = sec_identity_create(identity) else {
            os_log("sec_identity_create 失败", log: mitmLog, type: .error)
            return false
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        // 只宣告 http/1.1：避免 h2 带来的帧解析复杂度，兼容性足够
        sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        // 同样不设 acceptLocalOnly：MITMPlainSession 是以普通客户端身份连进来的

        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            return false
        }

        listener.newConnectionHandler = { connection in
            HTTPSession(connection: connection, host: host, port: 443, scheme: "https", initialBuffer: Data()).start()
        }

        listener.stateUpdateHandler = { state in
            if case .failed = state {
                os_log("TLS listener %{public}@ failed", log: mitmLog, type: .error, String(port))
            }
        }

        listener.start(queue: queue)
        listeners[port] = listener
        return true
    }

    func stopAll() {
        queue.sync {
            for (_, l) in listeners { l.cancel() }
            listeners.removeAll()
            hostToPort.removeAll()
            order.removeAll()
            cursor = basePort
        }
    }
}
