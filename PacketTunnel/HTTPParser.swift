import Foundation
import Compression

/// HTTP/1.1 解析 + 分帧 + 消息重建。
///
/// 这一层的核心原则：**客户端看到的分帧必须和上游完全一致**。
/// 代理只允许改「头部里不该出网的字段」和「请求行形态」，
/// 绝不允许把 chunked 解成裸数据再配一个 chunked 头（那会让任何客户端解析失败）。
enum HTTPParser {

    static let headerTerminator = Data("\r\n\r\n".utf8)
    static let maxHeadSize = 64 * 1024

    // MARK: - 分帧

    enum BodyFraming: Equatable {
        case none
        case fixed(Int)
        case chunked
        case untilClose
    }

    // MARK: - 头部

    struct Head {
        var startLine: String
        var headers: [HeaderPair]
        var headLength: Int          // 含结尾空行的字节数

        func value(_ name: String) -> String? {
            let target = name.lowercased()
            for h in headers where h.name.lowercased() == target {
                return h.value
            }
            return nil
        }

        func has(_ name: String) -> Bool {
            value(name) != nil
        }
    }

    struct RequestLine {
        var method: String
        var target: String
    }

    // MARK: - 解析头部

    static func parseHead(from buffer: Data) -> Head? {
        // 只在头部上限范围内找结束标记：
        // 缓冲区里可能已经躺着几十 MB 的 body，全量 search 每收一段就扫一遍，退化成 O(n²)。
        let searchLength = min(buffer.count, maxHeadSize + headerTerminator.count)
        guard searchLength > 0 else { return nil }
        let searchRange = buffer.startIndex..<(buffer.startIndex + searchLength)

        guard let range = buffer.range(of: headerTerminator, options: [], in: searchRange) else { return nil }
        let headBytes = range.lowerBound - buffer.startIndex
        guard headBytes <= maxHeadSize else { return nil }

        let headData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard let text = String(data: headData, encoding: .utf8)
                ?? String(data: headData, encoding: .isoLatin1) else {
            return nil
        }

        let lines = text.components(separatedBy: "\r\n")
        guard let startLine = lines.first, !startLine.isEmpty else { return nil }

        var headers: [HeaderPair] = []
        headers.reserveCapacity(max(0, lines.count - 1))
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers.append(HeaderPair(name: name, value: value))
            }
        }

        let headLength = range.upperBound - buffer.startIndex
        return Head(startLine: startLine, headers: headers, headLength: headLength)
    }

    static func requestLine(_ head: Head) -> RequestLine? {
        let parts = head.startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return RequestLine(method: String(parts[0]).uppercased(), target: String(parts[1]))
    }

    static func statusCode(from startLine: String) -> Int? {
        let parts = startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return Int(parts[1])
    }

    static func isInformational(_ status: Int?) -> Bool {
        guard let status = status else { return false }
        return (100...199).contains(status) && status != 101
    }

    // MARK: - 判定 body 分帧

    static func framing(for head: Head, isResponse: Bool, requestMethod: String?) -> BodyFraming {
        if isResponse {
            if let code = statusCode(from: head.startLine) {
                if code == 204 || code == 304 || (100...199).contains(code) {
                    return .none
                }
            }
            if requestMethod?.uppercased() == "HEAD" {
                return .none
            }
        }

        if let te = head.value("transfer-encoding")?.lowercased(), te.contains("chunked") {
            return .chunked
        }

        if let cl = head.value("content-length"),
           let n = Int(cl.trimmingCharacters(in: .whitespaces)), n >= 0 {
            return .fixed(n)
        }

        // 响应没有任何长度标识 → 只能读到上游关闭；请求没有 → 就是没有内容
        return isResponse ? .untilClose : .none
    }

    // MARK: - 请求行形态

    /// 代理收到的是 absolute-form（`GET http://host/path HTTP/1.1`），
    /// 上游只接受 origin-form（`GET /path HTTP/1.1`）。
    /// 原样转发 absolute-form 会被一部分源站当成非法请求直接断开。
    static func originForm(_ target: String) -> String {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: target) {
                var path = url.path.isEmpty ? "/" : url.path
                if let query = url.query, !query.isEmpty {
                    path += "?" + query
                }
                return path
            }
            // URL 解析不了时手工切：scheme://authority/path?query
            guard let schemeRange = target.range(of: "://") else { return target }
            let rest = target[schemeRange.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return "/" }
            let path = String(rest[slash...])
            return path.isEmpty ? "/" : path
        }
        if target.hasPrefix("/") || target == "*" {
            return target
        }
        // authority-form（CONNECT）或异常形态，原样带过去
        return target
    }

    /// 从绝对地址里取出 host / port（明文 HTTP 转发用）
    static func absoluteTargetHostPort(_ target: String, defaultPort: Int) -> (host: String, port: Int)? {
        let lower = target.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        if let url = URL(string: target), let h = url.host {
            return (h, url.port ?? defaultPort)
        }
        guard let schemeRange = target.range(of: "://") else { return nil }
        var rest = String(target[schemeRange.upperBound...])
        if let slash = rest.firstIndex(of: "/") {
            rest = String(rest[rest.startIndex..<slash])
        }
        return URLTools.parseHostPort(rest, defaultPort: defaultPort)
    }

    // MARK: - Chunked 解码（整块解析，用于抓取展示）

    /// - Returns: (解出的数据, 消费的字节数)，数据不完整返回 nil
    static func parseChunked(from buffer: Data) -> (body: Data, consumed: Int)? {
        var result = Data()
        var offset = 0
        let bytes = [UInt8](buffer)

        while true {
            guard let lineEnd = findCRLF(bytes, from: offset) else { return nil }
            let sizeLineBytes = Array(bytes[offset..<lineEnd])
            guard let sizeLine = String(bytes: sizeLineBytes, encoding: .utf8) else { return nil }
            let sizeToken = sizeLine.split(separator: ";").first.map(String.init) ?? sizeLine
            guard let size = Int(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else {
                return nil
            }

            let dataStart = lineEnd + 2

            if size == 0 {
                var cursor = dataStart
                while true {
                    guard let eol = findCRLF(bytes, from: cursor) else { return nil }
                    if eol == cursor {
                        return (result, eol + 2)
                    }
                    cursor = eol + 2
                }
            }

            guard dataStart + size + 2 <= bytes.count else { return nil }
            result.append(contentsOf: bytes[dataStart..<(dataStart + size)])
            offset = dataStart + size + 2
        }
    }

    private static func findCRLF(_ bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        var i = start
        while i + 1 < bytes.count {
            if bytes[i] == 0x0D && bytes[i + 1] == 0x0A { return i }
            i += 1
        }
        return nil
    }

    // MARK: - 增量 chunked 扫描

    /// 流式转发时不做解码（原始 chunk 字节要原样给客户端），
    /// 只需要知道「这条消息到哪个字节结束」，剩下的字节属于下一条响应。
    final class ChunkedScanner {

        private enum State {
            case size
            case data(Int)
            case dataCRLF
            case trailer
        }

        private var state: State = .size
        private var lineBuffer: [UInt8] = []

        struct Result {
            let consumed: Int
            let finished: Bool
        }

        func feed(_ data: Data) -> Result {
            var consumed = 0

            let finished: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                guard let base = raw.baseAddress else { return false }
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                let total = raw.count
                var i = 0

                while i < total {
                    switch state {
                    case .size:
                        let b = bytes[i]
                        i += 1
                        if b == 0x0A {
                            var line = lineBuffer
                            if line.last == 0x0D { line.removeLast() }
                            lineBuffer.removeAll(keepingCapacity: true)
                            let text = String(decoding: line, as: UTF8.self)
                            let token = text.split(separator: ";").first.map(String.init) ?? text
                            let hex = token.trimmingCharacters(in: .whitespaces)
                            guard let size = Int(hex, radix: 16), size >= 0 else {
                                consumed = i
                                return true
                            }
                            state = (size == 0) ? .trailer : .data(size)
                        } else if lineBuffer.count < 64 {
                            lineBuffer.append(b)
                        } else {
                            consumed = i
                            return true
                        }

                    case .data(let remain):
                        let available = total - i
                        if available < remain {
                            state = .data(remain - available)
                            i = total
                        } else {
                            i += remain
                            state = .dataCRLF
                        }

                    case .dataCRLF:
                        let b = bytes[i]
                        i += 1
                        // 正常是 \r\n，容忍裸 \n
                        if b == 0x0A { state = .size }

                    case .trailer:
                        let b = bytes[i]
                        i += 1
                        if b == 0x0A {
                            if lineBuffer.isEmpty {
                                consumed = i
                                return true
                            }
                            lineBuffer.removeAll(keepingCapacity: true)
                        } else if b != 0x0D {
                            if lineBuffer.count < 512 { lineBuffer.append(b) }
                        }
                    }
                }

                consumed = i
                return false
            }

            return Result(consumed: consumed, finished: finished)
        }
    }
}

// MARK: - 消息重建

/// 只改必须改的地方：
/// - 请求行从 absolute-form 收成 origin-form（否则源站可能直接拒）
/// - 去掉 proxy-* / hop-by-hop 头
/// - 上游统一要 gzip（我们只解得出 gzip / deflate，br 会抓成乱码）
/// - 请求体我们已完整解码，所以用 Content-Length 重发，不再带 Transfer-Encoding
enum HTTPMessageWriter {

    private static let crlf = Data("\r\n".utf8)

    static func requestHead(_ head: HTTPParser.Head,
                            method: String,
                            path: String,
                            keepAlive: Bool,
                            bodyLength: Int,
                            hadBody: Bool,
                            wantsUpgrade: Bool) -> Data {

        var out = Data("\(method) \(path) HTTP/1.1".utf8)
        out.append(crlf)

        var wroteEncoding = false

        for h in head.headers {
            let lower = h.name.lowercased()

            switch lower {
            case "proxy-connection", "proxy-authorization", "keep-alive", "te", "trailer", "expect":
                continue

            case "connection":
                continue   // 由下面统一重写

            case "upgrade":
                if !wantsUpgrade { continue }

            case "accept-encoding":
                out.append(Data("Accept-Encoding: gzip, deflate".utf8))
                out.append(crlf)
                wroteEncoding = true
                continue

            case "transfer-encoding":
                continue   // 请求体已解成裸数据，改用 Content-Length

            case "content-length":
                continue

            default:
                break
            }

            out.append(Data("\(h.name): \(h.value)".utf8))
            out.append(crlf)
        }

        if !wroteEncoding {
            out.append(Data("Accept-Encoding: gzip, deflate".utf8))
            out.append(crlf)
        }

        if hadBody {
            out.append(Data("Content-Length: \(bodyLength)".utf8))
            out.append(crlf)
        }

        if wantsUpgrade {
            out.append(Data("Connection: Upgrade".utf8))
            out.append(crlf)
            if let upgrade = head.value("upgrade") {
                out.append(Data("Upgrade: \(upgrade)".utf8))
                out.append(crlf)
            }
        } else {
            out.append(Data((keepAlive ? "Connection: keep-alive" : "Connection: close").utf8))
            out.append(crlf)
        }

        out.append(crlf)
        return out
    }

    /// 响应头原样回写，只把 Connection 改成我们实际维持的连接语义。
    static func responseHead(_ head: HTTPParser.Head, keepAlive: Bool) -> Data {
        var out = Data(head.startLine.utf8)
        out.append(crlf)

        var wroteConnection = false

        for h in head.headers {
            let lower = h.name.lowercased()
            if lower == "connection" {
                out.append(Data("Connection: \(keepAlive ? "keep-alive" : "close")".utf8))
                out.append(crlf)
                wroteConnection = true
                continue
            }
            if lower == "keep-alive" { continue }

            out.append(Data("\(h.name): \(h.value)".utf8))
            out.append(crlf)
        }

        if !wroteConnection {
            out.append(Data("Connection: \(keepAlive ? "keep-alive" : "close")".utf8))
            out.append(crlf)
        }

        out.append(crlf)
        return out
    }

    /// 1xx 这类中间响应：原样丢给客户端，不需要任何改写
    static func rawHead(_ head: HTTPParser.Head) -> Data {
        var out = Data(head.startLine.utf8)
        out.append(crlf)
        for h in head.headers {
            out.append(Data("\(h.name): \(h.value)".utf8))
            out.append(crlf)
        }
        out.append(crlf)
        return out
    }

    /// 响应能不能继续复用连接
    static func responseKeepsAlive(_ head: HTTPParser.Head) -> Bool {
        if let connection = head.value("connection")?.lowercased() {
            if connection.contains("close") { return false }
            if connection.contains("keep-alive") { return true }
        }
        // HTTP/1.0 默认关连接
        if head.startLine.lowercased().hasPrefix("http/1.0") { return false }
        return true
    }

    static func requestKeepsAlive(_ head: HTTPParser.Head) -> Bool {
        if let connection = head.value("connection")?.lowercased() {
            if connection.contains("close") { return false }
            if connection.contains("keep-alive") { return true }
        }
        if head.startLine.lowercased().hasSuffix("http/1.0") { return false }
        return true
    }
}

// MARK: - 内容解码

enum ContentDecoder {

    /// 根据 Content-Encoding 解压（只用于抓包展示，不影响回写给客户端的字节）
    static func decode(_ data: Data, encoding: String?) -> Data {
        guard let enc = encoding?.lowercased(), !data.isEmpty else { return data }
        if enc.contains("gzip") {
            return Gzip.decompress(data) ?? data
        }
        if enc.contains("deflate") {
            return Deflate.decompress(data) ?? data
        }
        return data
    }
}

// MARK: - Gzip

enum Gzip {

    static func decompress(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B else { return nil }

        let flags = bytes[3]
        var offset = 10

        if flags & 0x04 != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if flags & 0x08 != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 {
            offset += 2
        }

        guard offset < bytes.count else { return nil }
        let raw = Data(bytes[offset...])
        return Deflate.decompress(raw)
    }
}

// MARK: - Deflate

enum Deflate {

    static func decompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }

        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
                                        dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                                        src_size: 0,
                                        state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let dstBufferSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstBufferSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        var status = COMPRESSION_STATUS_OK

        let result: Data? = data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Data? in
            guard let srcBase = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = srcBase
            stream.src_size = data.count

            repeat {
                stream.dst_ptr = dstBuffer
                stream.dst_size = dstBufferSize
                status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                switch status {
                case COMPRESSION_STATUS_OK, COMPRESSION_STATUS_END:
                    let produced = dstBufferSize - stream.dst_size
                    if produced > 0 {
                        output.append(dstBuffer, count: produced)
                    }
                default:
                    return nil
                }
            } while status == COMPRESSION_STATUS_OK

            return output
        }

        return result
    }
}

// MARK: - URL 工具

enum URLTools {

    static func splitPath(_ target: String) -> (path: String, query: String?) {
        guard let idx = target.firstIndex(of: "?") else { return (target, nil) }
        return (String(target[target.startIndex..<idx]), String(target[target.index(after: idx)...]))
    }

    static func parseHostPort(_ s: String, defaultPort: Int) -> (host: String, port: Int)? {
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()) {
                return (host, p)
            }
            return (host, defaultPort)
        }
        let parts = s.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, let p = Int(parts[1]) {
            return (String(parts[0]), p)
        }
        return (s, defaultPort)
    }
}
