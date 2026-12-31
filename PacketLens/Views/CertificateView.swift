import SwiftUI
import UIKit
import CryptoKit

struct CertificateView: View {

    @State private var caReady = false
    @State private var generating = false
    @State private var errorText: String?
    @State private var shareURL: URL?
    @State private var showShare = false
    @State private var fingerprint: String = ""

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
        .onAppear { refresh() }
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
                    Text(caReady ? "根证书已就绪" : "根证书未生成")
                        .font(.system(size: 15, weight: .semibold))
                    Text(caReady ? "PacketLens Root CA" : "生成后才能解密 HTTPS")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            if caReady && !fingerprint.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SHA-256 指纹")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    Text(fingerprint)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Color(white: 0.6))
                        .textSelection(.enabled)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.07))
                .cornerRadius(8)
            }

            if let errorText = errorText {
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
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
                generateIfNeeded(force: false)
            } label: {
                HStack {
                    Image(systemName: generating ? "hourglass" : "key.horizontal.fill")
                    Text(generating ? "正在生成…" : (caReady ? "重新生成根证书" : "生成根证书"))
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(white: 0.15))
                .cornerRadius(11)
            }
            .disabled(generating)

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
            Text("这张根证书只在本机生成、只在本机使用，私钥不会离开设备。它会让你这台手机上的 TLS 流量可以被本 App 解密——所以别把导出的证书或 PEM 发给别人，用完可以在「证书信任设置」里随时关掉。")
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

    private func refresh() {
        generating = true
        DispatchQueue.global(qos: .userInitiated).async {
            var ok = false
            var fp = ""
            do {
                let info = try CertificateFactory.shared.ensureRootCA()
                ok = true
                fp = sha256Hex(info.der)
            } catch {
                ok = false
            }
            DispatchQueue.main.async {
                caReady = ok
                fingerprint = fp
                generating = false
            }
        }
    }

    private func generateIfNeeded(force: Bool) {
        generating = true
        errorText = nil

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                if force {
                    CertificateFactory.shared.resetLeafCache()
                }
                let info = try CertificateFactory.shared.ensureRootCA()
                let fp = sha256Hex(info.der)
                DispatchQueue.main.async {
                    caReady = true
                    fingerprint = fp
                    generating = false
                }
            } catch {
                DispatchQueue.main.async {
                    errorText = error.localizedDescription
                    generating = false
                }
            }
        }
    }

    private func exportMobileConfig() {
        do {
            let info = try CertificateFactory.shared.ensureRootCA()
            let uuid1 = UUID().uuidString
            let uuid2 = UUID().uuidString
            let b64 = info.der.base64EncodedString(options: [.lineLength64Characters])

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
                        <string>PacketLens 根证书，用于解密 HTTPS 流量</string>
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
            shareURL = url
            showShare = true
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func exportPEM() {
        do {
            let pem = try CertificateFactory.shared.rootCAPEM()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("PacketLens-CA.pem")
            try pem.data(using: .utf8)?.write(to: url, options: .atomic)
            shareURL = url
            showShare = true
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - SHA256

func sha256Hex(_ data: Data) -> String {
    let digest = SHA256.hash(data: data)
    return digest.map { String(format: "%02X", $0) }.joined(separator: ":")
}
