import Foundation
import NetworkExtension
import Network
import os.log

/// Network Extension 入口。
///
/// 设计取舍：不做 IP 层劫持（那需要在扩展里塞一整套用户态 TCP/IP 栈），
/// 而是让隧道只负责「把系统代理指向扩展内部监听的 MITM 端口」。
/// 好处是稳、启动快、内存小；代价是不走系统代理的 App 抓不到（README 里写明了）。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var proxyStarted = false
    private var listenPort: UInt16 = 0
    private var startTime = Date()

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        startTime = Date()
        os_log("startTunnel 开始", log: mitmLog, type: .info)

        // 1) 根 CA 备好（失败也要继续，只是 HTTPS 解不开）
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

        startProxy(candidates: candidates, completionHandler: completionHandler)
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

        // 隧道不承载任何 IP 流量：路由全部排除，所有包走物理网卡，
        // 只有系统代理那一层把 HTTP/HTTPS 送进来。
        let ipv4 = NEIPv4Settings(addresses: ["10.66.0.1"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        // IPv6 必须显式配一份并全部排除。
        // 不配的话双栈 App 会默认隧道支持 v6，连出去全卡住——现象就是"有网但打不开"。
        let ipv6 = NEIPv6Settings(addresses: ["fd66:0:0:0:0:0:0:1"], networkPrefixLengths: [128])
        ipv6.includedRoutes = []
        ipv6.excludedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6

        // 原来这里压根没有 DNS。这是「VPN 起来后整机像断网」最直接的原因：
        // 系统把域名解析交给隧道，隧道又不转发，全部超时。
        let dns = NEDNSSettings(servers: ["223.5.5.5", "223.6.6.6", "119.29.29.29", "114.114.114.114"])
        dns.matchDomains = nil          // nil = 所有域名都走这组 DNS
        settings.dnsSettings = dns

        let proxy = NEProxySettings()
        proxy.httpEnabled = true
        proxy.httpServer = NEProxyServer(address: "127.0.0.1", port: Int(port))
        proxy.httpsEnabled = true
        proxy.httpsServer = NEProxyServer(address: "127.0.0.1", port: Int(port))
        // [""] 是 iOS 上 proxy-only 隧道匹配全部域名的实际有效写法
        // （空串是任意主机名的后缀；Apple 开发者论坛 822733 实测 nil 时请求不会进代理）。
        proxy.matchDomains = [""]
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

    /// 隧道不承载 IP 流量，但要保持 packetFlow 有人读，避免系统报错
    private func startPacketDrain() {
        packetFlow.readPackets { [weak self] packets, protocols in
            _ = packets
            _ = protocols
            self?.startPacketDrain()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        os_log("stopTunnel: %{public}@", log: mitmLog, type: .info, String(reason.rawValue))
        MITMProxy.shared.stop()
        TLSFrontendManager.shared.stopAll()
        proxyStarted = false
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let command = String(data: messageData, encoding: .utf8) else {
            completionHandler?(nil)
            return
        }

        let parts = command.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let verb = parts.first ?? ""

        switch verb {
        case "status":
            let snapshot = TLSFrontendManager.shared.bypassSnapshot()
            let payload: [String: Any] = [
                "proxyRunning": proxyStarted,
                "port": Int(listenPort),
                "uptime": Int(Date().timeIntervalSince(startTime)),
                "flows": FlowStore.shared.loadAll(limit: 5000).count,
                "storage": FlowStore.shared.storagePath,
                "bypassAll": snapshot.all,
                "bypassHosts": snapshot.hosts,
                "failedHosts": snapshot.failed
            ]
            completionHandler?(try? JSONSerialization.data(withJSONObject: payload))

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
            TLSFrontendManager.shared.clearBypass()
            completionHandler?(Data("ok".utf8))

        case "clear":
            FlowStore.shared.clear()
            completionHandler?(Data("ok".utf8))

        default:
            completionHandler?(nil)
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
