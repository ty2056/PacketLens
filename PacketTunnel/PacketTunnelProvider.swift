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

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        os_log("startTunnel 开始", log: mitmLog, type: .info)

        // 1) 先把根 CA 备好
        do {
            _ = try CertificateFactory.shared.ensureRootCA()
        } catch {
            os_log("根证书生成失败: %{public}@", log: mitmLog, type: .error, String(describing: error))
        }

        // 2) 启动本地 MITM 代理
        do {
            try MITMProxy.shared.start(port: 8888)
            proxyStarted = true
        } catch {
            os_log("代理启动失败: %{public}@", log: mitmLog, type: .error, String(describing: error))
            completionHandler(error)
            return
        }

        // 3) 配置隧道：不劫持任何 IP 流量，只下发系统代理设置
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        let ipv4 = NEIPv4Settings(addresses: ["10.66.0.1"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        settings.mtu = 1400

        let proxy = NEProxySettings()
        proxy.httpEnabled = true
        proxy.httpServer = NEProxyServer(address: "127.0.0.1", port: 8888)
        proxy.httpsEnabled = true
        proxy.httpsServer = NEProxyServer(address: "127.0.0.1", port: 8888)
        proxy.matchDomains = [""]        // 空字符串 = 匹配全部域名
        proxy.excludeSimpleHostnames = false
        proxy.autoProxyConfigurationEnabled = false
        settings.proxySettings = proxy

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error = error {
                os_log("setTunnelNetworkSettings 失败: %{public}@", log: mitmLog, type: .error, error.localizedDescription)
                MITMProxy.shared.stop()
                self?.proxyStarted = false
                completionHandler(error)
                return
            }
            os_log("隧道已就绪，代理监听 127.0.0.1:8888", log: mitmLog, type: .info)
            self?.startPacketDrain()
            completionHandler(nil)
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
        os_log("stopTunnel: %{public}d", log: mitmLog, type: .info, reason.rawValue)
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

        switch command {
        case "status":
            let payload: [String: Any] = [
                "proxyRunning": proxyStarted,
                "port": Int(MITMProxy.shared.listenPort),
                "flows": FlowStore.shared.loadAll(limit: 5000).count
            ]
            let data = try? JSONSerialization.data(withJSONObject: payload)
            completionHandler?(data)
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
        if !proxyStarted {
            try? MITMProxy.shared.start(port: 8888)
            proxyStarted = true
        }
    }
}
