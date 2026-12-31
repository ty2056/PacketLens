import SwiftUI
import UIKit

struct FlowDetailView: View {

    let flow: CapturedFlow

    @EnvironmentObject var tunnel: TunnelController

    @State private var full: CapturedFlow?
    @State private var loading = false
    @State private var loadNote: String?
    @State private var tab: Int = 0
    @State private var copied = false
    /// 认证/会话类头默认遮盖，点一下才展开
    @State private var revealSecrets = false
    @AppStorage("pl.redactHeaders") private var redactHeaders = true

    private let tabs = ["概览", "请求头", "请求体", "响应头", "响应体"]

    /// 列表传进来的是摘要（无 body），点开后再向扩展取完整那一条
    private var display: CapturedFlow { full ?? flow }

    /// 有摘要标记但 body 还没到
    private var bodyPending: Bool {
        flow.isSummary == true && full == nil
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summaryCard
                if bodyPending {
                    fetchBanner
                }
                tabSelector
                contentCard
            }
            .padding(14)
        }
        .background(Color(white: 0.06).ignoresSafeArea())
        .navigationTitle(display.host)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = currentText
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
            }
        }
        .task { await loadFull() }
    }

    // MARK: - 取完整记录

    private func loadFull() async {
        guard flow.isSummary == true, full == nil else { return }

        // 先看本地有没有（之前取过一次就存下来了）。
        // 本地存的是上一轮状态（比如 pending）就重新取，避免详情停在半截。
        if let local = FlowStore.shared.loadOne(id: flow.id),
           local.isSummary != true,
           local.status == flow.status {
            await MainActor.run { self.full = local }
            return
        }

        await MainActor.run { self.loading = true }
        let got = await tunnel.fetchFullFlow(id: flow.id)
        let running = tunnel.isRunning

        await MainActor.run {
            self.loading = false
            if let got = got {
                self.full = got
                self.loadNote = nil
            } else {
                self.loadNote = running
                    ? "扩展没有返回内容，这条可能已经被扩展清理了"
                    : "抓包已停止，完整内容要等扩展跑起来才能取回（重新开启抓包后重进这一页）"
            }
        }
    }

    // MARK: - 待取提示

    private var fetchBanner: some View {
        HStack(spacing: 8) {
            if loading {
                ProgressView().scaleEffect(0.7)
            } else {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            Text(loading ? "正在从扩展取回完整内容…" : (loadNote ?? "完整内容尚未加载"))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color(white: 0.1))
        .cornerRadius(9)
    }

    // MARK: - 概览

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(display.method)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.plAccent)
                    .cornerRadius(5)

                if let code = display.statusCode {
                    StatusPill(text: "\(code) \(HTTPStatusText.text(for: code))",
                               color: codeColor(code))
                } else if display.status == .failed {
                    StatusPill(text: "FAILED", color: .red)
                }

                Spacer()
            }

            Text(display.url)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.primary)
                .textSelection(.enabled)

            HStack(spacing: 16) {
                metaItem("耗时", display.durationMs.map { "\($0) ms" } ?? "-")
                metaItem("请求", formatBytes(display.requestSize))
                metaItem("响应", formatBytes(display.responseSize))
                if let ct = display.contentType {
                    metaItem("类型", shortType(ct))
                }
            }

            if let err = display.errorMessage {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
            }

            if display.isTruncated {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "scissors")
                        .font(.system(size: 10))
                    Text("内容被截断：只保留了前面 \(display.responseBody?.count ?? 0) 字节"
                         + (display.responseFullSize.map { "（原始 \($0) 字节）" } ?? "")
                         + "。导出的 HAR 里也会这么标。")
                        .font(.system(size: 10))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundColor(Color(red: 0.95, green: 0.70, blue: 0.30))
            }

            if let t = display.transport, t != .decrypted {
                HStack(spacing: 6) {
                    Text(t.label)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(white: 0.18))
                        .cornerRadius(4)
                    if let reason = display.bypassLabel {
                        Text(reason)
                            .font(.system(size: 10))
                    }
                    Spacer(minLength: 0)
                }
                .foregroundColor(.secondary)
            }

            if let note = display.note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11))
        .cornerRadius(14)
    }

    private func metaItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 9)).foregroundColor(.secondary)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        }
    }

    private func shortType(_ ct: String) -> String {
        let base = ct.split(separator: ";").first.map(String.init) ?? ct
        return base.replacingOccurrences(of: "application/", with: "")
    }

    private func codeColor(_ code: Int) -> Color {
        switch code {
        case 200..<300: return .plAccent
        case 300..<400: return Color(red: 0.55, green: 0.65, blue: 0.95)
        case 400..<500: return Color(red: 0.95, green: 0.70, blue: 0.30)
        default: return Color(red: 0.95, green: 0.38, blue: 0.38)
        }
    }

    // MARK: - Tab

    private var tabSelector: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { index, title in
                    Button {
                        tab = index
                    } label: {
                        Text(title)
                            .font(.system(size: 12, weight: tab == index ? .semibold : .regular))
                            .foregroundColor(tab == index ? .black : .secondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(tab == index ? Color.plAccent : Color(white: 0.14))
                            .cornerRadius(7)
                    }
                }
            }
        }
    }

    // MARK: - 内容

    private var contentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch tab {
            case 0:
                overviewContent
            case 1:
                headersView(display.requestHeaders)
            case 2:
                bodyView(display.requestBody, contentType: display.requestContentType)
            case 3:
                headersView(display.responseHeaders)
            default:
                bodyView(display.responseBody, contentType: display.contentType)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11))
        .cornerRadius(14)
    }

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Scheme", display.scheme.uppercased())
            row("Host", display.host)
            row("Port", "\(display.port)")
            row("Path", display.path)
            row("Method", display.method)
            if let code = display.statusCode {
                row("Status", "\(code) \(HTTPStatusText.text(for: code))")
            }
            if let d = display.durationMs {
                row("Duration", "\(d) ms")
            }
            row("Request Size", formatBytes(display.requestSize))
            row("Response Size", formatBytes(display.responseSize))
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(key)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func headersView(_ headers: [HeaderPair]) -> some View {
        Group {
            if headers.isEmpty {
                Text("无")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if redactHeaders && headers.contains(where: { HeaderRedactor.isSensitive($0.name) }) {
                        HStack(spacing: 6) {
                            Image(systemName: revealSecrets ? "eye.slash" : "eye")
                                .font(.system(size: 10))
                            Text(revealSecrets ? "遮盖认证头" : "显示认证头")
                                .font(.system(size: 11))
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(.plAccent)
                        .contentShape(Rectangle())
                        .onTapGesture { revealSecrets.toggle() }
                    }

                    ForEach(headers) { h in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.name)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.plAccent)
                            Text(displayValue(h))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(masked(h) ? .secondary : .primary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func masked(_ h: HeaderPair) -> Bool {
        redactHeaders && HeaderRedactor.isSensitive(h.name) && !revealSecrets
    }

    private func displayValue(_ h: HeaderPair) -> String {
        masked(h) ? HeaderRedactor.mask(h.value) : h.value
    }

    @ViewBuilder
    private func bodyView(_ data: Data?, contentType: String?) -> some View {
        if bodyPending {
            Text(loading ? "正在取回…" : "内容尚未加载")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if let data = data, !data.isEmpty {
            if let ct = contentType?.lowercased(), ct.hasPrefix("image/"),
               let ui = UIImage(data: data) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFit()
                        .cornerRadius(8)
                    Text("\(data.count) 字节")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(display.prettyBody(data))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(data.count) 字节")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
        } else {
            Text("无内容")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 复制

    private var currentText: String {
        switch tab {
        case 0:
            return "\(display.method) \(display.url)"
        case 1:
            return display.requestHeaders.map { "\($0.name): \(displayValue($0))" }.joined(separator: "\n")
        case 2:
            return display.prettyBody(display.requestBody)
        case 3:
            return display.responseHeaders.map { "\($0.name): \(displayValue($0))" }.joined(separator: "\n")
        default:
            return display.prettyBody(display.responseBody)
        }
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes > 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / 1024 / 1024) }
        if bytes > 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }
}
