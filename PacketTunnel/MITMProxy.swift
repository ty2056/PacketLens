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

    func start(port: UInt16 = 8888) throws {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.acceptLocalOnly = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "PacketLens", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "端口无效"])
        }

        let listener = try NWListener(using: params, on: nwPort)

        listener.stateUpdateHandler = { state in
            os_log("proxy listener -> %{public}@", log: mitmLog, type: .info, String(describing: state))
        }

        listener.newConnectionHandler = { connection in
            MITMPlainSession(connection: connection).start()
        }

        listener.start(queue: queue)
        self.listener = listener
        self.listenPort = port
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

        guard let (host, _) = URLTools.parseHostPort(target, defaultPort: 443) else {
            teardown()
            return
        }

        guard let tlsPort = TLSFrontendManager.shared.port(for: host) else {
            os_log("无法为 %{public}@ 创建 TLS 前端", log: mitmLog, type: .error, host)
            teardown()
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

    private func connectInner(tlsPort: UInt16) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        guard let port = NWEndpoint.Port(rawValue: tlsPort) else {
            teardown()
            return
        }

        let inner = NWConnection(host: "127.0.0.1", port: port, using: params)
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

    private let basePort: UInt16 = 18888
    private let maxPort: UInt16 = 28888
    private let maxListeners = 200

    private init() {}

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
        params.acceptLocalOnly = true

        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            return false
        }

        listener.newConnectionHandler = { connection in
            HTTPSession(connection: connection, host: host, port: 443, scheme: "https", initialBuffer: Data()).start()
        }

        listener.stateUpdateHandler = { state in
            if case .failed = state {
                os_log("TLS listener %{public}d failed", log: mitmLog, type: .error, port)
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
