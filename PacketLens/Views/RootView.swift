import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var tunnel: TunnelController

    @State private var selection: Int = 0

    var body: some View {
        TabView(selection: $selection) {
            FlowListView()
                .tabItem {
                    Label("流量", systemImage: "waveform.path.ecg")
                }
                .tag(0)

            CertificateView()
                .tabItem {
                    Label("证书", systemImage: "checkmark.seal")
                }
                .tag(1)

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
                .tag(2)
        }
        .accentColor(Color(red: 0.20, green: 0.78, blue: 0.62))
        .task {
            _ = try? await tunnel.prepare()
        }
    }
}

// MARK: - 通用组件

struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16))
            .cornerRadius(6)
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
                .textCase(.uppercase)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11))
        .cornerRadius(14)
    }
}

extension Color {
    static let plAccent = Color(red: 0.20, green: 0.78, blue: 0.62)
    static let plAccent2 = Color(red: 0.35, green: 0.55, blue: 0.95)
}
