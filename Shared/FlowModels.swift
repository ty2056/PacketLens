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

    public func matches(_ flow: CapturedFlow) -> Bool {
        switch self {
        case .all: return true
        case .success: return (flow.statusCode ?? 0) / 100 == 2
        case .redirect: return (flow.statusCode ?? 0) / 100 == 3
        case .clientError: return (flow.statusCode ?? 0) / 100 == 4
        case .serverError: return (flow.statusCode ?? 0) / 100 == 5
        case .failed: return flow.status == .failed
        }
    }
}

// MARK: - HAR 导出

public enum HARExporter {

    public static func export(flows: [CapturedFlow]) -> Data {
        let entries: [[String: Any]] = flows.map { flow in
            var request: [String: Any] = [
                "method": flow.method,
                "url": flow.url,
                "httpVersion": "HTTP/1.1",
                "headers": flow.requestHeaders.map { ["name": $0.name, "value": $0.value] },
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

            var response: [String: Any] = [
                "status": flow.statusCode ?? 0,
                "statusText": HTTPStatusText.text(for: flow.statusCode),
                "httpVersion": "HTTP/1.1",
                "headers": flow.responseHeaders.map { ["name": $0.name, "value": $0.value] },
                "cookies": [],
                "content": [
                    "size": flow.responseBody?.count ?? 0,
                    "mimeType": flow.contentType ?? "application/octet-stream",
                    "text": flow.responseBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                ],
                "redirectURL": flow.headerValue(in: flow.responseHeaders, name: "location") ?? "",
                "headersSize": -1,
                "bodySize": flow.responseBody?.count ?? 0
            ]

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let started = iso.string(from: flow.startedAt)
            let timeMs = flow.durationMs ?? 0

            response["_startedDateTime"] = started

            return [
                "startedDateTime": started,
                "time": timeMs,
                "request": request,
                "response": response,
                "cache": [:],
                "timings": ["send": 0, "wait": timeMs, "receive": 0]
            ]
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
