import SwiftUI
import UIKit

struct FlowListView: View {

    @EnvironmentObject var model: AppModel
    @EnvironmentObject var tunnel: TunnelController

    @State private var showHostSheet = false
    @State private var showClearConfirm = false
    @State private var shareURL: URL?
    @State private var showShare = false

    /// 覆盖范围的说明只自动出现一次。写在设置页深处没人看，
    /// 用户第一次发现「某个 App 抓不到」就该知道这是能力边界，不是它坏了。
    @AppStorage("pl.coverageNoticeDismissed") private var coverageNoticeDismissed = false

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                statusBar
                if !coverageNoticeDismissed { coverageNotice }
                searchBar
                filterBar
                Divider().background(Color(white: 0.2))
                flowList
            }
            .background(Color(white: 0.06).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("PacketLens")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            if let url = model.exportHAR() {
                                shareURL = url
                                showShare = true
                            }
                        } label: {
                            Label("导出 HAR", systemImage: "square.and.arrow.up")
                        }

                        Button {
                            showHostSheet = true
                        } label: {
                            Label("按域名筛选", systemImage: "line.3.horizontal.decrease.circle")
                        }

                        Divider()

                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Label("清空记录", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .sheet(isPresented: $showHostSheet) {
            HostPickerView()
                .environmentObject(model)
        }
        .sheet(isPresented: $showShare) {
            if let url = shareURL {
                ShareSheet(items: [url])
            }
        }
        .alert("清空所有抓包记录？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { model.clear() }
        } message: {
            Text("清空后无法恢复")
        }
    }

    // MARK: - 状态条

    private var statusBar: some View {
        HStack(spacing: 12) {
            Button {
                Task { await tunnel.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(tunnel.isRunning ? Color.plAccent : Color(white: 0.35))
                        .frame(width: 8, height: 8)
                    Text(tunnel.isRunning ? "抓包中" : "已停止")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(tunnel.isRunning ? .plAccent : .secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(white: 0.12))
                .cornerRadius(9)
            }

            Spacer()

            let stats = model.statistics
            HStack(spacing: 14) {
                statItem("\(stats.total)", "总请求")
                statItem("\(stats.success)", "成功")
                statItem("\(stats.failed)", "异常")
                statItem(byteString(stats.bytes), "流量")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func statItem(_ value: String, _ label: String) -> some View {
        VStack(spacing: 1) {
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(.primary)
            Text(label)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
        }
    }

    private func byteString(_ bytes: Int) -> String {
        if bytes > 1024 * 1024 {
            return String(format: "%.1fM", Double(bytes) / 1024 / 1024)
        }
        if bytes > 1024 {
            return String(format: "%.0fK", Double(bytes) / 1024)
        }
        return "\(bytes)B"
    }

    // MARK: - 覆盖范围提示

    private var coverageNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundColor(.plAccent)
            VStack(alignment: .leading, spacing: 3) {
                Text("能看到走系统代理的 HTTP/HTTPS。强制 HTTP/2、证书固定、自带网络栈的 App 抓不到，它们会标成「直通」出现在列表里，不是漏记。")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button {
                coverageNoticeDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(white: 0.1))
    }

    // MARK: - 搜索

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
                .font(.system(size: 13))

            TextField("搜索 URL / 域名 / 内容", text: $model.searchText)
                .font(.system(size: 14))
                .autocapitalization(.none)
                .disableAutocorrection(true)

            if !model.searchText.isEmpty {
                Button {
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(white: 0.13))
        .cornerRadius(10)
        .padding(.horizontal, 14)
    }

    // MARK: - 过滤器

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let host = model.selectedHost {
                    chip(text: host, active: true) {
                        model.selectedHost = nil
                    }
                }

                ForEach(FlowFilter.allCases, id: \.self) { f in
                    chip(text: f.rawValue, active: model.filter == f) {
                        model.filter = f
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func chip(text: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 12, weight: active ? .semibold : .regular))
                .foregroundColor(active ? .black : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(active ? Color.plAccent : Color(white: 0.14))
                .cornerRadius(7)
        }
    }

    // MARK: - 列表

    private var flowList: some View {
        Group {
            if model.filteredFlows.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: tunnel.isRunning ? "antenna.radiowaves.left.and.right" : "pause.circle")
                        .font(.system(size: 42))
                        .foregroundColor(Color(white: 0.28))
                    Text(tunnel.isRunning ? "等待流量…" : "抓包未启动")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.secondary)
                    Text(tunnel.isRunning
                         ? "打开任意 App 触发网络请求"
                         : "点左上角「已停止」开启抓包")
                        .font(.system(size: 12))
                        .foregroundColor(Color(white: 0.4))
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List {
                    ForEach(model.filteredFlows) { flow in
                        NavigationLink(destination: FlowDetailView(flow: flow)) {
                            FlowRow(flow: flow)
                        }
                        .listRowBackground(Color(white: 0.09))
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                model.delete(flow)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .refreshable { model.reload() }
            }
        }
    }
}

// MARK: - 行

struct FlowRow: View {
    let flow: CapturedFlow

    var body: some View {
        HStack(spacing: 10) {
            Text(flow.method.prefix(4))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(methodColor)
                .frame(width: 40, alignment: .leading)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if flow.scheme == "https" {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8))
                            .foregroundColor(Color(white: 0.45))
                    }
                    Text(flow.host)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                Text(flow.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                if let code = flow.statusCode {
                    Text("\(code)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(codeColor(code))
                } else if let t = flow.transport, t == .passthrough || t == .tunnel {
                    // 直通/隧道不是「失败」，它只是没解密。混在 ERR 里会让人以为抓包坏了。
                    Text(t.label)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color(white: 0.16))
                        .cornerRadius(4)
                } else if flow.status == .failed {
                    Text("ERR")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.red)
                } else {
                    ProgressView().scaleEffect(0.6)
                }

                if let reason = flow.bypassLabel {
                    Text(reason)
                        .font(.system(size: 8))
                        .foregroundColor(Color(white: 0.45))
                        .lineLimit(1)
                }

                if let d = flow.durationMs {
                    Text("\(d)ms")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Color(white: 0.42))
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var methodColor: Color {
        switch flow.method.uppercased() {
        case "GET": return .plAccent
        case "POST": return Color(red: 0.95, green: 0.65, blue: 0.25)
        case "PUT", "PATCH": return Color(red: 0.55, green: 0.55, blue: 0.95)
        case "DELETE": return Color(red: 0.95, green: 0.35, blue: 0.35)
        default: return .secondary
        }
    }

    private func codeColor(_ code: Int) -> Color {
        switch code {
        case 200..<300: return .plAccent
        case 300..<400: return Color(red: 0.55, green: 0.65, blue: 0.95)
        case 400..<500: return Color(red: 0.95, green: 0.70, blue: 0.30)
        default: return Color(red: 0.95, green: 0.38, blue: 0.38)
        }
    }
}

// MARK: - 域名选择

struct HostPickerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                ForEach(model.hostSummary, id: \.host) { item in
                    Button {
                        model.selectedHost = item.host
                        dismiss()
                    } label: {
                        HStack {
                            Text(item.host)
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundColor(.primary)
                            Spacer()
                            Text("\(item.count)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("按域名筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - 分享

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
