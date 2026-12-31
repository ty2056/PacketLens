import Foundation

/// 跨进程存储：隧道扩展写入，主 App 读取。
///
/// TrollStore 假签名下 App Group 容器经常拿不到（容器管理服务不认），
/// 而「扩展的沙箱目录」和「主 App 的沙箱目录」是两个不同的 Application 容器，
/// 退回到自己的 tmp 就等于**扩展写进一个谁也看不见的洞里**。
/// 这就是「明明开了抓包，列表一直空」最常见的原因。
///
/// 所以这里不再赌单一路径：
/// 1. 启动时把所有候选目录逐个探一遍（写入 + 读回来），能写的全部记为写目标；
/// 2. 写的时候**扇出到每一个能写的目录**（几条 JSON 而已，代价可以忽略）；
/// 3. 读的时候**取所有可读目录的并集**（按文件名去重）。
///
/// 只要 App Group 或 /var/mobile/Library 任意一个通，界面就能看到记录。
/// 万一两个都不通，App 侧还有一条后路：通过隧道会话把记录拉过来（见 TunnelController.pullFlows）。
public final class FlowStore {

    public static let shared = FlowStore()

    public static let appGroupID = "group.com.zaka.packetlens"
    /// 装上 no-sandbox 权限后扩展和 App 都能读写的共享位置
    public static let sharedLibraryPath = "/var/mobile/Library/PacketLens"
    public static let didUpdateNotification = "com.zaka.packetlens.flowsDidUpdate" as CFString

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.zaka.packetlens.store.io", qos: .utility)
    /// 只在 ioQueue 上读写
    private var writeCount = 0
    private let pruneInterval = 100
    private let maxKeptFiles = 2000

    /// 所有可写的根目录：写入时全部写一遍
    public let writeTargets: [URL]
    /// 所有可读的根目录：读取时取并集
    public let readRoots: [URL]

    /// 实际落点（诊断用，让用户一眼看出扩展和 App 是不是共用一份）
    public let storagePath: String
    public let storageReport: String

    /// 兼容旧调用（CA 文件也存这里）
    public var containerDirectory: URL? { writeTargets.first }

    private init() {
        var writable: [URL] = []
        var readable: [URL] = []

        for root in Self.candidateRoots() {
            if Self.probe(root) {
                writable.append(root)
            }
            let flows = root.appendingPathComponent("flows", isDirectory: true)
            if FileManager.default.isReadableFile(atPath: flows.path) {
                readable.append(root)
            }
        }

        // 最后一档：自己的 tmp。虽然跨进程看不见，但至少不会把记录丢掉
        if writable.isEmpty {
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("PacketLens", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("flows", isDirectory: true),
                                                     withIntermediateDirectories: true)
            writable.append(tmp)
        }
        if readable.isEmpty {
            readable = writable
        }

        writeTargets = writable
        readRoots = readable
        storagePath = writable.first?.path ?? "不可用"

        let names = writable.map { URL(fileURLWithPath: $0.path).lastPathComponent }
        storageReport = "写 \(writable.count) 处（\(names.joined(separator: "、"))）｜读 \(readable.count) 处"
    }

    // MARK: - 候选目录

    private static func candidateRoots() -> [URL] {
        var roots: [URL] = []

        // 1) App Group
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            roots.append(group)
        }

        // 2) 共享 Library（需要 no-sandbox 权限，TrollStore 下通常可用）
        roots.append(URL(fileURLWithPath: sharedLibraryPath, isDirectory: true))
        roots.append(URL(fileURLWithPath: "/var/mobile/Library/Caches/PacketLens", isDirectory: true))

        // 3) 自己的 tmp / Caches
        roots.append(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("PacketLens", isDirectory: true))
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            roots.append(caches.appendingPathComponent("PacketLens", isDirectory: true))
        }

        return roots
    }

    /// 真写一个探针文件再读回来，只有真的通的目录才算数
    private static func probe(_ root: URL) -> Bool {
        let fm = FileManager.default
        let flows = root.appendingPathComponent("flows", isDirectory: true)
        do {
            try fm.createDirectory(at: flows, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let marker = flows.appendingPathComponent(".probe-\(UUID().uuidString)")
        let payload = Data("ok".utf8)
        do {
            try payload.write(to: marker, options: .atomic)
            let back = try Data(contentsOf: marker)
            try? fm.removeItem(at: marker)
            return back == payload
        } catch {
            return false
        }
    }

    // MARK: - 路径

    private func flowsDirectory(in root: URL) -> URL {
        let dir = root.appendingPathComponent("flows", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileName(for flow: CapturedFlow) -> String {
        let ts = Int(flow.startedAt.timeIntervalSince1970 * 1000)
        return "\(ts)-\(flow.id.uuidString).json"
    }

    // MARK: - 写入（扩展侧）

    public func write(_ flow: CapturedFlow) {
        guard let data = try? JSONEncoder().encode(flow) else { return }
        let name = fileName(for: flow)
        let targets = writeTargets
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            for root in targets {
                let url = root.appendingPathComponent("flows", isDirectory: true).appendingPathComponent(name)
                try? data.write(to: url, options: .atomic)
            }
            self.writeCount += 1
            // 写扇出到多个目录，占空间是过去的几倍，必须有人管回收
            if self.writeCount % self.pruneInterval == 0 {
                self.pruneIfNeeded(maxCount: self.maxKeptFiles)
            }
        }
    }

    public func writeSync(_ flow: CapturedFlow) {
        guard let data = try? JSONEncoder().encode(flow) else { return }
        let name = fileName(for: flow)
        for root in writeTargets {
            let url = root.appendingPathComponent("flows", isDirectory: true).appendingPathComponent(name)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 从扩展拿到记录后写进本进程能写的目录（跨进程存储不通时的后路）
    public func ingest(_ flows: [CapturedFlow]) {
        guard let root = writeTargets.first else { return }
        let dir = flowsDirectory(in: root)
        for flow in flows {
            guard let data = try? JSONEncoder().encode(flow) else { continue }
            try? data.write(to: dir.appendingPathComponent(fileName(for: flow)), options: .atomic)
        }
    }

    // MARK: - 读取（App 侧）

    public func loadAll(limit: Int = 3000) -> [CapturedFlow] {
        var merged: [String: URL] = [:]

        for root in readRoots {
            let dir = root.appendingPathComponent("flows", isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where name.hasSuffix(".json") {
                if merged[name] == nil {
                    merged[name] = dir.appendingPathComponent(name)
                }
            }
        }

        let recent = merged.keys.sorted(by: >).prefix(limit)
        let decoder = JSONDecoder()
        var result: [CapturedFlow] = []
        result.reserveCapacity(recent.count)

        for name in recent {
            guard let url = merged[name],
                  let data = try? Data(contentsOf: url),
                  let flow = try? decoder.decode(CapturedFlow.self, from: data) else { continue }
            result.append(flow)
        }
        return result
    }

    public func countAll() -> Int {
        var names = Set<String>()
        for root in readRoots {
            let dir = root.appendingPathComponent("flows", isDirectory: true)
            guard let list = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in list where name.hasSuffix(".json") {
                names.insert(name)
            }
        }
        return names.count
    }

    public func delete(id: UUID) {
        for root in writeTargets {
            let dir = flowsDirectory(in: root)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where name.contains(id.uuidString) {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    public func clear() {
        var roots = writeTargets
        for root in readRoots where !roots.contains(root) { roots.append(root) }

        for root in roots {
            let dir = flowsDirectory(in: root)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    public func totalSize() -> Int64 {
        var seen = Set<String>()
        var total: Int64 = 0

        for root in readRoots {
            let dir = root.appendingPathComponent("flows", isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where name.hasSuffix(".json") {
                guard !seen.contains(name) else { continue }
                seen.insert(name)
                if let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path),
                   let size = attrs[.size] as? Int64 {
                    total += size
                }
            }
        }
        return total
    }

    /// 清理最旧的记录，保持每个落点都不超量
    public func pruneIfNeeded(maxCount: Int = 3000) {
        for root in writeTargets {
            let dir = flowsDirectory(in: root)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            let files = names.filter { $0.hasSuffix(".json") }.sorted(by: >)
            guard files.count > maxCount else { continue }
            for name in files.dropFirst(maxCount) {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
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
