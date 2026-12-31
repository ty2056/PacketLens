import Foundation
import Combine

/// 抓包数据的展示层状态
///
/// 同 TunnelController：不标 @MainActor，所有 @Published 更新切主线程。
final class AppModel: ObservableObject {

    @Published var flows: [CapturedFlow] = []
    @Published var searchText: String = ""
    @Published var filter: FlowFilter = .all
    @Published var selectedHost: String? = nil
    @Published var autoRefresh: Bool = true

    private var timer: AnyCancellable?
    private let store = FlowStore.shared
    private var observing = false
    private var reloading = false

    init() {
        // ⚠️ 启动时绝不能在主线程读盘。
        // loadAll 要遍历并 JSON 解码最多几千个文件，几秒起步；iOS 启动有硬性时限，
        // 超时的唯一表现就是「点开闪退」，而且崩溃日志里看不出任何业务错误。
        // 所以第一次加载一律扔到后台队列，先把界面画出来。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let all = self.store.loadAll()
            let sorted = all.sorted { $0.startedAt > $1.startedAt }
            DispatchQueue.main.async {
                self.flows = sorted
            }
        }

        if !observing {
            observing = true
            store.observeUpdates { [weak self] in
                self?.reload()
            }
        }
        startAutoRefresh()
    }

    // MARK: - 读取

    func reload() {
        guard !reloading else { return }
        reloading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let all = self.store.loadAll()
            let sorted = all.sorted { $0.startedAt > $1.startedAt }
            DispatchQueue.main.async {
                self.flows = sorted
                self.reloading = false
            }
        }
    }

    func startAutoRefresh() {
        timer?.cancel()
        timer = Timer.publish(every: 2.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self, self.autoRefresh else { return }
                self.reload()
            }
    }

    func setAutoRefresh(_ on: Bool) {
        autoRefresh = on
        if on {
            startAutoRefresh()
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    // MARK: - 过滤

    var filteredFlows: [CapturedFlow] {
        var result = flows

        if let host = selectedHost {
            result = result.filter { $0.host == host }
        }

        result = result.filter { filter.matches($0) }

        let keyword = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        if !keyword.isEmpty {
            result = result.filter { flow in
                flow.url.lowercased().contains(keyword)
                    || flow.method.lowercased().contains(keyword)
                    || flow.hostPath.lowercased().contains(keyword)
                    || (flow.contentType?.lowercased().contains(keyword) ?? false)
                    || (flow.bodyPreview?.lowercased().contains(keyword) ?? false)
                    || (flow.responseBody.flatMap { String(data: $0, encoding: .utf8) }?
                        .lowercased().contains(keyword) ?? false)
            }
        }

        return result
    }

    /// 域名聚合（按请求数排序）
    var hostSummary: [(host: String, count: Int)] {
        var map: [String: Int] = [:]
        for flow in flows {
            map[flow.host, default: 0] += 1
        }
        return map.map { (host: $0.key, count: $0.value) }
            .sorted { $0.count > $1.count }
    }

    var statistics: (total: Int, success: Int, failed: Int, bytes: Int) {
        let success = flows.filter { ($0.statusCode ?? 0) / 100 == 2 }.count
        let failed = flows.filter { $0.status == .failed || (($0.statusCode ?? 0) >= 400) }.count
        let bytes = flows.reduce(0) { $0 + $1.responseSize }
        return (flows.count, success, failed, bytes)
    }

    // MARK: - 操作

    func clear() {
        store.clear()
        reload()
    }

    func delete(_ flow: CapturedFlow) {
        store.delete(id: flow.id)
        reload()
    }

    /// 导出 HAR。默认把 Authorization / Cookie 这类头遮掉 —— 导出的是明文文件，
    /// 随手发给别人就泄一串 token。用户明确要原始值可以关掉。
    func exportHAR(redactSensitive: Bool = true) -> URL? {
        let data = HARExporter.export(flows: filteredFlows, redactSensitive: redactSensitive)
        let name = "packetlens-\(Int(Date().timeIntervalSince1970)).har"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }
}
