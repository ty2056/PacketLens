import Foundation

/// 跨进程存储：隧道扩展写入，主 App 读取。
///
/// ⚠️ 这里**绝对不调用** FileManager.containerURL(forSecurityApplicationGroupIdentifier:)。
/// 该 API 在「entitlement 里写了 App Group、但系统容器管理服务不认」的场景下不是返回 nil，
/// 而是抛出一个 Objective-C 异常，Swift 的 try/catch 完全拦不住——进程当场终止。
/// TrollStore 假签名下 application-groups 恰恰就是这种「声明了但容器建不出来」的状态，
/// 所以上一版只要一启动就闪退，崩在真正画出界面之前。
///
/// 现在的做法：
/// 1. 每个进程只读写**自己容器内**的目录（Application Support / tmp / Caches），
///    这几处永远有权限，不存在跨沙箱问题，也就没有任何可以崩的地方；
/// 2. 跨进程共享不走文件系统，走隧道会话（TunnelController.pullFlows → 扩展 handleAppMessage 的 flows 命令），
///    扩展把记录 encode 成 JSON 通过 provider message 送回主 App，主 App 写进自己的容器。
///
/// 代价是记录不是实时落盘到同一个目录，主 App 每几秒拉一次，视觉上没差别。
public final class FlowStore {

    public static let shared = FlowStore()

    public static let appGroupID = "group.com.zaka.packetlens"
    public static let didUpdateNotification = "com.zaka.packetlens.flowsDidUpdate" as CFString

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.zaka.packetlens.store.io", qos: .utility)
    /// 只在 ioQueue 上读写
    private var writeCount = 0
    private let pruneInterval = 100
    private let maxKeptFiles = 2000

    /// 记录保留天数。抓包内容里有 token / cookie / 请求体，
    /// 没有上限的留存就是一份躺着不动的凭据库。默认 7 天，可在设置里改。
    public static let retainDaysKey = "packetlens.retainDays"
    public static var retainDays: Int {
        let v = UserDefaults.standard.integer(forKey: retainDaysKey)
        return v == 0 ? 7 : max(1, v)
    }

    /// 记录文件的写盘选项：加密到「首次解锁后可读」。
    /// 不用 completeFileProtection（设备一锁屏扩展就写不进去，后台抓包直接断）。
    private static let writeOptions: Data.WritingOptions =
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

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

    /// 只返回**本进程一定能写**的目录。
    /// 不碰 App Group、不碰 /var/mobile 下的共享位置：前者会抛 Objective-C 异常直接杀进程，
    /// 后者在没有 no-sandbox 权限时虽然只是失败，但每次都白跑一遍探针。
    private static func candidateRoots() -> [URL] {
        var roots: [URL] = []
        let fm = FileManager.default

        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            roots.append(support.appendingPathComponent("PacketLens", isDirectory: true))
        }
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            roots.append(caches.appendingPathComponent("PacketLens", isDirectory: true))
        }
        roots.append(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("PacketLens", isDirectory: true))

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
                try? data.write(to: url, options: Self.writeOptions)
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
            try? data.write(to: url, options: Self.writeOptions)
        }
    }

    /// 从扩展拿到记录后写进本进程能写的目录（跨进程共享的唯一通道）
    /// overwrite = true 时用新内容覆盖同名文件（摘要升级成完整记录、或状态从 pending 变 completed）
    public func ingest(_ flows: [CapturedFlow], overwrite: Bool = false) {
        guard let root = writeTargets.first else { return }
        let dir = flowsDirectory(in: root)
        for flow in flows {
            let url = dir.appendingPathComponent(fileName(for: flow))
            if !overwrite && fm.fileExists(atPath: url.path) { continue }
            guard let data = try? JSONEncoder().encode(flow) else { continue }
            try? data.write(to: url, options: Self.writeOptions)
        }
    }

    // MARK: - 读取（App 侧）

    private func mergedFiles() -> [String: URL] {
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
        return merged
    }

    public func loadAll(limit: Int = 3000) -> [CapturedFlow] {
        loadPage(limit: limit, offset: 0)
    }

    /// 按时间倒序分页读取。文件名以毫秒时间戳开头，所以按名字倒排就是按时间倒排。
    public func loadPage(limit: Int, offset: Int) -> [CapturedFlow] {
        let files = mergedFiles()
        let names = Array(files.keys.sorted(by: >)
            .dropFirst(max(0, offset))
            .prefix(max(0, limit)))

        let decoder = JSONDecoder()
        var result: [CapturedFlow] = []
        result.reserveCapacity(names.count)

        for name in names {
            guard let url = files[name],
                  let data = try? Data(contentsOf: url),
                  let flow = try? decoder.decode(CapturedFlow.self, from: data) else { continue }
            result.append(flow)
        }
        return result
    }

    /// 按 id 取单条完整记录（详情页点开时才用）
    public func loadOne(id: UUID) -> CapturedFlow? {
        let files = mergedFiles()
        let key = id.uuidString
        guard let match = files.keys.first(where: { $0.contains(key) }),
              let url = files[match],
              let data = try? Data(contentsOf: url),
              let flow = try? JSONDecoder().decode(CapturedFlow.self, from: data) else { return nil }
        return flow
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

    /// 清理：先删超过保留期的，再按数量截断。
    /// 文件名以毫秒时间戳开头，看名字就知道多老，不用去读每个文件的属性。
    public func pruneIfNeeded(maxCount: Int = 3000) {
        let cutoffMs = Int(Date().addingTimeInterval(-Double(Self.retainDays) * 86_400)
            .timeIntervalSince1970 * 1000)

        for root in writeTargets {
            let dir = flowsDirectory(in: root)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }

            for name in names where name.hasSuffix(".json") {
                guard let ms = timestampPrefix(of: name), ms < cutoffMs else { continue }
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }

            guard let after = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            let files = after.filter { $0.hasSuffix(".json") }.sorted(by: >)
            guard files.count > maxCount else { continue }
            for name in files.dropFirst(maxCount) {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    private func timestampPrefix(of fileName: String) -> Int? {
        guard let dash = fileName.firstIndex(of: "-") else { return nil }
        return Int(fileName[fileName.startIndex..<dash])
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
