import Foundation

// MARK: - 头部

public struct HeaderPair: Codable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.id = UUID()
        self.name = name
        self.value = value
    }

    public init(id: UUID, name: String, value: String) {
        self.id = id
        self.name = name
        self.value = value
    }
}

// MARK: - 状态

public enum FlowStatus: String, Codable {
    case pending
    case completed
    case failed
}

// MARK: - 解密去向

/// 这条流量最后被怎么处理了。
///
/// 为什么要显式记下来：直通和失败在界面上长得很像（都没有 statusCode），
/// 用户看到一条没有内容的记录会以为抓包坏了。标清楚「这条没解密、为什么没解密」，
/// 比让用户猜「是不是我证书没装对」有用得多。
public enum FlowTransport: String, Codable {
    /// 走完了 TLS 解密 + HTTP 解析
    case decrypted
    /// 没解密，原始字节直通（证书固定 / 强制 h2 / 用户手动加入直通名单）
    case passthrough
    /// 建立隧道后是原始双向字节流（WebSocket / 101）
    case tunnel
    /// 连解密都没走到，直接失败
    case failed

    public var label: String {
        switch self {
        case .decrypted: return "解密"
        case .passthrough: return "直通"
        case .tunnel: return "隧道"
        case .failed: return "失败"
        }
    }
}

/// 没解开的原因分类。界面按这个显示短标签，不再只给一句含糊的 note。
public enum BypassReason: String, Codable {
    case userBypassAll      // 用户开了「只转发不解密」
    case userHostList       // 用户手动把域名加进直通
    case certificatePinning // 连续握手失败，基本可判定证书固定
    case tlsHandshakeFailed // 客户端拒绝了我们签的证书（未信任 / 固定，二者分不出来）
    case forcedHTTP2        // 客户端硬发 h2 前言
    case caNotTrusted       // 签名身份造不出来 / 根证书疑似没被信任
    case frontendExhausted  // TLS 前端创建失败
    case oversized          // 请求体超限
    case protocolError      // 解析不了
    case upstream           // 上游断开等网络原因
    case unknown

    public var label: String {
        switch self {
        case .userBypassAll: return "已关闭解密"
        case .userHostList: return "手动直通"
        case .certificatePinning: return "证书固定"
        case .tlsHandshakeFailed: return "客户端拒绝证书"
        case .forcedHTTP2: return "强制 h2"
        case .caNotTrusted: return "证书未受信任"
        case .frontendExhausted: return "TLS 前端创建失败"
        case .oversized: return "内容超限"
        case .protocolError: return "协议无法解析"
        case .upstream: return "上游连接中断"
        case .unknown: return "未知原因"
        }
    }
}

// MARK: - 敏感头遮盖

/// 认证 / 会话类头默认遮盖。
/// 抓包数据是明文落盘的，屏幕上随便一扫就能看到别人的 token 和 cookie ——
/// 这个默认值不能是「全部显示」。
public enum HeaderRedactor {

    /// 值整段遮盖
    public static let fullyMasked: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie",
        "x-api-key", "x-auth-token", "x-csrf-token", "x-xsrf-token",
        "www-authenticate", "proxy-authenticate", "x-session-id"
    ]

    public static func isSensitive(_ name: String) -> Bool {
        let n = name.lowercased()
        if fullyMasked.contains(n) { return true }
        // token / secret / password / key 这类一律算
        return n.contains("token") || n.contains("secret") || n.contains("password")
            || n.contains("api-key") || n.contains("apikey")
    }

    /// 遮盖后保留一点点特征，方便用户确认「是哪个头」而不是连名字都看不见
    public static func mask(_ value: String) -> String {
        if value.isEmpty { return "" }
        if value.count <= 8 { return "••••" }
        return "••••••（\(value.count) 字符，已遮盖）"
    }

    public static func masked(_ headers: [HeaderPair]) -> [HeaderPair] {
        headers.map { h in
            isSensitive(h.name) ? HeaderPair(id: h.id, name: h.name, value: mask(h.value)) : h
        }
    }
}

// MARK: - 抓包记录

public struct CapturedFlow: Codable, Identifiable, Hashable {

    public var id: UUID
    public var startedAt: Date
    public var finishedAt: Date?

    public var scheme: String          // http / https / wss
    public var host: String
    public var port: Int
    public var path: String            // 含 query

    public var method: String
    public var requestHeaders: [HeaderPair]
    public var requestBody: Data?

    public var statusCode: Int?
    public var responseHeaders: [HeaderPair]
    public var responseBody: Data?

    public var status: FlowStatus
    public var errorMessage: String?
    public var note: String?

    // MARK: 去向与完整性标记
    //
    // 这三个字段解决的是「界面看不出这条到底解没解开、内容是不是完整的」：
    // transport     解密的 / 直通的 / 隧道 / 失败
    // bypassReason  没解开的具体原因（不是一句含糊的话）
    // truncated     内容被截断，以及原始有多长
    public var transport: FlowTransport?
    public var bypassReason: BypassReason?
    public var responseTruncated: Bool?
    public var responseFullSize: Int?

    // MARK: 摘要标记
    //
    // 扩展 → 主 App 的记录以前是整条传（带 body，单条上限 1 MB），几百条就是几十 MB，
    // 跨进程消息必然超限失败，界面就永远 0 条。现在改成两级：
    //   列表页拉的是摘要（body 置空，只带大小和一小段文本预览），
    //   点开详情时才按 id 向扩展取完整那一条。
    public var isSummary: Bool?
    public var requestBodySize: Int?
    public var responseBodySize: Int?
    public var bodyPreview: String?

    public init(scheme: String, host: String, port: Int, path: String, method: String) {
        self.id = UUID()
        self.startedAt = Date()
        self.finishedAt = nil
        self.scheme = scheme
        self.host = host
        self.port = port
        self.path = path
        self.method = method
        self.requestHeaders = []
        self.requestBody = nil
        self.statusCode = nil
        self.responseHeaders = []
        self.responseBody = nil
        self.status = .pending
        self.errorMessage = nil
        self.note = nil
    }

    // MARK: 派生属性

    /// 列表上那个小标签：解密 / 直通 / 隧道 / 失败
    public var transportLabel: String {
        if let t = transport { return t.label }
        // 老记录没这个字段：有响应码就当解密了
        if statusCode != nil { return FlowTransport.decrypted.label }
        return status == .failed ? FlowTransport.failed.label : ""
    }

    /// 没解密时列表上显示的短原因
    public var bypassLabel: String? {
        guard transport == .passthrough || transport == .failed else { return nil }
        if let r = bypassReason { return r.label }
        return nil
    }

    /// 内容是否不完整（截断 / 只保留前 N 字节）
    public var isTruncated: Bool { responseTruncated == true }

    public var url: String {
        let defaultPort = (scheme == "https" || scheme == "wss") ? 443 : 80
        if port == defaultPort { return "\(scheme)://\(host)\(path)" }
        return "\(scheme)://\(host):\(port)\(path)"
    }

    public var durationMs: Int? {
        guard let end = finishedAt else { return nil }
        return Int(end.timeIntervalSince(startedAt) * 1000)
    }

    public var requestSize: Int {
        requestHeaders.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }
            + (requestBody?.count ?? requestBodySize ?? 0)
    }

    public var responseSize: Int {
        responseHeaders.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }
            + (responseBody?.count ?? responseBodySize ?? 0)
    }

    /// 转成摘要：去掉 body，只留大小和一段文本预览
    public func summarized() -> CapturedFlow {
        var s = self
        s.requestBodySize = requestBody?.count ?? requestBodySize
        s.responseBodySize = responseBody?.count ?? responseBodySize
        s.bodyPreview = Self.preview(responseBody)
        s.requestBody = nil
        s.responseBody = nil
        s.isSummary = true
        return s
    }

    /// 预览只收文本，且限长——它是给列表搜索用的，不是给详情页用的
    static func preview(_ data: Data?, limit: Int = 1200) -> String? {
        guard let data = data, !data.isEmpty, data.count <= 4 * 1024 * 1024 else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return String(text.prefix(limit))
    }

    public var contentType: String? {
        headerValue(in: responseHeaders, name: "content-type")
    }

    public var requestContentType: String? {
        headerValue(in: requestHeaders, name: "content-type")
    }

    public var isJSON: Bool {
        guard let ct = contentType?.lowercased() else { return false }
        return ct.contains("json") || ct.contains("javascript") || ct.contains("text/plain")
    }

    public var isImage: Bool {
        guard let ct = contentType?.lowercased() else { return false }
        return ct.hasPrefix("image/")
    }

    public var hostPath: String { host + path }

    public var statusEmoji: String {
        guard let code = statusCode else { return "⏳" }
        switch code {
        case 200..<300: return "✅"
        case 300..<400: return "↪️"
        case 400..<500: return "⚠️"
        default: return "❌"
        }
    }

    public func headerValue(in headers: [HeaderPair], name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }

    /// 美化后的请求/响应体文本
    public func prettyBody(_ data: Data?) -> String {
        guard let data = data, !data.isEmpty else { return "" }
        if let obj = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let s = String(data: pretty, encoding: .utf8) {
            return s
        }
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "<二进制 \(data.count) 字节>"
    }
}

// MARK: - 过滤

public enum FlowFilter: String, CaseIterable, Codable {
    case all = "全部"
    case success = "2xx"
    case redirect = "3xx"
    case clientError = "4xx"
    case serverError = "5xx"
    case failed = "失败"
    case bypassed = "直通"

    public func matches(_ flow: CapturedFlow) -> Bool {
        switch self {
        case .all: return true
        case .success: return (flow.statusCode ?? 0) / 100 == 2
        case .redirect: return (flow.statusCode ?? 0) / 100 == 3
        case .clientError: return (flow.statusCode ?? 0) / 100 == 4
        case .serverError: return (flow.statusCode ?? 0) / 100 == 5
        case .failed: return flow.status == .failed
        case .bypassed:
            // 没解密的流量单独可筛：用户想知道「哪些站没抓到内容」时不用一条条翻
            return flow.transport == .passthrough || flow.transport == .tunnel
        }
    }
}

// MARK: - HAR 导出

public enum HARExporter {

    /// redactSensitive = true 时认证/会话类头的值会被遮盖。
    /// 导出的是明文文件，默认遮盖是应该的；用户明确要原始值可以关掉。
    public static func export(flows: [CapturedFlow], redactSensitive: Bool = true) -> Data {
        let entries: [[String: Any]] = flows.map { flow in
            let reqHeaders = redactSensitive ? HeaderRedactor.masked(flow.requestHeaders) : flow.requestHeaders
            let respHeaders = redactSensitive ? HeaderRedactor.masked(flow.responseHeaders) : flow.responseHeaders

            var request: [String: Any] = [
                "method": flow.method,
                "url": flow.url,
                "httpVersion": "HTTP/1.1",
                "headers": reqHeaders.map { ["name": $0.name, "value": $0.value] },
                "queryString": queryItems(flow.path),
                "cookies": [],
                "headersSize": -1,
                "bodySize": flow.requestBody?.count ?? 0
            ]
            if let body = flow.requestBody, !body.isEmpty {
                request["postData"] = [
                    "mimeType": flow.requestContentType ?? "application/octet-stream",
                    "text": String(data: body, encoding: .utf8) ?? body.base64EncodedString()
                ]
            }

            // 截断过的内容不能装作是完整响应：size 报原始大小，text 只放抓到的这一段，
            // 再用 comment 写清楚。否则拿 HAR 去对数据的人会被坑。
            let capturedSize = flow.responseBody?.count ?? 0
            let declaredSize = flow.responseFullSize ?? flow.responseBodySize ?? capturedSize

            var content: [String: Any] = [
                "size": declaredSize,
                "mimeType": flow.contentType ?? "application/octet-stream",
                "text": flow.responseBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            ]
            if flow.isTruncated {
                content["comment"] = "内容被截断：原始 \(declaredSize) 字节，仅捕获 \(capturedSize) 字节"
            }

            var response: [String: Any] = [
                "status": flow.statusCode ?? 0,
                "statusText": HTTPStatusText.text(for: flow.statusCode),
                "httpVersion": "HTTP/1.1",
                "headers": respHeaders.map { ["name": $0.name, "value": $0.value] },
                "cookies": [],
                "content": content,
                "redirectURL": flow.headerValue(in: flow.responseHeaders, name: "location") ?? "",
                "headersSize": -1,
                "bodySize": declaredSize
            ]

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let started = iso.string(from: flow.startedAt)
            let timeMs = flow.durationMs ?? 0

            response["_startedDateTime"] = started

            var entry: [String: Any] = [
                "startedDateTime": started,
                "time": timeMs,
                "request": request,
                "response": response,
                "cache": [:],
                "timings": ["send": 0, "wait": timeMs, "receive": 0]
            ]
            var comments: [String] = []
            if let t = flow.transport, t != .decrypted { comments.append(t.label) }
            if let b = flow.bypassLabel { comments.append(b) }
            if let note = flow.note, !note.isEmpty { comments.append(note) }
            if !comments.isEmpty { entry["comment"] = comments.joined(separator: "；") }
            return entry
        }

        let har: [String: Any] = [
            "log": [
                "version": "1.2",
                "creator": ["name": "PacketLens", "version": "1.0"],
                "entries": entries
            ]
        ]

        return (try? JSONSerialization.data(withJSONObject: har, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    private static func queryItems(_ path: String) -> [[String: String]] {
        guard let qIndex = path.firstIndex(of: "?") else { return [] }
        let query = String(path[path.index(after: qIndex)...])
        return query.split(separator: "&").map { pair in
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(kv.first ?? "").removingPercentEncoding ?? String(kv.first ?? "")
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            return ["name": name, "value": value]
        }
    }
}

public enum HTTPStatusText {
    public static func text(for code: Int?) -> String {
        guard let code = code else { return "" }
        let map: [Int: String] = [
            200: "OK", 201: "Created", 202: "Accepted", 204: "No Content",
            206: "Partial Content", 301: "Moved Permanently", 302: "Found",
            304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect",
            400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
            405: "Method Not Allowed", 408: "Request Timeout", 429: "Too Many Requests",
            500: "Internal Server Error", 502: "Bad Gateway", 503: "Service Unavailable",
            504: "Gateway Timeout"
        ]
        return map[code] ?? ""
    }
}
