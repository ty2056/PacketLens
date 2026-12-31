import Foundation
import NetworkExtension
import Combine

/// 管理 VPN 配置（NETunnelProviderManager 的创建、启停）
///
/// 注意：这里刻意不标 @MainActor —— @StateObject 的初始化发生在非隔离上下文，
/// 标了会导致编译期 actor 隔离报错。所有 @Published 更新统一切回主线程。
final class TunnelController: ObservableObject {

    @Published var isRunning = false
    @Published var statusText = "未启动"
    @Published var lastError: String?

    private var manager: NETunnelProviderManager?
    private var cancellables = Set<AnyCancellable>()
    private var pullTimer: Timer?
    private var pulling = false
    private let bundleID = "com.zaka.packetlens.tunnel"

    // MARK: - 状态更新（统一主线程）

    private func apply(running: Bool, text: String, error: String? = nil) {
        DispatchQueue.main.async {
            self.isRunning = running
            self.statusText = text
            if let error = error {
                self.lastError = error
            }
        }
    }

    // MARK: - 准备配置

    func prepare() async throws -> NETunnelProviderManager {
        if let manager = manager {
            return manager
        }

        let managers = try await NETunnelProviderManager.loadAllFromPreferences()

        let target: NETunnelProviderManager
        if let existing = managers.first(where: { m in
            (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == bundleID
        }) {
            target = existing
        } else {
            target = NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = bundleID
            proto.serverAddress = "127.0.0.1"
            proto.providerConfiguration = ["port": 8888]
            proto.disconnectOnSleep = false
            target.protocolConfiguration = proto
            target.localizedDescription = "PacketLens"
            target.isEnabled = true
        }

        try await target.saveToPreferences()
        // 保存后重新加载才拿得到可用的 session
        try await target.loadFromPreferences()

        manager = target
        observe(target)
        refreshStatus(target)
        return target
    }

    // MARK: - 启停

    func start() async {
        do {
            let manager = try await prepare()

            if manager.connection.status == .connected || manager.connection.status == .connecting {
                apply(running: true, text: "已连接")
                return
            }

            try manager.connection.startVPNTunnel()
            apply(running: true, text: "正在启动…")
            DispatchQueue.main.async { self.lastError = nil }
            refreshStatus(manager)
        } catch {
            apply(running: false, text: "启动失败", error: error.localizedDescription)
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        stopPullLoop()
        apply(running: false, text: "已停止")
    }

    func toggle() async {
        if isRunning {
            stop()
        } else {
            await start()
        }
    }

    // MARK: - 状态观察

    private func observe(_ manager: NETunnelProviderManager) {
        cancellables.removeAll()
        NotificationCenter.default.publisher(for: .NEVPNStatusDidChange, object: manager.connection)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshStatus(manager)
            }
            .store(in: &cancellables)
    }

    private func refreshStatus(_ manager: NETunnelProviderManager) {
        switch manager.connection.status {
        case .connected:
            apply(running: true, text: "已连接")
            DispatchQueue.main.async { self.startPullLoop() }
        case .connecting, .reasserting:
            apply(running: true, text: "正在启动…")
        case .disconnecting:
            apply(running: false, text: "正在停止…")
            DispatchQueue.main.async { self.stopPullLoop() }
        case .disconnected:
            apply(running: false, text: "未启动")
            DispatchQueue.main.async { self.stopPullLoop() }
        case .invalid:
            apply(running: false, text: "配置无效")
            DispatchQueue.main.async { self.stopPullLoop() }
        @unknown default:
            break
        }
    }

    // MARK: - 记录拉取（跨进程唯一通道）

    /// 扩展和主 App 是两个沙箱容器，文件系统不互通。
    /// 记录一律走 provider message：主 App 定时向扩展要，扩展 encode 成 JSON 回传。
    private func startPullLoop() {
        guard pullTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, !self.pulling else { return }
            self.pulling = true
            Task {
                await self.pullFlows(limit: 400)
                self.pulling = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pullTimer = timer
    }

    private func stopPullLoop() {
        pullTimer?.invalidate()
        pullTimer = nil
    }

    // MARK: - 与扩展通信

    func sendMessage(_ text: String) async -> Data? {
        guard let manager = manager,
              let session = manager.connection as? NETunnelProviderSession else { return nil }
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Data(text.utf8)) { response in
                    continuation.resume(returning: response)
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    // MARK: - 自检

    struct DiagResult {
        var proxyRunning = false
        var port = 0
        var bypassCount = 0
        var storagePath = ""
        var httpOK = false
        var httpsOK = false
        var httpsError: String?
        var caSuspect = false
        var lines: [String] = []
    }

    /// 一段话自检：扩展在不在、代理通不通、HTTPS 能不能解。
    /// 用户报"没网 / 抓不到"时，这三条直接定位到哪一环断了。
    func diagnose() async -> DiagResult {
        var result = DiagResult()

        if let data = await sendMessage("status"),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            result.proxyRunning = obj["proxyRunning"] as? Bool ?? false
            result.port = obj["port"] as? Int ?? 0
            result.bypassCount = (obj["bypassHosts"] as? [String])?.count ?? 0
            result.lines.append("扩展：\(result.proxyRunning ? "已运行" : "未运行")，端口 \(result.port)")
            if let storage = obj["storage"] as? String {
                result.storagePath = storage
                result.lines.append("扩展存储：\(storage)")
            }
            if let report = obj["storageReport"] as? String {
                result.lines.append("存储落点：\(report)")
            }
            let flowCount = obj["flows"] as? Int ?? 0
            let localCount = FlowStore.shared.countAll()
            result.lines.append("扩展已记录：\(flowCount) 条，App 可见：\(localCount) 条")
            if flowCount > 0 && localCount == 0 {
                result.lines.append("存储不互通：点「从扩展同步记录」把数据拉过来")
            }
            result.caSuspect = obj["caSuspect"] as? Bool ?? false
            if result.caSuspect {
                result.lines.append("根证书可能未被信任：已全局直通（装好证书后点「重新尝试解密」）")
            }
            if let frontends = obj["frontends"] as? Int, frontends > 0 {
                result.lines.append("解密前端：\(frontends) 个域名")
            }
            if let stray = obj["strayPackets"] as? Int, stray > 0 {
                result.lines.append("异常：隧道收到 \(stray) 个 IP 包（路由排除没生效）")
            }
            if let failed = obj["failedHosts"] as? [String: Int], !failed.isEmpty {
                result.lines.append("解密失败域名：\(failed.count) 个")
            }
        } else {
            result.lines.append("扩展：没有响应（隧道没起来或已崩溃）")
        }

        let port = result.port == 0 ? 8888 : result.port

        result.httpOK = await probe(scheme: "http", host: "www.baidu.com", port: port)
        result.lines.append("HTTP 链路：\(result.httpOK ? "正常" : "不通")")

        let https = await probeHTTPS(port: port)
        result.httpsOK = https.ok
        result.httpsError = https.error
        result.lines.append("HTTPS 解密：\(https.ok ? "正常" : (https.error ?? "失败"))")

        return result
    }

    private func proxyConfig(port: Int) -> [AnyHashable: Any] {
        [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": port,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": port
        ]
    }

    private func probe(scheme: String, host: String, port: Int) async -> Bool {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.connectionProxyDictionary = proxyConfig(port: port)
        let session = URLSession(configuration: cfg)
        guard let url = URL(string: "\(scheme)://\(host)/") else { return false }
        do {
            let (_, resp) = try await session.data(from: url)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0) > 0
        } catch {
            return false
        }
    }

    private func probeHTTPS(port: Int) async -> (ok: Bool, error: String?) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.connectionProxyDictionary = proxyConfig(port: port)
        let session = URLSession(configuration: cfg)
        guard let url = URL(string: "https://www.baidu.com/") else { return (false, "URL 无效") }
        do {
            let (_, resp) = try await session.data(from: url)
            return (((resp as? HTTPURLResponse)?.statusCode ?? 0) > 0, nil)
        } catch {
            let ns = error as NSError
            let hint = "证书未信任" + "(\(ns.code))"
            return (false, hint)
        }
    }

    /// 只转发不解密：证书出问题时的救急开关，打开后网络立刻恢复，但抓不到 HTTPS 内容
    func setBypassAll(_ on: Bool) async {
        _ = await sendMessage("bypassAll:\(on ? "1" : "0")")
    }

    /// 装好证书之后按一下：清掉所有失败判定，重新尝试解密
    func resetDecisions() async {
        _ = await sendMessage("bypassClear")
    }

    /// 跨进程目录不通时的后路：通过隧道会话把记录拉过来，写进 App 自己看得见的地方
    @discardableResult
    func pullFlows(limit: Int = 600) async -> Int {
        guard let data = await sendMessage("flows:\(limit)") else { return 0 }
        guard let flows = try? JSONDecoder().decode([CapturedFlow].self, from: data), !flows.isEmpty else {
            return 0
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            DispatchQueue.global(qos: .utility).async {
                FlowStore.shared.ingest(flows)
                FlowStore.shared.notifyUpdate()
                continuation.resume(returning: flows.count)
            }
        }
    }

    func addBypass(_ host: String) async {
        _ = await sendMessage("bypassAdd:\(host)")
    }
}
