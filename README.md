# PacketLens

iOS 端 HTTP/HTTPS 抓包分析工具。Network Extension 真隧道 + 内置 MITM 引擎，自签根证书、动态签发域名证书，抓到的流量在 App 里做结构化展示和分析。

面向 TrollStore 环境（iOS 14.0b2 – 16.6.1），不需要 $99 开发者账号。

---

## 零之前、3.3.0 修掉了「已连接但一个包都不抓」

3.2.0 的实测现象：设置页显示「抓包状态 已连接」，但自检里
「扩展：没有响应 / HTTP 链路：不通 / 记录 0 条」，同时整机没网。

VPN 显示已连接，说明 `startTunnel` 跑完了、系统代理也下发了；而扩展不回消息、
8888 端口也没人监听，说明**扩展进程在那之后死掉了**。系统代理还指着一个死端口，
所以整机断网、一个记录都写不出来。这一版针对这个状态做了四处改动：

### ① 隧道读取循环不再空转

`packetFlow.readPackets` 的回调里原来是无条件同步重挂。一旦系统在没有包的情况下
立刻回调（读失败之后就是这样），这里会变成一个死循环，把 provider 的线程烧在 100% CPU 上——
provider 的消息通道随之堵死，就是「显示已连接、扩展却不响应」。现在空包一律延迟再挂，并给循环设了上限。

### ② 代理监听失效就立刻撤掉系统代理（不再整机断网）

`MITMProxy` 在监听起来之后又失败时回调 provider，provider 重新下发一份**不带代理**的隧道设置。
这样即使抓包引擎挂了，手机网络也立刻恢复，而不是把流量灌进黑洞。

### ③ 把扩展的内存占用压下来

Network Extension 进程的内存上限只有十几 MB 量级。原来单条响应最多留 1 MB、
每个域名开一个 TLS 监听最多 48 个，一个普通网页就能把它顶爆，然后被系统静默掐掉。
现在单条上限 256 KB、TLS 前端上限 24 个。

### ④ 修掉一处编不过的代码

`CertificateFactory.loadRootCAFromDisk()` 里原来引用了尚未声明的 `key`
（`Self.keyKind(of: key)`），这一行是编不过的。现在改成按 EC → RSA 顺序试解密钥。

---

## 零、3.2.0 修掉了「抓不到包」

3.1.0 能装上了，但装上之后的现象是：一开抓包应用就上不了网，列表一条记录都没有。
拆包对照源码逐层核对后，根因是三个叠在一起，第一个就足以让整件事归零。

### ① 主 App 和扩展各自生成了一套根证书（决定性）

`CertificateFactory` 把 CA 存在 `FlowStore.containerDirectory`，也就是**当前进程自己的沙盒容器**。
Network Extension 在 iOS 上是独立进程、独立容器，两边看到的不是同一个目录。于是：

1. App 里点「安装证书」→ App 在自己容器里生成 CA-A，导出描述文件，用户装的是 A
2. 抓包开关一开 → 扩展在自己容器里生成 CA-B（找不到 A，于是新建一张）
3. 扩展全程用 B 给所有域名签叶子证书
4. 手机只信任 A → 收到 B 签的证书，TLS 握手全部失败
5. 同一域名连挂 2 次自动转直通，累计 5 个域名同时失败判定「根证书未信任」，全局直通
6. 直通模式下一行记录都不写 —— 表现就是「上不了网 + 一条都没有」

**改法**：CA 只由扩展生成和持有，成为唯一所有者。主 App 通过 `ca` 消息把 DER 取过来，
只用来导出 `.mobileconfig` 和显示指纹。**主 App 不再生成任何证书。**
「证书」页现在显示 SHA-256 指纹，并记住上次导出的那张：指纹对不上会直接提示重新安装。

### ② 记录是整批带 body 传的，必然超限失败

主 App 每 2 秒发 `flows:400`，扩展返回 400 条**完整记录**（每条 body 上限 1 MB）。
JSON 编码后几十 MB，跨进程消息一定失败、返回 nil，界面就永远停在 0 条。
数据其实抓到了，只是传不过来、看不见。

**改法**：两级传输。
- 列表拉摘要：`flowsum:<limit>:<offset>`，不带 body，只带大小和 1.2 KB 文本预览，单页 200 条（几十 KB）
- 详情按需取：`flowfull:<uuid>`，点开某一条时才要完整那一条，取回后写进本地，下次直接看

### ③ 每个域名一张 RSA 证书 + 每个域名一个 TLS 监听

几十个域名就是几十次 RSA 2048 密钥生成和几十个监听器，扩展内存超限会被系统掐掉，
VPN 跟着掉线 —— 用户看到的是「手机突然没网」。

**改法**：叶子证书换 ECDSA P-256（密钥生成微秒级），TLS 前端上限 48 个按最近使用淘汰。

### 顺带的改动：直通也留痕

以前「没解密成功」就是彻底没有记录。现在直通会记一条 `CONNECT`，
note 写明原因（该域名已转直通 / 本机签不出证书），同域名一分钟一条。
列表不再是空的，而且能直接看出是哪个域名没解开。

### 装这一版要做的两件事

1. **先删掉旧证书**：设置 → 通用 → VPN 与设备管理 里删掉旧的 PacketLens CA 描述文件，
   「证书信任设置」里把旧的开关关掉
2. 装好新包 → 打开「证书」页（会显示新指纹）→ 安装描述文件 → 信任 → 回「设置」点一次「重新尝试解密」

---



3.0.0 点开就闪退，原因是两处，都发生在界面画出来之前，所以看不到任何提示。

### ① entitlements 里的 `com.apple.private.security.no-sandbox`（决定性）

这是 Apple 平台签名的特权 entitlement。TrollStore 的 CoreTrust 绕过了「签名是否有效」，
但绕不过内核对特权 entitlement 的授权检查：假签名二进制带着它，exec 阶段就被杀掉。
表现是图标按下去放大一下、立刻回桌面，没有崩溃弹窗，什么都不显示。

**已删除。** `build.sh` 里也加了一道闸：签名后自动 grep，发现 no-sandbox 直接构建失败，
不会再把这个雷打进包里。

### ② 读取 App Group 容器会抛不可捕获的异常

```swift
FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:)
```

在「entitlements 里声明了 App Group、但系统的容器管理服务不认」时，这个 API 不是返回 nil，
而是抛出一个 **Objective-C 异常** —— Swift 的 `try/catch` 完全拦不住，进程当场终止。
TrollStore 假签名下 application-groups 恰好就是这种状态。

**已彻底不再调用。** 跨进程共享改走 `NETunnelProviderSession.sendProviderMessage`：
主 App 每 2 秒向扩展要一次记录，扩展把 JSON 回传，主 App 写进自己的容器。
不碰文件系统共享，也就不存在能被沙箱拒绝的路径。

顺带把 `application-identifier` 补上了 team 前缀（`ZAKAPACKETLENS.com.zaka.packetlens`），
这才是容器管理服务能解析的格式。

### ③ 启动时在主线程同步读几千个文件（会触发 watchdog 强杀）

`AppModel.init()` 原来直接 `loadAll()` 遍历并解码最多 3000 个 JSON。数据一多就是几秒起步，
超过 iOS 的启动时限，系统直接杀进程 —— 现象同样是「点开闪退」，且崩溃日志里看不出业务错误。
现在首帧数据、定时刷新、存储统计全部挪到后台队列，主线程只负责赋值。

---

## 零、3.0.0 重写了什么

### 头号原因：一张证书就能把整个代理卡死

`CertificateFactory.identity(for:)` 持锁之后会调用同样加锁的 `ensureRootCA()`，
而当时用的锁是不可重入的 `NSLock` —— 同一线程二次加锁直接死锁。

它发生的位置极其致命：**第一次给域名签证书**。于是 `MITMPlainSession` 的串行队列在
第一个 HTTPS 连接上就永久阻塞：`200 Connection Established` 回不去、连接不断开、
后面所有域名全部排队。对外表现就是「一开抓包，所有 App 都连不上网，一条记录都没有」。

现在改成 `NSRecursiveLock`。这一条单独就能造成全部症状，优先看它。

### 其余六条

上一版（2.x）的转发层是「整条响应收完再回写」，由此产生了一批「装了但用不了」的问题。
3.0.0 把转发层按流式重做，逐条对应：

| 编号 | 问题 | 现在的做法 | 代码位置 |
|---|---|---|---|
| ① | chunked 响应解码后仍带 `Transfer-Encoding: chunked`，客户端解析必失败 | 原始 chunk 字节原样转发，客户端分帧与上游一致 | `HTTPSession.consumeResponse` |
| ② | 无 `Content-Length` / `Transfer-Encoding` 的响应永远不结束，白屏等到超时 | 转发到上游 EOF 后主动给客户端送 EOF | `HTTPSession.handleUpstreamEOF` |
| ③ | 明文请求行 `GET http://host/path` 原样发给源站，被当非法请求断开 | 改写为 origin-form `GET /path` | `HTTPParser.originForm` / `HTTPMessageWriter.requestHead` |
| ④ | 跨进程目录不互通，抓到了但列表一直是空 | 多候选目录探测 + 写入扇出 + 读取取并集，另有会话拉取后路 | `FlowStore` / `TunnelController.pullFlows` |
| ⑤ | 每域名一张 RSA 2048 + 每域名一个监听器，几十个域名就顶爆扩展内存 | 叶子证书改 ECDSA P-256，监听器上限 48 个按 LRU 淘汰 | `CertificateFactory.generateECKey` / `TLSFrontendManager` |
| ⑥ | 只宣告 http/1.1，强制 h2 的 App 握手失败且无补救 | 失败即判定、自动转直通；命中多个域名时全局降级并提示 | `TLSFrontendManager.recordFailure` |
| ⑦ | 隧道下发公共 DNS 却不转发查询，所有域名解析超时 | 不再下发 DNS，DNS 交回物理网卡 | `PacketTunnelProvider.applySettings` |

顺带加的两件保命机制：

- 同一域名连续失败 2 次 → 该域名直通；10 秒内 5 个以上域名同时失败 → 判定根证书未信任，全局直通
- 复用的上游连接被对端关掉时自动重连重发一次，不再把一条请求判死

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
└── FlowStore.swift           跨进程存储（多候选目录、写入扇出、读取取并集）

PacketLens/                   主 App
├── PacketLensApp.swift
├── TunnelController.swift    NETunnelProviderManager 管理
├── AppModel.swift            列表状态与过滤
├── Views/                    SwiftUI 界面
└── Assets.xcassets

PacketTunnel/                 网络扩展
├── PacketTunnelProvider.swift  隧道入口，下发代理设置
├── MITMProxy.swift             CONNECT 分流 + TLS 前端端口管理
├── HTTPSession.swift           解密后的**流式**转发（分帧对齐、keep-alive、101 隧道）
└── HTTPParser.swift            HTTP/1.1 解析、分帧判定、chunked 增量扫描、gzip
```

### 关键设计

**转发是流式的，不是「整条收完再发」**

早期版本把整个响应读进内存再回写，由此引出三个必炸的问题：大文件顶爆扩展内存、
SSE/长轮询永远等不到结束、以及最致命的「body 已经解码成裸数据，头部却还留着
`Transfer-Encoding: chunked`」。最后那条会让客户端按 chunked 去解析普通字节，
直接解析失败 —— 现象就是「一开抓包，所有网页和应用都加载不出来」。

现在的做法是边收边发，并且**客户端看到的分帧和上游完全一致**：

| 上游分帧 | 我们的处理 |
|---|---|
| `Transfer-Encoding: chunked` | 原始 chunk 字节原样转发，同时增量扫描到结束位置 |
| `Content-Length: n` | 按 `n` 计数转发，多出来的字节留给下一条响应 |
| 没有长度标识 | 一直转发到上游 EOF，然后主动给客户端送 EOF，不让它干等 |
| `101 Switching Protocols` | 转成原始双向转发（WebSocket），不再解析内容 |

抓包展示用的 body 单独留一份（上限 1MB），展示前先解块再解压，不影响线上字节。

**请求行必须改写成 origin-form**

代理收到的是 `GET http://host/path HTTP/1.1`（absolute-form），上游只接受
`GET /path HTTP/1.1`。原样转发会被一部分源站当成非法请求直接断开 —— 这条只影响明文
HTTP（HTTPS 隧道里本来就是相对路径），但一样会让「有些站打不开」。

**隧道不收任何 IP 流量**

隧道只承载一件事：把系统代理指向扩展内部的 MITM 端口。

- 路由全部排除（`includedRoutes = []` + 默认排除），所有 IP 包走物理网卡
- **不下发 DNS**。隧道既然不承载流量，指定给它的 DNS 服务器就收不到查询；
  早期版本下发了一组公共 DNS，结果所有域名解析超时，跟断网没有区别
- 隧道若真的收到 IP 包，自检里会报出来（说明路由排除没生效）

**每个域名一个 TLS 端口，但要做得便宜**

TLS 握手要当场出示该域名的证书，而 Network.framework 的身份是监听器启动时定死的，
没法按 SNI 动态换证书。所以仍然是「每域名一个本地端口」，但把成本压下去了：

- 叶子证书改成 **ECDSA P-256**：RSA 2048 每个域名要生成一次密钥，几十个域名就是
  几十次大数运算，扩展很容易被系统按内存上限掐掉
- 监听器总数硬上限 48 个，按最近使用淘汰（原来 200 个不设限）
- 证书和 identity 全内存缓存，同一域名只签一次

**失败就降级，绝不把人家 App 掐死**

- 同一域名连续 2 次握手/解析失败 → 该域名改走直通（只转发不解密）
- 10 秒内 5 个以上不同域名同时失败 → 基本可以断定根证书没被信任，**全局**转直通，
  自检里会写明。装好证书后点设置页「重新尝试解密」即可恢复
- 客户端硬发 HTTP/2 前言、或者证书固定（pinning）的目标，都走这条降级路径

**跨进程存储不赌单一目录**

TrollStore 假签名下 App Group 容器经常拿不到，而扩展和主 App 的沙箱是两个不同的
Application 容器 —— 退回到自己的 tmp 就等于写进一个谁也看不见的洞，
这正是「抓到了但列表空的」根因。

现在：启动时把所有候选目录逐个探一遍（写一个探针文件再读回来），能写的全部记为写目标；
写的时候扇出到每一个能写的位置；读的时候取所有可读位置的并集。
另外还有一条后路：设置页「从扩展同步记录」会通过隧道会话把记录直接拉过来。

## 六、开了抓包没网 / 抓不到包，怎么查

「设置」页有个**运行自检**，一次能看出断在哪一环：

```
扩展：已运行，端口 8888
扩展存储：/var/mobile/Library/PacketLens
存储落点：写 2 处（PacketLens、PacketLens）｜读 2 处
扩展已记录：128 条，App 可见：128 条
HTTP 链路：正常 / 不通
HTTPS 解密：正常 / 证书未信任(-1202)
```

对着结果看：

| 现象 | 原因 | 怎么办 |
|---|---|---|
| 扩展：没有响应 | 隧道没起来，扩展崩了 | 关掉开关重开；还不行看 Xcode 设备日志里的 `com.zaka.packetlens` |
| HTTP 链路：不通 | 系统代理没把请求送进来 | 关掉再开一次抓包；确认没和别的代理类 App 同时开 |
| HTTPS 解密：证书未信任 | 根证书没装或没信任 | 证书页四步重走一遍，第 4 步的信任开关最容易漏 |
| 扩展已记录 N 条，App 可见 0 条 | 跨进程目录不互通 | 点「从扩展同步记录」；这一步能拿到数据就说明只是目录问题 |
| 根证书可能未被信任，已全局直通 | 多个域名同时解密失败 | 证书页四步重走一遍，然后点「重新尝试解密」 |
| 隧道收到 N 个 IP 包 | 路由排除没生效 | 关掉抓包重开一次；还不行看设备日志 |
| 某个 App 一开抓包就断网 | 它做了证书固定（pinning），不吃我们的证书 | 连续失败 2 次会自动转直通；也可以手动打开「只转发不解密」 |

**「只转发不解密」是救急开关**：打开后所有 HTTPS 原样转发，网络立刻恢复正常，
代价是看不到 HTTPS 的请求内容（HTTP 明文还照抓）。排查期间先开着，定位完再关。

---

## 七、已知限制

- 单条记录最多留 1MB 供展示（线上的转发不受影响，大文件照常正常下载）
- WebSocket 记录握手，之后转成原始双向转发，不抓帧内容
- 不做请求重放 / 断点改包（后续可以加）
- 走 TLS 但非 HTTP 的流量（例如原生 gRPC、QUIC/UDP）不进系统代理，抓不到
- 客户端强制 HTTP/2 且拒绝降级的 App，会走直通（能看到连接，看不到内容）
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
