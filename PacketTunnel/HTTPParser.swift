import Foundation
import Compression

/// HTTP/1.1 增量解析器
enum HTTPParser {

    static let headerTerminator = Data("\r\n\r\n".utf8)

    // MARK: - Body 长度策略

    enum BodyLength {
        case none
        case fixed(Int)
        case chunked
        case untilClose
    }

    // MARK: - 解析结果

    struct Head {
        var startLine: String
        var headers: [HeaderPair]
        var headLength: Int          // 含结尾空行的字节数

        func value(_ name: String) -> String? {
            headers.first { $0.name.lowercased() == name.lowercased() }?.value
        }
    }

    // MARK: - 解析头部

    static func parseHead(from buffer: Data) -> Head? {
        guard let range = buffer.range(of: headerTerminator) else { return nil }
        let headData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard let text = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1) else {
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

    // MARK: - 判断 body 长度

    static func bodyLength(for head: Head, isResponse: Bool, requestMethod: String?) -> BodyLength {
        // 无 body 的状态码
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

        if let cl = head.value("content-length"), let n = Int(cl.trimmingCharacters(in: .whitespaces)) {
            return .fixed(max(0, n))
        }

        // 响应没有长度标识：读到连接关闭；请求没有 body
        return isResponse ? .untilClose : .none
    }

    static func statusCode(from startLine: String) -> Int? {
        let parts = startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return Int(parts[1])
    }

    // MARK: - Chunked 解码

    /// 从 buffer 中解析 chunked body。
    /// - Returns: (解出的数据, 消费的字节数)，数据不完整返回 nil
    static func parseChunked(from buffer: Data) -> (body: Data, consumed: Int)? {
        var result = Data()
        var offset = 0
        let bytes = [UInt8](buffer)

        while true {
            // 找 chunk size 行
            guard let lineEnd = findCRLF(bytes, from: offset) else { return nil }
            let sizeLineBytes = Array(bytes[offset..<lineEnd])
            guard let sizeLine = String(bytes: sizeLineBytes, encoding: .utf8) else { return nil }
            let sizeToken = sizeLine.split(separator: ";").first.map(String.init) ?? sizeLine
            guard let size = Int(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }

            let dataStart = lineEnd + 2

            if size == 0 {
                // 结尾：0\r\n 然后是 trailer，最后 \r\n
                var cursor = dataStart
                // trailer 可能有多行
                while true {
                    guard let eol = findCRLF(bytes, from: cursor) else { return nil }
                    if eol == cursor {   // 空行结束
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

    // MARK: - 重建消息

    static func serialize(head: Head, body: Data, overrideHeaders: [HeaderPair]? = nil) -> Data {
        var out = Data(head.startLine.utf8)
        out.append(Data("\r\n".utf8))
        let headers = overrideHeaders ?? head.headers
        for h in headers {
            out.append(Data("\(h.name): \(h.value)\r\n".utf8))
        }
        out.append(Data("\r\n".utf8))
        out.append(body)
        return out
    }
}

// MARK: - 内容解码

enum ContentDecoder {

    /// 根据 Content-Encoding 解压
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

        // FEXTRA
        if flags & 0x04 != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        // FNAME
        if flags & 0x08 != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT
        if flags & 0x10 != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC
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

    /// 拆分 path 与 query
    static func splitPath(_ target: String) -> (path: String, query: String?) {
        guard let idx = target.firstIndex(of: "?") else { return (target, nil) }
        return (String(target[target.startIndex..<idx]), String(target[target.index(after: idx)...]))
    }

    /// 解析 CONNECT 目标 host:port
    static func parseHostPort(_ s: String, defaultPort: Int) -> (host: String, port: Int)? {
        if s.hasPrefix("[") {
            // IPv6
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
