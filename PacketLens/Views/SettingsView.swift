import SwiftUI
import Foundation

struct SettingsView: View {

    @EnvironmentObject var model: AppModel
    @EnvironmentObject var tunnel: TunnelController

    @State private var showClearConfirm = false
    @State private var storageText = "-"
    @State private var showAbout = false
    @State private var diagLines: [String] = []
    @State private var diagRunning = false
    @State private var bypassAll = false
    @State private var syncNote = ""
    @State private var syncing = false

    /// 认证/会话类头是否遮盖（默认开）。关掉之后详情页和 HAR 都是原始值。
    @AppStorage("pl.redactHeaders") private var redactHeaders = true

    var body: some View {
        NavigationView {
            List {
                // 连接
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("抓包状态")
                                .font(.system(size: 14, weight: .medium))
                            Text(tunnel.statusText)
                                .font(.system(size: 11))
                                .foregroundColor(tunnel.isRunning ? .plAccent : .secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { tunnel.isRunning },
                            set: { newValue in
                                Task {
                                    if newValue {
                                        await tunnel.start()
                                    } else {
                                        tunnel.stop()
                                    }
                                }
                            }
                        ))
                        .labelsHidden()
                    }

                    if let error = tunnel.lastError {
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("隧道")
                } footer: {
                    Text("开启后系统会提示添加 VPN 配置，点「允许」并验证面容/密码即可。")
                }

                // 诊断
                Section {
                    Button {
                        runDiag()
                    } label: {
                        HStack {
                            Text("运行自检")
                                .font(.system(size: 14))
                            Spacer()
                            if diagRunning {
                                ProgressView()
                            }
                        }
                    }

                    Button {
                        Task {
                            await tunnel.resetDecisions()
                            await MainActor.run { diagLines = ["已清除解密失败判定，正在重新尝试解密"] }
                        }
                    } label: {
                        Text("重新尝试解密")
                            .font(.system(size: 14))
                    }

                    Button {
                        syncing = true
                        Task {
                            let n = await tunnel.pullSummaries(pageSize: 200, maxPages: 10)
                            await MainActor.run {
                                syncing = false
                                syncNote = n > 0 ? "已从扩展同步 \(n) 条记录" : "扩展里没有新记录（或与本地一致）"
                                model.reload()
                                updateStorage()
                            }
                        }
                    } label: {
                        HStack {
                            Text("立即同步记录")
                                .font(.system(size: 14))
                            Spacer()
                            if syncing {
                                ProgressView()
                            }
                        }
                    }

                    if !syncNote.isEmpty {
                        Text(syncNote)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    // 记录是自动同步的（每 2 秒一次）。这里常显「多久之前同步过」，
                    // 用户能立刻分清「真没流量」和「同步停了」。
                    HStack {
                        Text("最近同步").font(.system(size: 12))
                        Spacer()
                        Text(syncStatusText)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    if !diagLines.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(diagLines, id: \.self) { line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    Toggle(isOn: $bypassAll) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("只转发不解密")
                                .font(.system(size: 14))
                            Text("证书出问题、或者某个 App 一开抓包就没网时打开。网络立刻恢复，代价是看不到 HTTPS 内容。")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .onChange(of: bypassAll) { newValue in
                        Task { await tunnel.setBypassAll(newValue) }
                    }
                } header: {
                    Text("诊断")
                } footer: {
                    Text("开了抓包手机没网、或者列表一直空着，先跑一次自检，能直接看出是代理没通、证书没信任、还是隧道没起来。")
                }

                // 显示
                Section {
                    Toggle(isOn: Binding(
                        get: { model.autoRefresh },
                        set: { model.setAutoRefresh($0) }
                    )) {
                        Text("实时刷新列表")
                            .font(.system(size: 14))
                    }
                } header: {
                    Text("显示")
                }

                // 数据
                Section {
                    HStack {
                        Text("记录条数").font(.system(size: 14))
                        Spacer()
                        Text("\(model.flows.count)")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("占用空间").font(.system(size: 14))
                        Spacer()
                        Text(storageText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    Picker(selection: Binding(
                        get: { FlowStore.retainDays },
                        set: { days in
                            UserDefaults.standard.set(days, forKey: FlowStore.retainDaysKey)
                            // 扩展是另一个进程，得单独告诉它
                            Task { await self.tunnel.pushRetainDays() }
                        }
                    )) {
                        Text("1 天").tag(1)
                        Text("3 天").tag(3)
                        Text("7 天").tag(7)
                        Text("14 天").tag(14)
                        Text("30 天").tag(30)
                    } label: {
                        Text("自动清理").font(.system(size: 14))
                    }

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Text("清空所有记录")
                            .font(.system(size: 14))
                    }
                } header: {
                    Text("数据")
                } footer: {
                    Text("抓包内容里有 token、cookie、请求体，留存越久风险越大。超过保留期的记录会自动删掉。")
                }

                // 隐私
                Section {
                    Toggle(isOn: $redactHeaders) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("遮盖认证信息")
                                .font(.system(size: 14))
                            Text("Authorization、Cookie、Set-Cookie 以及各种 token 的值默认显示成 ••••，导出 HAR 时同样遮盖。")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("隐私")
                } footer: {
                    Text("记录文件按 iOS 数据保护级别写入（首次解锁后可读），设备锁屏不影响后台抓包。根证书私钥只在设备上生成并保存，不会进描述文件，也不会进抓包记录。")
                }

                // 说明
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        bullet("能抓到", "走系统网络设置（NSURLSession / WebKit / 大多数 App 的 HTTP 流量）")
                        bullet("抓不到", "自带网络栈、不走系统代理的 App；强制 HTTP/2 的客户端；证书固定（SSL Pinning）的目标")
                        bullet("会标注", "上面这几种会以「直通」出现在列表里，并写明原因，不会静默丢弃也不影响其他域名解密")
                        bullet("范围", "仅 HTTP/HTTPS；不做原始 TCP/UDP 抓包")
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("能力说明")
                }

                Section {
                    HStack {
                        Text("版本").font(.system(size: 14))
                        Spacer()
                        Text("3.4.0").font(.system(size: 13, design: .monospaced)).foregroundColor(.secondary)
                    }
                    HStack {
                        Text("引擎").font(.system(size: 14))
                        Spacer()
                        Text("MITM + 动态签发").font(.system(size: 12)).foregroundColor(.secondary)
                    }
                } header: {
                    Text("关于")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { updateStorage() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .alert("清空所有抓包记录？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                model.clear()
                updateStorage()
            }
        }
    }

    /// 「刚刚 / N 秒前 / 未同步」
    private var syncStatusText: String {
        guard let last = tunnel.lastSyncAt else { return "未同步" }
        let ago = Int(Date().timeIntervalSince(last))
        if ago < 3 { return "刚刚（\(tunnel.lastSyncCount) 条）" }
        if ago < 60 { return "\(ago) 秒前（\(tunnel.lastSyncCount) 条）" }
        return "\(ago / 60) 分钟前（\(tunnel.lastSyncCount) 条）"
    }

    private func bullet(_ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.plAccent)
                .frame(width: 44, alignment: .leading)
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runDiag() {
        diagRunning = true
        Task {
            let result = await tunnel.diagnose()
            await MainActor.run {
                diagLines = result.lines
                diagRunning = false
            }
        }
    }

    private func updateStorage() {
        DispatchQueue.global(qos: .utility).async {
            let bytes = FlowStore.shared.totalSize()
            let text: String
            if bytes > 1024 * 1024 {
                text = String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
            } else if bytes > 1024 {
                text = String(format: "%.0f KB", Double(bytes) / 1024)
            } else {
                text = "\(bytes) B"
            }
            DispatchQueue.main.async {
                self.storageText = text
            }
        }
    }
}
