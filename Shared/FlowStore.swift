import Foundation

/// 跨进程存储：隧道扩展写入，主 App 读取。
///
/// 优先用 App Group 容器；TrollStore 假签名环境下 App Group entitlement
/// 有可能不被容器管理服务接受，此时退回全设备共享的 /tmp/packetlens。
public final class FlowStore {

    public static let shared = FlowStore()

    public static let appGroupID = "group.com.zaka.packetlens"
    public static let fallbackPath = "/tmp/packetlens"
    public static let didUpdateNotification = "com.zaka.packetlens.flowsDidUpdate" as CFString

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.zaka.packetlens.store.io")

    public let containerDirectory: URL?

    private init() {
        var base: URL?

        // 1) App Group
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) {
            base = group
        }

        // 2) 退回 /tmp（iOS 上全局共享，TrollStore 环境可用）
        if base == nil {
            let tmp = URL(fileURLWithPath: Self.fallbackPath, isDirectory: true)
            try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            if fm.isWritableFile(atPath: tmp.path) {
                base = tmp
            }
        }

        // 3) 最后退回自己沙箱的 tmp
        if base == nil {
            base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        }

        self.containerDirectory = base

        if let base = base {
            try? fm.createDirectory(at: base.appendingPathComponent("flows", isDirectory: true),
                                    withIntermediateDirectories: true)
        }
    }

    // MARK: - 路径

    /// 数据实际落在哪（诊断用）：能直接看出来 App 和扩展是不是共用一份
    public var storagePath: String {
        containerDirectory?.path ?? "不可用"
    }

    public var flowsDirectory: URL? {
        guard let base = containerDirectory else { return nil }
        let dir = base.appendingPathComponent("flows", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileURL(for id: UUID, startedAt: Date) -> URL? {
        guard let dir = flowsDirectory else { return nil }
        let ts = Int(startedAt.timeIntervalSince1970 * 1000)
        return dir.appendingPathComponent("\(ts)-\(id.uuidString).json")
    }

    // MARK: - 写入（扩展侧）

    public func write(_ flow: CapturedFlow) {
        guard let url = fileURL(for: flow.id, startedAt: flow.startedAt) else { return }
        guard let data = try? JSONEncoder().encode(flow) else { return }
        ioQueue.async {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func writeSync(_ flow: CapturedFlow) {
        guard let url = fileURL(for: flow.id, startedAt: flow.startedAt) else { return }
        guard let data = try? JSONEncoder().encode(flow) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - 读取（App 侧）

    public func loadAll(limit: Int = 3000) -> [CapturedFlow] {
        guard let dir = flowsDirectory,
              let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }

        let files = names.filter { $0.hasSuffix(".json") }.sorted(by: >).prefix(limit)

        var result: [CapturedFlow] = []
        result.reserveCapacity(files.count)
        let decoder = JSONDecoder()
        for name in files {
            let url = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let flow = try? decoder.decode(CapturedFlow.self, from: data) else { continue }
            result.append(flow)
        }
        return result
    }

    public func delete(id: UUID) {
        guard let dir = flowsDirectory,
              let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.contains(id.uuidString) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    public func clear() {
        guard let dir = flowsDirectory,
              let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    public func totalSize() -> Int64 {
        guard let dir = flowsDirectory,
              let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return 0 }
        var total: Int64 = 0
        for name in names {
            let url = dir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int64 {
                total += size
            }
        }
        return total
    }

    /// 清理最旧的记录，保持总量在限额内
    public func pruneIfNeeded(maxCount: Int = 3000) {
        guard let dir = flowsDirectory,
              let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let files = names.filter { $0.hasSuffix(".json") }.sorted(by: >)
        guard files.count > maxCount else { return }
        for name in files.dropFirst(maxCount) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - 变更通知

    public func notifyUpdate() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Self.didUpdateNotification),
            nil, nil, true
        )
    }

    public func observeUpdates(_ handler: @escaping () -> Void) {
        let observer = Unmanaged.passUnretained(UpdateObserver.shared).toOpaque()
        UpdateObserver.shared.handler = handler
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    UpdateObserver.shared.handler?()
                }
            },
            Self.didUpdateNotification,
            nil,
            .deliverImmediately
        )
    }
}

private final class UpdateObserver {
    static let shared = UpdateObserver()
    var handler: (() -> Void)?
}
