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
        case .connecting, .reasserting:
            apply(running: true, text: "正在启动…")
        case .disconnecting:
            apply(running: false, text: "正在停止…")
        case .disconnected:
            apply(running: false, text: "未启动")
        case .invalid:
            apply(running: false, text: "配置无效")
        @unknown default:
            break
        }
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
}
