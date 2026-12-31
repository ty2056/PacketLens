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
    /// 代理监听在起来之后又失败时回调（provider 收到后立刻把系统代理撤掉，避免整机断网）
    var onListenerFailure: (() -> Void)?

    private init() {}

    static func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(domain: "PacketLens", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 启动本地代理。
    ///
    /// 必须等 listener 真正 ready 才回调成功：还没 ready 就把系统代理指过来，
    /// 等于把整机流量灌进黑洞（就是"开了抓包全手机没网"）。
    func start(port: UInt16, completion: @escaping (Result<UInt16, Error>) -> Void) {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // 绝对不能设 acceptLocalOnly：系统代理的连接来自别的 App，
        // 在扩展进程里会被判成"非本地"整条拒掉 —— 那样一个包都抓不到。
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(.failure(MITMProxy.makeError("端口无效")))
            return
        }

        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: nwPort)
        } catch {
            completion(.failure(error))
            return
        }

        let lock = NSLock()
        var settled = false
        var becameReady = false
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
                lock.lock()
                becameReady = true
                lock.unlock()
                settle(.success(port))
            case .failed(let error):
                lock.lock()
                let wasReady = becameReady
                lock.unlock()
                self?.listener?.cancel()
                self?.listener = nil
                self?.listenPort = 0
                settle(.failure(error))
                if wasReady {
                    self?.onListenerFailure?()
                }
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
    private var handedOff = false
    private var acknowledged = false
    private var inner: NWConnection?
    /// 每次建立下游连接 +1，用来让旧连接的回调失效（否则降级时的 cancel 会回调回来递归）
    private var attempt = 0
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

        guard let head = HTTPParser.parseHead(from: buffer) else {
            if buffer.count > 128 * 1024 { teardown() }
            return
        }
        guard let line = HTTPParser.requestLine(head) else {
            teardown()
            return
        }

        if line.method == "CONNECT" {
            startTunnel(target: line.target)
            return
        }

        // 明文 HTTP：整条连接交给 HTTPSession（它负责后续所有请求与 keep-alive）
        handedOff = true

        var targetHost = ""
        var targetPort = 80
        if let hp = head.value("host").flatMap({ URLTools.parseHostPort($0, defaultPort: 80) }) {
            targetHost = hp.host
            targetPort = hp.port
        }
        if let hp = HTTPParser.absoluteTargetHostPort(line.target, defaultPort: 80) {
            targetHost = hp.host
            targetPort = hp.port
        }
        if targetHost.isEmpty { targetHost = "unknown" }

        let session = HTTPSession(connection: connection,
                                  host: targetHost,
                                  port: targetPort,
                                  scheme: "http",
                                  initialBuffer: buffer,
                                  alreadyStarted: true,
                                  queue: queue)
        session.start()
    }

    private func startTunnel(target: String) {
        tunneling = true

        // CONNECT 这行头到此作废：绝不能跟着后面的 TLS 字节一起发给上游。
        // 没清的话上游第一坨收到的是 "CONNECT host:443 HTTP/1.1"，握手立刻失败。
        buffer.removeAll(keepingCapacity: false)

        guard let hp = URLTools.parseHostPort(target, defaultPort: 443) else {
            teardown()
            return
        }
        tunnelHost = hp.host
        tunnelPort = hp.port

        if TLSFrontendManager.shared.shouldPassthrough(hp.host) {
            let kind = TLSFrontendManager.shared.bypassReasonFor(hp.host) ?? .unknown
            os_log("直通 %{public}@:%{public}@ (%{public}@)", log: mitmLog, type: .info,
                   hp.host, String(hp.port), kind.label)
            recordPassthrough(host: hp.host, port: Int(hp.port), kind: kind)
            beginPassthrough()
            return
        }

        guard let tlsPort = TLSFrontendManager.shared.frontendPort(for: hp.host) else {
            os_log("无法为 %{public}@ 创建 TLS 前端，降级直通", log: mitmLog, type: .error, hp.host)
            recordPassthrough(host: hp.host, port: Int(hp.port), kind: .frontendExhausted)
            beginPassthrough()
            return
        }

        connectInner(host: "127.0.0.1", port: tlsPort, fallback: true)
    }

    // MARK: - 连接下游

    /// 先连上目标，**再**给客户端回 200 Connection Established。
    /// 反过来的话，本地 TLS 前端没起来时我们已经回了 200，客户端开始发 TLS 字节，
    /// 这时再想降级直通就没机会了，只能断线 —— 表现就是那个站打不开。
    private func connectInner(host: String, port: UInt16, fallback: Bool) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            if fallback { beginPassthrough() } else { teardown() }
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = 10
        }

        attempt += 1
        let myAttempt = attempt

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        inner = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self, self.attempt == myAttempt else { return }
            switch state {
            case .ready:
                self.acknowledgeAndPipe()
            case .failed, .cancelled:
                if fallback {
                    self.beginPassthrough()
                } else {
                    self.teardown()
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    // MARK: - 直通留痕

    /// 同一域名一分钟内只记一条，避免一个 App 刷出成千上万行
    private static var passthroughLogged: [String: Date] = [:]
    private static let passthroughLock = NSLock()

    /// 直通也要留一条记录。不然用户看到的是「一条都没有」，
    /// 既不知道流量其实进来了，也不知道是哪个域名没解开、为什么没解开。
    private func recordPassthrough(host: String, port: Int, kind: BypassReason) {
        let key = host.lowercased()

        Self.passthroughLock.lock()
        if let last = Self.passthroughLogged[key], Date().timeIntervalSince(last) < 60 {
            Self.passthroughLock.unlock()
            return
        }
        Self.passthroughLogged[key] = Date()
        if Self.passthroughLogged.count > 500 {
            Self.passthroughLogged.removeAll()
        }
        Self.passthroughLock.unlock()

        var flow = CapturedFlow(scheme: "https", host: key, port: port, path: "/", method: "CONNECT")
        flow.finishedAt = Date()
        // 直通不是「失败」：连接本身是通的，只是没有解密。
        // 标成 failed 会把它算进「异常」统计里，用户会以为抓包出错了。
        flow.status = .completed
        flow.transport = .passthrough
        flow.bypassReason = kind
        flow.note = "未解密：\(kind.label)"
        FlowStore.shared.write(flow)
    }

    private func beginPassthrough() {
        // 先让旧连接的回调失效，再取消它：cancel 也会回调，不失效就会递归
        attempt += 1
        let old = inner
        inner = nil
        old?.cancel()

        connectInner(host: tunnelHost,
                     port: UInt16(clamping: tunnelPort),
                     fallback: false)
    }

    private func acknowledgeAndPipe() {
        guard !acknowledged else { return }
        acknowledged = true

        let ack = Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: PacketLens\r\n\r\n".utf8)
        connection.send(content: ack, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            if error != nil {
                self.teardown()
                return
            }
            self.pipeBothWays()
        })
    }

    // MARK: - 双向转发

    private func pipeBothWays() {
        guard let inner = inner else { return }

        if !buffer.isEmpty {
            let pending = buffer
            buffer.removeAll(keepingCapacity: true)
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
                inner.send(content: nil,
                           contentContext: .finalMessage,
                           isComplete: true,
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
                self.connection.send(content: nil,
                                     contentContext: .finalMessage,
                                     isComplete: true,
                                     completion: .contentProcessed { _ in self.teardown() })
                return
            }

            self.pumpInnerToClient(inner)
        }
    }

    private func teardown() {
        // 同样先失效回调：收尾之后的 cancel 回调不该再去重连
        attempt += 1
        connection.cancel()
        let old = inner
        inner = nil
        old?.cancel()
    }
}

// MARK: - TLS 前端管理

/// 为什么还是「一个域名一个 listener」：
/// Network.framework 的 TLS listener 身份是启动时定死的，没法在握手阶段按 SNI 换证书。
/// 想在一个端口上服务所有域名，就得自己实现 TLS 栈 —— 代价远大于收益。
///
/// 所以这里的做法是把它做**便宜**：
/// - 叶子证书改用 ECDSA P-256（原来每个域名一张 RSA 2048，密钥生成就是内存和 CPU 黑洞）
/// - listener 总数硬上限 48 个，按最近使用淘汰（原来 200 个不设限，几十个域名就把扩展顶死）
/// - 证书和 identity 全内存缓存，同一个域名只签一次
final class TLSFrontendManager {

    static let shared = TLSFrontendManager()

    struct Snapshot {
        var bypassAll: Bool
        var bypassHosts: [String]
        var failedHosts: [String: Int]
        var caSuspectedUntrusted: Bool
        var frontends: Int
        /// 域名 → 直通原因（给界面显示「这个站为什么没解开」）
        var bypassReasons: [String: String]
    }

    private struct Frontend {
        let port: UInt16
        let listener: NWListener
        var lastUsed: Date
    }

    private let queue = DispatchQueue(label: "com.zaka.packetlens.tlsfrontend")

    private var fronts: [String: Frontend] = [:]
    private var bypassHosts = Set<String>()
    private var strikes: [String: Int] = [:]
    private var lastReason: [String: String] = [:]
    private var reasonKinds: [String: BypassReason] = [:]

    private var bypassAll = false
    private var caSuspectedUntrusted = false
    private var failureLog: [(host: String, at: Date)] = []

    private var cursor: UInt16 = 18888
    private let basePort: UInt16 = 18888
    private let maxPort: UInt16 = 28888
    private let maxFrontends = 24
    /// 同一域名连续失败这么多次就转直通
    private let strikesToBypass = 2
    /// 10 秒内这么多不同域名同时失败，基本可以断定是 CA 没被信任
    private let caSuspectHostCount = 5
    private let caSuspectWindow: TimeInterval = 10

    private init() {}

    // MARK: - 判定

    /// 是否对该域名走直通。
    ///
    /// ⚠️ 这里**不再因为「疑似根证书未被信任」就全局直通**。
    /// 之前的做法是：10 秒内有 5 个域名解密失败 → 判定证书没被信任 → 全体直通，
    /// 而且是静默的。后果很坑：一次上游抖动、或者几个做了证书固定的 App 同时失败，
    /// 就把整机所有 HTTPS 悄悄降级成不解密，用户还以为在抓包，其实一条内容都拿不到。
    ///
    /// 现在是按域名各管各的：谁失败谁直通，其余域名照常解密。
    /// 「根证书疑似未被信任」只作为诊断结论显示出来，不再改动路由。
    /// 唯一的例外是把阈值降下来——疑似未信任时，一个域名失败一次就转直通，
    /// 免得用户要等两次握手才恢复网络。
    func shouldPassthrough(_ host: String) -> Bool {
        return queue.sync {
            let key = host.lowercased()
            if bypassAll { return true }
            if bypassHosts.contains(key) { return true }
            let limit = caSuspectedUntrusted ? 1 : strikesToBypass
            return (strikes[key] ?? 0) >= limit
        }
    }

    /// 这个域名为什么直通（给界面显示具体原因用）
    func bypassReasonFor(_ host: String) -> BypassReason? {
        return queue.sync {
            let key = host.lowercased()
            if bypassAll { return .userBypassAll }
            if bypassHosts.contains(key) { return .userHostList }
            guard (strikes[key] ?? 0) > 0 else { return nil }
            return reasonKinds[key] ?? (caSuspectedUntrusted ? .caNotTrusted : .unknown)
        }
    }

    /// 取（或创建）该域名的 TLS 前端端口
    func frontendPort(for host: String) -> UInt16? {
        return queue.sync { () -> UInt16? in
            let key = host.lowercased()

            if var existing = fronts[key] {
                existing.lastUsed = Date()
                fronts[key] = existing
                return existing.port
            }

            guard let identity = try? CertificateFactory.shared.identity(for: key) else {
                os_log("签证书失败 %{public}@", log: mitmLog, type: .error, key)
                return nil
            }

            for _ in 0..<6 {
                guard let port = nextFreePort() else { return nil }
                if let listener = makeListener(host: key, port: port, identity: identity) {
                    fronts[key] = Frontend(port: port, listener: listener, lastUsed: Date())
                    evictIfNeeded()
                    return port
                }
            }
            return nil
        }
    }

    // MARK: - 失败反馈

    func recordFailure(_ host: String, reason: String, kind: BypassReason = .unknown) {
        queue.async {
            let key = host.lowercased()
            let next = (self.strikes[key] ?? 0) + 1
            self.strikes[key] = next
            self.lastReason[key] = reason
            // 先记下来的原因更具体（强制 h2 之类），不被后面的泛化原因覆盖
            if self.reasonKinds[key] == nil { self.reasonKinds[key] = kind }

            let limit = self.caSuspectedUntrusted ? 1 : self.strikesToBypass
            if next == limit {
                os_log("域名 %{public}@ 连续失败 %{public}@ 次，该域名转直通",
                       log: mitmLog, type: .error, key, String(next))
                self.dropFrontend(key)
            }

            // 这里只做「诊断标记」：不动路由、不取消任何 listener。
            // 每个域名自己失败自己直通，不影响别的域名继续解密。
            let now = Date()
            self.failureLog.append((key, now))
            self.failureLog.removeAll { now.timeIntervalSince($0.at) > self.caSuspectWindow }

            let distinct = Set(self.failureLog.map { $0.host })
            if distinct.count >= self.caSuspectHostCount, !self.caSuspectedUntrusted {
                self.caSuspectedUntrusted = true
                os_log("多个域名同时解密失败：根证书大概率没被信任（仅诊断，不全局降级）",
                       log: mitmLog, type: .error)
            }
        }
    }

    func recordSuccess(_ host: String) {
        queue.async {
            let key = host.lowercased()
            self.strikes[key] = 0
            self.lastReason.removeValue(forKey: key)
            self.reasonKinds.removeValue(forKey: key)
        }
    }

    // MARK: - 手动开关

    func setBypassAll(_ on: Bool) {
        queue.sync {
            self.bypassAll = on
            if on {
                for (_, frontend) in self.fronts { frontend.listener.cancel() }
                self.fronts.removeAll()
            }
        }
    }

    func addBypass(_ host: String) {
        queue.sync {
            let key = host.lowercased()
            _ = bypassHosts.insert(key)
            dropFrontendLocked(key)
        }
    }

    func removeBypass(_ host: String) {
        queue.sync {
            let key = host.lowercased()
            bypassHosts.remove(key)
            strikes[key] = 0
            lastReason.removeValue(forKey: key)
            reasonKinds.removeValue(forKey: key)
        }
    }

    /// 装好证书之后按一下：清掉所有失败判定，重新尝试解密
    func resetDecisions() {
        queue.sync {
            bypassHosts.removeAll()
            strikes.removeAll()
            lastReason.removeAll()
            reasonKinds.removeAll()
            failureLog.removeAll()
            caSuspectedUntrusted = false
        }
    }

    func snapshot() -> Snapshot {
        return queue.sync {
            var reasonsByHost: [String: String] = [:]
            for (key, count) in strikes where count > 0 {
                let kind = reasonKinds[key] ?? (caSuspectedUntrusted ? .caNotTrusted : .unknown)
                reasonsByHost[key] = kind.label
            }
            for key in bypassHosts {
                reasonsByHost[key] = BypassReason.userHostList.label
            }
            Snapshot(bypassAll: bypassAll,
                     bypassHosts: bypassHosts.sorted(),
                     failedHosts: strikes.filter { $0.value > 0 },
                     caSuspectedUntrusted: caSuspectedUntrusted,
                     frontends: fronts.count,
                     bypassReasons: reasonsByHost)
        }
    }

    func reasons() -> [String: String] {
        return queue.sync { lastReason }
    }

    func stopAll() {
        queue.sync {
            for (_, frontend) in fronts { frontend.listener.cancel() }
            fronts.removeAll()
            cursor = basePort
        }
    }

    // MARK: - listener

    private func nextFreePort() -> UInt16? {
        var attempts = 0
        while attempts < 500 {
            let candidate = cursor
            cursor += 1
            if cursor > maxPort { cursor = basePort }
            attempts += 1
            let inUse = fronts.values.contains { $0.port == candidate }
            if !inUse { return candidate }
        }
        return nil
    }

    private func makeListener(host: String, port: UInt16, identity: SecIdentity) -> NWListener? {
        guard let secIdentity = sec_identity_create(identity) else { return nil }

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        // 只宣告 http/1.1：我们不实现 h2 帧层。谈不成的客户端会被判失败并转直通，
        // 不会出现"连上了但一个字节都读不出来"。
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true

        let params = NWParameters(tls: tls, tcp: tcp)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            return nil
        }

        listener.newConnectionHandler = { connection in
            HTTPSession(connection: connection,
                        host: host,
                        port: 443,
                        scheme: "https",
                        initialBuffer: Data()).start()
        }

        listener.stateUpdateHandler = { state in
            if case .failed = state {
                os_log("TLS 前端失败 port=%{public}@", log: mitmLog, type: .error, String(port))
            }
        }

        listener.start(queue: queue)
        return listener
    }

    private func evictIfNeeded() {
        while fronts.count > maxFrontends {
            guard let oldest = fronts.min(by: { $0.value.lastUsed < $1.value.lastUsed }) else { break }
            fronts[oldest.key]?.listener.cancel()
            fronts.removeValue(forKey: oldest.key)
        }
    }

    private func dropFrontend(_ host: String) {
        dropFrontendLocked(host)
    }

    private func dropFrontendLocked(_ host: String) {
        if let frontend = fronts[host] {
            frontend.listener.cancel()
            fronts.removeValue(forKey: host)
        }
    }
}
