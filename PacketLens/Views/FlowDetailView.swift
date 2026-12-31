import SwiftUI
import UIKit

struct FlowDetailView: View {

    let flow: CapturedFlow

    @State private var tab: Int = 0
    @State private var copied = false

    private let tabs = ["概览", "请求头", "请求体", "响应头", "响应体"]

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summaryCard
                tabSelector
                contentCard
            }
            .padding(14)
        }
        .background(Color(white: 0.06).ignoresSafeArea())
        .navigationTitle(flow.host)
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
    }

    // MARK: - 概览

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(flow.method)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.plAccent)
                    .cornerRadius(5)

                if let code = flow.statusCode {
                    StatusPill(text: "\(code) \(HTTPStatusText.text(for: code))",
                               color: codeColor(code))
                } else if flow.status == .failed {
                    StatusPill(text: "FAILED", color: .red)
                }

                Spacer()
            }

            Text(flow.url)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.primary)
                .textSelection(.enabled)

            HStack(spacing: 16) {
                metaItem("耗时", flow.durationMs.map { "\($0) ms" } ?? "-")
                metaItem("请求", formatBytes(flow.requestSize))
                metaItem("响应", formatBytes(flow.responseSize))
                if let ct = flow.contentType {
                    metaItem("类型", shortType(ct))
                }
            }

            if let err = flow.errorMessage {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
            }

            if let note = flow.note {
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
                headersView(flow.requestHeaders)
            case 2:
                bodyView(flow.requestBody, contentType: flow.requestContentType)
            case 3:
                headersView(flow.responseHeaders)
            default:
                bodyView(flow.responseBody, contentType: flow.contentType)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11))
        .cornerRadius(14)
    }

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Scheme", flow.scheme.uppercased())
            row("Host", flow.host)
            row("Port", "\(flow.port)")
            row("Path", flow.path)
            row("Method", flow.method)
            if let code = flow.statusCode {
                row("Status", "\(code) \(HTTPStatusText.text(for: code))")
            }
            if let d = flow.durationMs {
                row("Duration", "\(d) ms")
            }
            row("Request Size", formatBytes(flow.requestSize))
            row("Response Size", formatBytes(flow.responseSize))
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
                    ForEach(headers) { h in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.name)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.plAccent)
                            Text(h.value)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.primary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bodyView(_ data: Data?, contentType: String?) -> some View {
        if let data = data, !data.isEmpty {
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
                    Text(flow.prettyBody(data))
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
            return "\(flow.method) \(flow.url)"
        case 1:
            return flow.requestHeaders.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
        case 2:
            return flow.prettyBody(flow.requestBody)
        case 3:
            return flow.responseHeaders.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
        default:
            return flow.prettyBody(flow.responseBody)
        }
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes > 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / 1024 / 1024) }
        if bytes > 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }
}
