import SwiftUI
import UIKit

/// 根证书页
///
/// 关键改动：根证书**由隧道扩展生成并持有**，这一页只负责「向扩展要那张证书 → 导出描述文件」。
/// 以前主 App 自己签一张、扩展又签一张，两张对不上：用户装了 A，扩展拿 B 去签所有域名，
/// 系统握手全部失败 → 表现为「一开抓包就上不了网，一条记录都没有」。
struct CertificateView: View {

    @EnvironmentObject var tunnel: TunnelController

    @State private var ca: TunnelController.CAAsset?
    @State private var loading = false
    @State private var errorText: String?
    @State private var noticeText: String?
    @State private var shareURL: URL?
    @State private var showShare = false
    @State private var showResetConfirm = false

    /// 上一次导出安装过的指纹，用来判断系统里那张是不是已经过期
    @AppStorage("lastExportedCAFingerprint") private var lastExported = ""

    private var caReady: Bool { ca != nil }
    private var fingerprint: String { ca?.sha256 ?? "" }
    private var needsReinstall: Bool {
        caReady && !lastExported.isEmpty && lastExported != fingerprint
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    statusCard
                    actionCard
                    installGuide
                    warningCard
                }
                .padding(14)
            }
            .background(Color(white: 0.06).ignoresSafeArea())
            .navigationTitle("根证书")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .sheet(isPresented: $showShare) {
            if let url = shareURL {
                ShareSheet(items: [url])
            }
        }
        .alert("重新生成根证书？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("重新生成", role: .destructive) {
                Task { await load(reset: true) }
            }
        } message: {
            Text("会换一张新的根证书。系统里已经安装的那张随即失效，必须重新安装描述文件，否则 HTTPS 全部报证书错误。")
        }
        .task { await load(reset: false, allowStart: false) }
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(caReady ? Color.plAccent.opacity(0.18) : Color(white: 0.16))
                        .frame(width: 44, height: 44)
                    Image(systemName: caReady ? "checkmark.seal.fill" : "seal")
                        .font(.system(size: 19))
                        .foregroundColor(caReady ? .plAccent : .secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(caReady ? "根证书已取到" : (loading ? "正在从扩展读取…" : "尚未取到根证书"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(caReady
                         ? "PacketLens Root CA"
                         : (tunnel.isRunning ? "扩展在运行，点下面按钮读取" : "需要先让隧道扩展跑起来"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if loading {
                    ProgressView().scaleEffect(0.8)
                }
            }

            if caReady {
                VStack(alignment: .leading, spacing: 5) {
                    Text("SHA-256 指纹")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Text(fingerprint)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Color(white: 0.62))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let created = ca?.createdAt {
                        Text("生成时间 \(Self.dateText(created))")
                            .font(.system(size: 10))
                            .foregroundColor(Color(white: 0.45))
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.07))
                .cornerRadius(8)
            }

            if needsReinstall {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(Color(red: 0.95, green: 0.70, blue: 0.30))
                    Text("扩展里的根证书换过了，系统里装的那张已经对不上。请重新安装描述文件，并在「证书信任设置」里把旧的那张关掉。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(Color(red: 0.95, green: 0.70, blue: 0.30).opacity(0.09))
                .cornerRadius(9)
            }

            if let errorText = errorText {
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let noticeText = noticeText {
                Text(noticeText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(Color(white: 0.11))
        .cornerRadius(14)
    }

    // MARK: - 操作

    private var actionCard: some View {
        VStack(spacing: 10) {
            Button {
                Task { await load(reset: false) }
            } label: {
                HStack {
                    Image(systemName: loading ? "hourglass" : "arrow.down.circle.fill")
                    Text(caReady ? "从扩展刷新根证书" : "读取根证书")
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(white: 0.15))
                .cornerRadius(11)
            }
            .disabled(loading)

            Button {
                exportMobileConfig()
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                    Text("安装证书（.mobileconfig）")
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .foregroundColor(.black)
                .background(Color.plAccent)
                .cornerRadius(11)
            }
            .disabled(!caReady)
            .opacity(caReady ? 1 : 0.4)

            Button {
                exportPEM()
            } label: {
                HStack {
                    Image(systemName: "doc.text")
                    Text("导出 PEM")
                        .font(.system(size: 14))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(white: 0.15))
                .cornerRadius(11)
            }
            .disabled(!caReady)
            .opacity(caReady ? 1 : 0.4)

            Button {
                showResetConfirm = true
            } label: {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("重新生成根证书")
                        .font(.system(size: 14))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(white: 0.15))
                .cornerRadius(11)
            }
            .disabled(loading)
        }
    }

    // MARK: - 安装指引

    private var installGuide: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("安装步骤")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            step(1, "点上面「安装证书」，存到「文件」或直接分享给 Safari 打开")
            step(2, "系统弹窗 →「允许」→ 打开「设置」→ 顶部出现「已下载描述文件」")
            step(3, "点进去 → 右上角「安装」→ 输入锁屏密码 → 再次「安装」")
            step(4, "设置 → 通用 → 关于本机 → 滑到最底「证书信任设置」→ 打开 PacketLens Root CA 开关")

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 0.95, green: 0.70, blue: 0.30))
                Text("第 4 步不做的话，HTTPS 会全部报证书错误——这是系统要求，不是 App 的问题。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(Color(red: 0.95, green: 0.70, blue: 0.30).opacity(0.09))
            .cornerRadius(9)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.11))
        .cornerRadius(14)
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.black)
                .frame(width: 20, height: 20)
                .background(Color.plAccent)
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 12))
                .foregroundColor(Color(white: 0.82))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 提示

    private var warningCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("关于安全")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
            Text("这张根证书由本机的隧道扩展生成、也只在本机使用，私钥不会离开设备。它会让你这台手机上的 TLS 流量可以被本 App 解密——所以别把导出的证书或 PEM 发给别人，用完可以在「证书信任设置」里随时关掉。")
                .font(.system(size: 11))
                .foregroundColor(Color(white: 0.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.09))
        .cornerRadius(14)
    }

    // MARK: - 逻辑

    /// allowStart = false：只是翻到这一页，不偷偷把抓包打开
    private func load(reset: Bool, allowStart: Bool = true) async {
        await MainActor.run {
            self.loading = true
            self.errorText = nil
            self.noticeText = nil
        }

        var fetched = await tunnel.loadCA(reset: reset, allowStart: allowStart)

        // 用户主动点按钮但隧道没起来：告诉他发生了什么，同时把抓包开起来
        if fetched == nil && allowStart && !tunnel.isRunning {
            await tunnel.start()
            fetched = await tunnel.loadCA(reset: false, allowStart: true)
        }

        let asset = fetched
        let running = tunnel.isRunning

        await MainActor.run {
            self.loading = false
            guard let asset = asset else {
                self.errorText = running
                    ? "扩展没有返回根证书，进去「设置 → 运行自检」看看扩展是不是已经退出"
                    : "还取不到根证书。点这个按钮会自动开启一次抓包，扩展跑起来后才能拿到。"
                return
            }
            self.ca = asset
            if reset {
                self.lastExported = ""
                self.noticeText = "已重新生成。旧的根证书已作废，请重新安装描述文件。"
            }
        }
    }

    private func exportMobileConfig() {
        guard let ca = ca else {
            errorText = "先点上面的按钮从扩展读取根证书"
            return
        }
        do {
            let uuid1 = UUID().uuidString
            let uuid2 = UUID().uuidString
            let b64 = ca.der.base64EncodedString(options: [.lineLength64Characters])

            let profile = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>PayloadContent</key>
                <array>
                    <dict>
                        <key>PayloadCertificateFileName</key>
                        <string>PacketLens Root CA</string>
                        <key>PayloadContent</key>
                        <data>
            \(b64)
                        </data>
                        <key>PayloadDescription</key>
                        <string>PacketLens 根证书，用于解密 HTTPS 流量（\(ca.sha256.prefix(17))…）</string>
                        <key>PayloadDisplayName</key>
                        <string>PacketLens Root CA</string>
                        <key>PayloadIdentifier</key>
                        <string>com.zaka.packetlens.ca.\(uuid1)</string>
                        <key>PayloadType</key>
                        <string>com.apple.security.root</string>
                        <key>PayloadUUID</key>
                        <string>\(uuid1)</string>
                        <key>PayloadVersion</key>
                        <integer>1</integer>
                    </dict>
                </array>
                <key>PayloadDisplayName</key>
                <string>PacketLens CA</string>
                <key>PayloadIdentifier</key>
                <string>com.zaka.packetlens.profile</string>
                <key>PayloadRemovalDisallowed</key>
                <false/>
                <key>PayloadType</key>
                <string>Configuration</string>
                <key>PayloadUUID</key>
                <string>\(uuid2)</string>
                <key>PayloadVersion</key>
                <integer>1</integer>
            </dict>
            </plist>
            """

            let url = FileManager.default.temporaryDirectory.appendingPathComponent("PacketLens-CA.mobileconfig")
            try profile.data(using: .utf8)?.write(to: url, options: .atomic)
            lastExported = ca.sha256
            shareURL = url
            showShare = true
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func exportPEM() {
        guard let ca = ca else {
            errorText = "先点上面的按钮从扩展读取根证书"
            return
        }
        let base64 = ca.der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let pem = "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PacketLens-CA.pem")
        do {
            try pem.data(using: .utf8)?.write(to: url, options: .atomic)
            shareURL = url
            showShare = true
        } catch {
            errorText = error.localizedDescription
        }
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}
