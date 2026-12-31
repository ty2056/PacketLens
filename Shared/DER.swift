import Foundation

/// 极简 ASN.1 DER 编码器。
/// 只实现 X.509 证书需要的那些类型，够用且无外部依赖。
enum DER {

    // MARK: - 基础

    static func encodeLength(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    /// 通用 TLV
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var d = Data([tag])
        d.append(encodeLength(content.count))
        d.append(content)
        return d
    }

    static func concat(_ items: [Data]) -> Data {
        var d = Data()
        d.reserveCapacity(items.reduce(0) { $0 + $1.count })
        for i in items { d.append(i) }
        return d
    }

    // MARK: - 类型

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, concat(items)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, concat(items)) }
    static func octetString(_ data: Data) -> Data { tlv(0x04, data) }
    static func null() -> Data { tlv(0x05, Data()) }

    static func boolean(_ value: Bool) -> Data { tlv(0x01, Data([value ? 0xFF : 0x00])) }

    static func integer(_ bytes: Data) -> Data {
        var b = bytes
        // 去掉多余前导 0
        while b.count > 1 && b.first == 0x00 && (b[b.startIndex + 1] & 0x80) == 0 {
            b.removeFirst()
        }
        // 最高位为 1 时补 0，保证是正数
        if let f = b.first, f & 0x80 != 0 {
            b.insert(0x00, at: 0)
        }
        if b.isEmpty { b = Data([0]) }
        return tlv(0x02, b)
    }

    static func integer(_ value: Int) -> Data {
        if value == 0 { return tlv(0x02, Data([0])) }
        var bytes: [UInt8] = []
        var v = value
        while v > 0 {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        }
        return integer(Data(bytes))
    }

    static func bitString(_ data: Data, unusedBits: UInt8 = 0) -> Data {
        var content = Data([unusedBits])
        content.append(data)
        return tlv(0x03, content)
    }

    static func utf8String(_ s: String) -> Data {
        tlv(0x0C, Data(s.utf8))
    }

    static func printableString(_ s: String) -> Data {
        tlv(0x13, Data(s.utf8))
    }

    static func utcTime(_ date: Date) -> Data {
        let f = DateFormatter()
        f.dateFormat = "yyMMddHHmmss'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return tlv(0x17, Data(f.string(from: date).utf8))
    }

    static func generalizedTime(_ date: Date) -> Data {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHHmmss'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return tlv(0x18, Data(f.string(from: date).utf8))
    }

    /// [n] EXPLICIT（构造类型）
    static func explicit(_ n: UInt8, _ content: Data) -> Data {
        tlv(0xA0 | n, content)
    }

    /// [n] IMPLICIT 包装（构造类型）
    static func implicit(_ n: UInt8, _ content: Data) -> Data {
        tlv(0x80 | n, content)
    }

    // MARK: - OID

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return tlv(0x06, Data()) }
        var bytes: [UInt8] = [UInt8(parts[0] * 40 + parts[1])]
        for p in parts.dropFirst(2) {
            var v = p
            var chunk: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 {
                chunk.insert(UInt8((v & 0x7F) | 0x80), at: 0)
                v >>= 7
            }
            bytes.append(contentsOf: chunk)
        }
        return tlv(0x06, Data(bytes))
    }
}

/// 常用 OID 常量
enum OID {
    static let commonName           = "2.5.4.3"
    static let organizationName     = "2.5.4.10"
    static let organizationalUnit   = "2.5.4.11"
    static let countryName          = "2.5.4.6"

    static let rsaEncryption        = "1.2.840.113549.1.1.1"
    static let sha256WithRSA        = "1.2.840.113549.1.1.11"

    static let ecPublicKey          = "1.2.840.10045.2.1"
    static let prime256v1           = "1.2.840.10045.3.1.7"
    static let ecdsaWithSHA256      = "1.2.840.10045.4.3.2"

    static let basicConstraints     = "2.5.29.19"
    static let keyUsage             = "2.5.29.15"
    static let extendedKeyUsage     = "2.5.29.37"
    static let subjectAltName       = "2.5.29.17"
    static let subjectKeyIdentifier = "2.5.29.14"
    static let authorityKeyID       = "2.5.29.35"

    static let serverAuth           = "1.3.6.1.5.5.7.3.1"
}

/// X.509 Name（RDNSequence）
struct X509Name {
    var commonName: String
    var organization: String = "PacketLens"

    var der: Data {
        let rdns: [Data] = [
            DER.set([DER.sequence([DER.oid(OID.organizationName), DER.utf8String(organization)])]),
            DER.set([DER.sequence([DER.oid(OID.commonName), DER.utf8String(commonName)])])
        ]
        return DER.sequence(rdns)
    }
}
