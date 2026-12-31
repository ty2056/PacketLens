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

    /// 扩展那张根证书的状态（主 App 只展示，不生成）
    @Published var caFingerprint = ""
    @Published var caCreatedAt: Date?

    /// 最近一次成功从扩展同步到记录的时间。
    /// 记录是跨进程拉的（两个沙箱容器不共享目录），界面上必须能看出这份数据有多新，
    /// 否则用户分不清「真的没流量」和「同步断了停在旧数据上」。
    @Published var lastSyncAt: Date?
    /// 最近一次同步拿到的条数（0 = 扩展里也没有新东西）
    @Published var lastSyncCount = 0

    /// 根证书信息：DER + SHA-256 指纹 + 生成时间
    struct CAAsset {
        var der: Data
        var sha256: String
        var createdAt: Date?
    }

    private var manager: NETunnelProviderManager?
    private var cancellables = Set<AnyCancellable>()
    private var pullTimer: Timer?
    private var pulling = false
    private let bundleID = "com.zaka.packetlens.tunnel"

    /// 摘要签名表：同一条记录内容没变化就不再重写本地文件，
    /// 否则每 2 秒会把几百个小文件重写一遍，纯属折腾闪存。
    private var summarySignatures: [UUID: String] = [:]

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
        Task { [weak self] in await self?.pushRetainDays() }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, !self.pulling else { return }
            self.pulling = true
            Task {
                await self.pullSummaries(pageSize: 200, maxPages: 2)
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
        var caFingerprint = ""
        var extensionCount = 0
        var appCount = 0
        var bypassCountReported = 0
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
            result.extensionCount = flowCount
            result.appCount = localCount

            // 记录是自动同步的（每 2 秒一次），这里显示的是「扩展到 App 的链路通不通」，
            // 不再让用户手动点按钮去搬数据。
            if flowCount > 0 && localCount == 0 {
                result.lines.append("记录：扩展已有 \(flowCount) 条，App 还没同步到（正在自动同步，稍等几秒）")
            } else if let last = lastSyncAt {
                let ago = Int(Date().timeIntervalSince(last))
                result.lines.append("记录：扩展 \(flowCount) 条 / App \(localCount) 条，最近同步 \(ago) 秒前")
            } else {
                result.lines.append("记录：扩展 \(flowCount) 条 / App \(localCount) 条，尚未同步")
            }
            result.caSuspect = obj["caSuspect"] as? Bool ?? false
            if let fp = obj["caFingerprint"] as? String, !fp.isEmpty {
                result.caFingerprint = fp
                result.lines.append("根证书指纹：\(fp.prefix(23))…")
            }
            if result.caSuspect {
                // 只是诊断结论，不再是「全局直通」——全局直通早就废掉了
                result.lines.append("根证书疑似未被信任：多个域名同时解密失败（只是提示，其他域名照常解密；装好证书后点「重新尝试解密」）")
            }
            if let frontends = obj["frontends"] as? Int, frontends > 0 {
                result.lines.append("解密前端：\(frontends) 个域名")
            }
            if let stray = obj["strayPackets"] as? Int, stray > 0 {
                result.lines.append("异常：隧道收到 \(stray) 个 IP 包（路由排除没生效）")
            }
            if let failed = obj["failedHosts"] as? [String: Int], !failed.isEmpty {
                result.lines.append("解密失败域名：\(failed.count) 个（这些域名已单独转直通，不影响别的域名）")
            }
            if let reasons = obj["bypassReasons"] as? [String: String], !reasons.isEmpty {
                let top = reasons.sorted { $0.key < $1.key }
                    .prefix(3)
                    .map { "\($0.key)→\($0.value)" }
                    .joined(separator: "、")
                result.lines.append("直通中：\(top)")
            }
        } else {
            result.lines.append("扩展：没有响应（扩展进程没起来，或起来后崩了）")
            result.lines.append("先关掉抓包开关、等 3 秒再打开；网络会立刻恢复")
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

    /// 跨进程目录不通时的后路：通过隧道会话把记录摘要拉过来，写进 App 自己看得见的地方。
    ///
    /// 只拉摘要（不带 body）+ 分页：以前一次要 400 条完整记录（单条上限 1 MB），
    /// JSON 几十 MB，跨进程消息一定超限失败，于是界面永远是 0 条、怎么点都不刷。
    @discardableResult
    func pullSummaries(pageSize: Int = 200, maxPages: Int = 3) async -> Int {
        var total = 0
        var responded = false

        for page in 0..<maxPages {
            guard let data = await sendMessage("flowsum:\(pageSize):\(page * pageSize)") else { break }
            responded = true
            guard let flows = try? JSONDecoder().decode([CapturedFlow].self, from: data),
                  !flows.isEmpty else { break }

            let fresh = flows.filter { flow in
                let sig = "\(flow.status.rawValue)|\(flow.statusCode ?? 0)|\(flow.responseSize)|\(flow.finishedAt?.timeIntervalSince1970 ?? 0)"
                guard summarySignatures[flow.id] != sig else { return false }
                summarySignatures[flow.id] = sig
                return true
            }

            if !fresh.isEmpty {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global(qos: .utility).async {
                        FlowStore.shared.ingest(fresh, overwrite: true)
                        continuation.resume()
                    }
                }
                total += fresh.count
            }

            if flows.count < pageSize { break }
        }

        // 签名表不能无限长
        if summarySignatures.count > 5000 {
            summarySignatures.removeAll()
        }

        if total > 0 {
            FlowStore.shared.notifyUpdate()
        }

        // 只有扩展真的回了话才更新同步时间。
        // 扩展没响应时把时间刷新掉，等于给用户一个「刚刚同步过」的假象。
        if responded {
            DispatchQueue.main.async {
                self.lastSyncAt = Date()
                self.lastSyncCount = total
            }
        }
        return total
    }

    /// 点开详情时按 id 取完整那一条（含 body），取回后写进本地，下次直接看
    func fetchFullFlow(id: UUID) async -> CapturedFlow? {
        guard let data = await sendMessage("flowfull:\(id.uuidString)"),
              let flow = try? JSONDecoder().decode(CapturedFlow.self, from: data) else {
            return nil
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                FlowStore.shared.ingest([flow], overwrite: true)
                continuation.resume()
            }
        }
        return flow
    }

    /// 从扩展取根证书（DER + 指纹）。扩展没跑就先把它拉起来——
    /// 根证书只有扩展那一张算数，主 App 自己签一张必然和实际解密用的对不上。
    func loadCA(reset: Bool = false, allowStart: Bool = true) async -> CAAsset? {
        if reset {
            if !isRunning { await start() }
            guard let data = await sendMessageWithRetry(reset ? "caReset" : "ca",
                                                        attempts: 20,
                                                        interval: 0.6) else { return nil }
            return parseCA(data)
        }

        if let data = await sendMessage("ca"), let asset = parseCA(data) {
            return asset
        }

        // 隧道没起来。只有用户主动点按钮时才去拉起来——单纯翻到证书页不该偷偷开抓包。
        guard allowStart else { return nil }
        await start()
        guard let data = await sendMessageWithRetry("ca", attempts: 20, interval: 0.6) else { return nil }
        return parseCA(data)
    }

    private func sendMessageWithRetry(_ text: String, attempts: Int, interval: TimeInterval) async -> Data? {
        for _ in 0..<attempts {
            if let data = await sendMessage(text) {
                return data
            }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        return nil
    }

    private func parseCA(_ data: Data) -> CAAsset? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ready"] as? Bool == true,
              let b64 = obj["der"] as? String,
              let der = Data(base64Encoded: b64) else { return nil }

        let created = (obj["createdAt"] as? Double).map { Date(timeIntervalSince1970: $0) }
        let asset = CAAsset(der: der, sha256: obj["sha256"] as? String ?? "", createdAt: created)

        DispatchQueue.main.async {
            self.caFingerprint = asset.sha256
            self.caCreatedAt = asset.createdAt
        }
        return asset
    }

    /// 把「保留几天」同步给扩展，让两边按同一个策略清理
    func pushRetainDays() async {
        _ = await sendMessage("retain:\(FlowStore.retainDays)")
    }

    func addBypass(_ host: String) async {
        _ = await sendMessage("bypassAdd:\(host)")
    }
}
