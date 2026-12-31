import Foundation
import NetworkExtension
import Network
import os.log

/// Network Extension 入口。
///
/// 架构取舍：不做 IP 层劫持（那需要在扩展里塞一整套用户态 TCP/IP 栈），
/// 而是让隧道只承载「系统代理」这一件事：HTTP/HTTPS 走代理进 MITM 引擎，
/// 其余流量**完全不进隧道**，原样走物理网卡。
///
/// 这一点很关键：一旦隧道收走了全部路由，又没有人把 IP 包转发出去，
/// 表现就是「VPN 一起来整机断网」。所以这里的路由是**全部排除**，
/// DNS 也不再由隧道下发（原来下发 223.5.5.5 那组，隧道又不转发，
/// 结果所有域名解析超时，和断网没有区别）。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var proxyStarted = false
    private var listenPort: UInt16 = 0
    private var startTime = Date()
    private var strayPackets = 0
    private var drainStopped = false
    private var drainTicks = 0
    private var failOpenCount = 0

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        startTime = Date()
        os_log("startTunnel 开始", log: mitmLog, type: .info)

        // 1) 根 CA 备好（失败也继续，只是 HTTPS 解不开）
        do {
            _ = try CertificateFactory.shared.ensureRootCA()
        } catch {
            os_log("根证书生成失败: %{public}@", log: mitmLog, type: .error, String(describing: error))
        }

        // 2) 候选端口：主 App 传进来的优先，其次几个常用高位端口
        var candidates: [UInt16] = []
        if let cfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
           let raw = cfg["port"] as? Int,
           let port = UInt16(exactly: raw) {
            candidates.append(port)
        }
        for p in [UInt16(8888), 18888, 28888, 38888] where !candidates.contains(p) {
            candidates.append(p)
        }

        drainStopped = false
        drainTicks = 0
        failOpenCount = 0
        // 代理监听一旦崩掉就立刻撤掉系统代理，否则整机流量全指到一个没人监听的端口 = 断网
        MITMProxy.shared.onListenerFailure = { [weak self] in
            self?.failOpen(reason: "代理监听已失效")
        }

        startProxy(candidates: candidates, completionHandler: completionHandler)
    }

    /// 把系统代理撤掉，让手机网络立刻恢复（抓包功能随之停用，但不会把用户搞成断网）
    private func failOpen(reason: String) {
        guard failOpenCount == 0 else { return }
        failOpenCount += 1
        proxyStarted = false
        os_log("撤掉系统代理: %{public}@", log: mitmLog, type: .error, reason)

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.66.0.1"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        let ipv6 = NEIPv6Settings(addresses: ["fd66:0:0:0:0:0:0:1"], networkPrefixLengths: [128])
        ipv6.includedRoutes = []
        ipv6.excludedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6
        settings.proxySettings = nil
        settings.mtu = 1400

        setTunnelNetworkSettings(settings) { error in
            if let error = error {
                os_log("撤销系统代理失败: %{public}@", log: mitmLog, type: .error, error.localizedDescription)
            }
        }
    }

    /// 逐个端口试，直到一个真的起来为止。
    /// 只有代理已经 ready 才允许去改系统代理设置——反过来做的后果是
    /// 系统把整机流量指到一个不存在的端口，直接全机断网。
    private func startProxy(candidates: [UInt16], completionHandler: @escaping (Error?) -> Void) {
        guard let port = candidates.first else {
            let err = MITMProxy.makeError("本机没有可用端口")
            DispatchQueue.main.async { completionHandler(err) }
            return
        }

        MITMProxy.shared.start(port: port) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let actual):
                os_log("代理已就绪 127.0.0.1:%{public}@", log: mitmLog, type: .info, String(actual))
                self.proxyStarted = true
                self.listenPort = actual
                self.applySettings(port: actual, completionHandler: completionHandler)
            case .failure(let error):
                os_log("端口 %{public}@ 起不来: %{public}@", log: mitmLog, type: .error,
                       String(port), String(describing: error))
                self.startProxy(candidates: Array(candidates.dropFirst()),
                                completionHandler: completionHandler)
            }
        }
    }

    private func applySettings(port: UInt16, completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        // 隧道不承载任何 IP 流量：所有路由全部排除，包走物理网卡，
        // 只有系统代理那一层把 HTTP/HTTPS 送进 MITM 引擎。
        let ipv4 = NEIPv4Settings(addresses: ["10.66.0.1"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        // IPv6 必须显式配一份并全部排除：不配的话双栈 App 会默认隧道支持 v6，
        // 连出去全卡住——现象就是"有网但打不开"。
        let ipv6 = NEIPv6Settings(addresses: ["fd66:0:0:0:0:0:0:1"], networkPrefixLengths: [128])
        ipv6.includedRoutes = []
        ipv6.excludedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6

        // ⚠️ 这里刻意**不设 dnsSettings**。
        // 隧道既然不承载 IP 流量，任何指定给隧道的 DNS 服务器都收不到查询，
        // 系统把域名解析指过去就是全站超时。留空 = 沿用物理网卡的 DNS，正常解析。

        let proxy = NEProxySettings()
        proxy.httpEnabled = true
        proxy.httpServer = NEProxyServer(address: "127.0.0.1", port: Int(port))
        proxy.httpsEnabled = true
        proxy.httpsServer = NEProxyServer(address: "127.0.0.1", port: Int(port))
        // nil = 匹配全部域名（空字符串不是合法域名，写了等于没配）
        proxy.matchDomains = nil
        proxy.exceptionList = []
        proxy.excludeSimpleHostnames = false
        proxy.autoProxyConfigurationEnabled = false
        settings.proxySettings = proxy
        settings.mtu = 1400

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                os_log("setTunnelNetworkSettings 失败: %{public}@", log: mitmLog, type: .error,
                       error.localizedDescription)
                MITMProxy.shared.stop()
                self.proxyStarted = false
                DispatchQueue.main.async { completionHandler(error) }
                return
            }
            os_log("隧道就绪，代理 127.0.0.1:%{public}@", log: mitmLog, type: .info, String(port))
            self.startPacketDrain()
            DispatchQueue.main.async { completionHandler(nil) }
        }
    }

    /// 隧道不承载 IP 流量，但要保持 packetFlow 有人读，避免系统报错。
    /// 真读到包说明路由配置不对（包本不该进来）——只计数，供自检提示，不做转发。
    private func startPacketDrain() {
        guard !drainStopped else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self = self else { return }
            if !packets.isEmpty {
                self.strayPackets += packets.count
                if self.strayPackets == 1 {
                    os_log("隧道收到意外的 IP 包，路由排除可能没生效", log: mitmLog, type: .error)
                }
            }
            _ = protocols
            guard !self.drainStopped else { return }

            // 不能同步递归重挂：万一内核在没有包的情况下立刻回调（读失败之后就是这样），
            // 这里会变成一个死循环，把 provider 的主线程烧死在 100% CPU 上 ——
            // 表现就是「VPN 显示已连接，但 handleAppMessage 一个都不回」。
            // 空包一律隔一小会儿再挂，并给整个循环一个上限。
            let delay: TimeInterval = packets.isEmpty ? 0.25 : 0
            self.drainTicks += 1
            if self.drainTicks > 200_000 {
                os_log("隧道读取循环异常，停止重挂", log: mitmLog, type: .error)
                self.drainStopped = true
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                self.startPacketDrain()
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        os_log("stopTunnel: %{public}@", log: mitmLog, type: .info, String(reason.rawValue))
        drainStopped = true
        MITMProxy.shared.onListenerFailure = nil
        MITMProxy.shared.stop()
        TLSFrontendManager.shared.stopAll()
        proxyStarted = false
        completionHandler()
    }

    // MARK: - 与主 App 通信

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let command = String(data: messageData, encoding: .utf8) else {
            completionHandler?(nil)
            return
        }

        let parts = command.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let verb = parts.first ?? ""

        switch verb {
        case "status":
            let snapshot = TLSFrontendManager.shared.snapshot()
            let caFingerprint = (try? CertificateFactory.shared.caState().sha256) ?? ""
            let payload: [String: Any] = [
                "proxyRunning": proxyStarted,
                "port": Int(listenPort),
                "uptime": Int(Date().timeIntervalSince(startTime)),
                "flows": FlowStore.shared.countAll(),
                "storage": FlowStore.shared.storagePath,
                "storageReport": FlowStore.shared.storageReport,
                "bypassAll": snapshot.bypassAll,
                "bypassHosts": snapshot.bypassHosts,
                "failedHosts": snapshot.failedHosts,
                "caSuspect": snapshot.caSuspectedUntrusted,
                "bypassReasons": snapshot.bypassReasons,
                "frontends": snapshot.frontends,
                "caFingerprint": caFingerprint,
                "strayPackets": strayPackets
            ]
            completionHandler?(try? JSONSerialization.data(withJSONObject: payload))

        // MARK: 根证书
        // 根证书**只由扩展生成**。主 App 那边绝不自己签一套——两套 CA 必然对不上，
        // 用户装的是 A、扩展签发用的是 B，所有 HTTPS 握手全部失败，一条记录都没有。
        case "ca":
            completionHandler?(try? JSONSerialization.data(withJSONObject: caPayload(reset: false)))

        case "caReset":
            completionHandler?(try? JSONSerialization.data(withJSONObject: caPayload(reset: true)))

        // MARK: 记录
        // 列表页拉摘要（不含 body、单页 200 条，几十 KB），详情页点开再按 id 取完整那一条。
        // 以前一次传 400 条带 body 的记录，几十 MB 直接超限失败，界面永远是 0 条。
        case "flowsum":
            let limit = parts.count > 1 ? (Int(parts[1]) ?? 200) : 200
            let offset = parts.count > 2 ? (Int(parts[2]) ?? 0) : 0
            let page = FlowStore.shared.loadPage(limit: limit, offset: offset).map { $0.summarized() }
            completionHandler?(try? JSONEncoder().encode(page))

        case "flowfull":
            if parts.count > 1, let id = UUID(uuidString: parts[1]),
               let flow = FlowStore.shared.loadOne(id: id) {
                completionHandler?(try? JSONEncoder().encode(flow))
            } else {
                completionHandler?(nil)
            }

        // 兼容旧调用：只回摘要，绝不整批带 body
        case "flows":
            let limit = parts.count > 1 ? (Int(parts[1]) ?? 300) : 300
            let flows = FlowStore.shared.loadPage(limit: limit, offset: 0).map { $0.summarized() }
            completionHandler?(try? JSONEncoder().encode(flows))

        case "bypassAll":
            let on = parts.count > 1 && parts[1] == "1"
            TLSFrontendManager.shared.setBypassAll(on)
            completionHandler?(Data("ok".utf8))

        case "bypassAdd":
            if parts.count > 1 { TLSFrontendManager.shared.addBypass(parts[1]) }
            completionHandler?(Data("ok".utf8))

        case "bypassRemove":
            if parts.count > 1 { TLSFrontendManager.shared.removeBypass(parts[1]) }
            completionHandler?(Data("ok".utf8))

        case "bypassClear":
            TLSFrontendManager.shared.resetDecisions()
            completionHandler?(Data("ok".utf8))

        case "reasons":
            let payload = TLSFrontendManager.shared.reasons()
            completionHandler?(try? JSONSerialization.data(withJSONObject: payload))

        // 保留天数由主 App 下发：扩展和主 App 是两个进程，各自的 UserDefaults 不互通，
        // 不同步的话用户在设置里改成 30 天，扩展仍然按自己的默认值清理记录。
        case "retain":
            if parts.count > 1, let days = Int(parts[1]), days > 0 {
                UserDefaults.standard.set(days, forKey: FlowStore.retainDaysKey)
                FlowStore.shared.pruneIfNeeded()
            }
            completionHandler?(Data("ok".utf8))

        case "clear":
            FlowStore.shared.clear()
            completionHandler?(Data("ok".utf8))

        default:
            completionHandler?(nil)
        }
    }

    /// 根证书状态打包给主 App：DER、指纹、生成时间
    private func caPayload(reset: Bool) -> [String: Any] {
        do {
            let state = reset
                ? try CertificateFactory.shared.resetRootCA()
                : try CertificateFactory.shared.caState()
            var payload: [String: Any] = [
                "ready": true,
                "der": state.der.base64EncodedString(),
                "sha256": state.sha256
            ]
            if let created = state.createdAt {
                payload["createdAt"] = created.timeIntervalSince1970
            }
            return payload
        } catch {
            return ["ready": false, "error": String(describing: error)]
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wake() {
        // 唤醒后确保代理还在
        guard !proxyStarted else { return }
        MITMProxy.shared.start(port: listenPort == 0 ? 8888 : listenPort) { [weak self] result in
            if case .success = result {
                self?.proxyStarted = true
            }
        }
    }
}
