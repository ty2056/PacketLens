# PacketLens

iOS 端 HTTP/HTTPS 抓包分析工具。Network Extension 真隧道 + 内置 MITM 引擎，自签根证书、动态签发域名证书，抓到的流量在 App 里做结构化展示和分析。

面向 TrollStore 环境（iOS 14.0b2 – 16.6.1），不需要 $99 开发者账号。

---

## 一、能力边界（先说清楚，免得装完失望）

**能抓**
- 走系统网络设置的请求：NSURLSession、WebKit、以及绝大多数第三方 App 的 HTTP/HTTPS 流量
- HTTP/1.1 全量：GET/POST/PUT/PATCH/DELETE、Header、Query、Body、Cookie
- gzip / deflate 自动解压
- JSON / 文本 / 图片响应直接看

**抓不到**
- 自带网络栈、不走系统代理的 App（部分游戏、部分 IM 的私有协议）
- 开了证书固定（SSL Pinning）的目标 —— 这是对方主动防 MITM，不是工具问题
- 非 HTTP 的原始 TCP/UDP 流量（本项目不做 IP 层劫持）

> 为什么不做 IP 层全量劫持：那需要在扩展里塞一整套用户态 TCP/IP 栈（lwIP 那一套），
> 工程量和维护成本翻几倍，稳定性反而下降。当前方案用系统代理接管，覆盖日常调试的绝大多数场景。

---

## 二、编译出 ipa

`.ipa` 必须由 macOS 上的 Xcode 产出，Windows / Linux 做不了。

### 方式 A：本地 Mac

```bash
brew install ldid        # 假签名工具
./build.sh               # 产物在 build/PacketLens.ipa
```

或者直接双击 `PacketLens.xcodeproj`，选 `PacketLens` scheme，真机运行。

### 方式 B：没有 Mac，用 GitHub Actions

把整个目录推到一个 GitHub 仓库，Actions 里手动跑一次 `Build IPA`，
跑完在 Artifacts 里下 `PacketLens-ipa`。

`.github/workflows/build.yml` 已经配好了，不用改。

---

## 三、安装

1. 把 `PacketLens.ipa` 传到手机（AirDrop / 文件 App / 爱思助手都行）
2. 用 TrollStore 打开这个 ipa → `Install`
3. 首次启动点顶部「已停止」开关，系统弹「添加 VPN 配置」→ 允许 → 验证密码

TrollStore 会自动保留 ipa 里的 entitlements，所以 Network Extension 权限能正常生效。

---

## 四、开始抓包

**第一步：装根证书（只做一次）**

App 里进「证书」页：

1. 点「生成根证书」
2. 点「安装证书（.mobileconfig）」，存到「文件」或分享给 Safari 打开
3. 系统提示「已下载描述文件」→ 设置 → 安装 → 输密码 → 再点安装
4. **设置 → 通用 → 关于本机 → 滑到最底 → 证书信任设置 → 打开 PacketLens Root CA**

第 4 步不做，HTTPS 会全部报证书错误 —— 这是 iOS 的硬性要求。

**第二步：开抓包**

回到「流量」页，点顶部开关。然后正常用手机，请求会实时出现在列表里。

**第三步：分析**

- 点任意一条看详情：概览 / 请求头 / 请求体 / 响应头 / 响应体
- 搜索框支持按 URL、域名、方法、响应内容搜
- 右上角菜单可以按域名聚合筛选、导出 HAR、清空记录

导出的 HAR 可以直接拖进 Chrome DevTools 或 Charles 里看。

---

## 五、代码结构

```
Shared/                       两个 target 共用
├── DER.swift                 ASN.1 DER 编码器
├── CertificateFactory.swift  根 CA 生成、叶子证书签发、SecIdentity 构造
├── FlowModels.swift          数据模型 + HAR 导出
└── FlowStore.swift           跨进程存储（App Group，退化到共享 tmp）

PacketLens/                   主 App
├── PacketLensApp.swift
├── TunnelController.swift    NETunnelProviderManager 管理
├── AppModel.swift            列表状态与过滤
├── Views/                    SwiftUI 界面
└── Assets.xcassets

PacketTunnel/                 网络扩展
├── PacketTunnelProvider.swift  隧道入口，下发代理设置
├── MITMProxy.swift             CONNECT 分流 + TLS 前端端口管理
├── HTTPSession.swift           解密后的请求转发与抓取
└── HTTPParser.swift            HTTP/1.1 解析、chunked、gzip
```

### 关键设计

**为什么每个域名单独一个 TLS 端口**

TLS 握手时要当场出示该域名的证书。如果所有域名共用一个监听端口，
就只能靠连接到达顺序去猜该签哪张证书，并发下必然错配。
这里改成：每个域名首次出现时分配一个本地端口（18888 起），
端口和域名一一绑定，握手时不需要任何猜测。

**证书怎么来的**

不依赖 keychain —— TrollStore 假签名环境下 keychain 经常返回
`errSecMissingEntitlement`。改为内存里直接构造 SecIdentity
（Security.framework 的 `SecIdentityCreate` 符号），拿不到才退回 keychain。
根证书和私钥存在 App Group 容器里，重启不会换 CA（换了用户得重装证书）。

**为什么只宣告 http/1.1**

ALPN 里只报 `http/1.1`，客户端就会用 HTTP/1.1 而不是 h2。
h2 要额外做帧层解析，收益不大，先不背这个复杂度。

---

## 六、开了抓包没网 / 抓不到包，怎么查

「设置」页有个**运行自检**，一次能看出断在哪一环，它会给三行：

```
扩展：已运行，端口 8888
HTTP 链路：正常 / 不通
HTTPS 解密：正常 / 证书未信任(-1202)
```

对着结果看：

| 现象 | 原因 | 怎么办 |
|---|---|---|
| 扩展：没有响应 | 隧道没起来，扩展崩了 | 关掉开关重开；还不行看 Xcode 设备日志里的 `com.zaka.packetlens` |
| HTTP 链路：不通 | 系统代理没把请求送进来 | 关掉再开一次抓包；确认没和别的代理类 App 同时开 |
| HTTPS 解密：证书未信任 | 根证书没装或没信任 | 证书页四步重走一遍，第 4 步的信任开关最容易漏 |
| 某个 App 一开抓包就断网 | 它做了证书固定（pinning），不吃我们的证书 | 设置页打开「只转发不解密」，或者告诉我域名，我加进直通名单 |

**「只转发不解密」是救急开关**：打开后所有 HTTPS 原样转发，网络立刻恢复正常，
代价是看不到 HTTPS 的请求内容（HTTP 明文还照抓）。排查期间先开着，定位完再关。

---

## 七、已知限制

- 响应体默认全量缓存到磁盘，单个大文件（视频流）会占空间；「设置」页可以看占用并清空
- WebSocket 只记录握手请求，不抓帧
- 不做请求重放 / 断点改包（后续可以加）
- HTTP/2 目标会被降级到 HTTP/1.1（绝大多数服务器都支持，极少例外）

---

## 八、安全说明

根证书私钥只在本机生成、只存在本机 App Group 容器里，不上传、不外发。
它能让这台设备上的 TLS 流量被本 App 解密 —— 所以：

- 别把导出的证书或 PEM 发给别人
- 不用的时候，去「证书信任设置」把开关关掉
- 公共设备上别装

---

## 九、重新生成工程文件

`PacketLens.xcodeproj` 由脚本生成（手写 pbxproj 容易 UUID 错位）：

```bash
python3 scripts/gen_pbxproj.py
```

改过文件结构后跑一次即可。
