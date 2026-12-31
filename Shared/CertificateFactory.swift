import Foundation
import Security
import CryptoKit

/// 证书工厂：生成根 CA、按域名动态签发叶子证书，并合成 SecIdentity 供 TLS 使用。
///
/// 说明：TrollStore 假签名环境下 keychain 往往不可用（errSecMissingEntitlement），
/// 所以这里不依赖 keychain，而是通过 Security.framework 的 SecIdentityCreate
/// （未公开但长期存在的符号）在内存里直接拼出 identity；拿不到时再退回 keychain 路径。
final class CertificateFactory {

    static let shared = CertificateFactory()

    private var caKey: SecKey?
    private var caCert: SecCertificate?
    private var caCertDER: Data?
    // 必须是可重入锁：identity(for:) 持锁后会调用同样加锁的 ensureRootCA()。
    // 早先这里是 NSLock —— 同一线程二次加锁直接死锁，而且发生位置是「第一次给域名签证书」，
    // 于是整个代理队列在第一个 HTTPS 连接上就卡死：回不了 200、连接不断开、一个包都抓不到。
    private let lock = NSRecursiveLock()

    // 叶子证书缓存：host -> (cert, key, identity, expire)
    private var leafCache: [String: LeafEntry] = [:]
    private var caIdentity: SecIdentity?

    struct LeafEntry {
        let identity: SecIdentity
        let cert: SecCertificate
        let key: SecKey
        let expires: Date
    }

    private init() {}

    // MARK: - 根 CA

    struct CAInfo {
        let certificate: SecCertificate
        let der: Data
    }

    /// 确保根 CA 存在（首次调用会生成 RSA 2048 密钥并自签）
    @discardableResult
    func ensureRootCA() throws -> CAInfo {
        lock.lock()
        defer { lock.unlock() }

        if let cert = caCert, let der = caCertDER {
            return CAInfo(certificate: cert, der: der)
        }

        // 尝试从磁盘恢复，避免每次重启换 CA（换 CA 用户就得重装证书）
        if let restored = try? loadRootCAFromDisk() {
            caKey = restored.key
            caCert = restored.cert
            caCertDER = restored.der
            return CAInfo(certificate: restored.cert, der: restored.der)
        }

        let key = try Self.generateRSAKey()
        let now = Date()
        let notBefore = now.addingTimeInterval(-86400)
        let notAfter = now.addingTimeInterval(60 * 60 * 24 * 365 * 10)

        let der = try Self.buildCertificate(
            subject: X509Name(commonName: "PacketLens Root CA", organization: "PacketLens"),
            issuer: X509Name(commonName: "PacketLens Root CA", organization: "PacketLens"),
            publicKey: key,
            signingKey: key,
            serial: Self.randomSerial(),
            notBefore: notBefore,
            notAfter: notAfter,
            isCA: true,
            hosts: nil,
            subjectKeyID: nil
        )

        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
            throw CertError.certificateParseFailed
        }

        caKey = key
        caCert = cert
        caCertDER = der
        caIdentity = makeIdentity(cert: cert, key: key)

        saveRootCAToDisk(cert: cert, key: key)
        return CAInfo(certificate: cert, der: der)
    }

    /// 根 CA 的 SecIdentity（用于给客户端出示 CA 本身时可能用到）
    func rootIdentity() -> SecIdentity? {
        _ = try? ensureRootCA()
        return caIdentity
    }

    /// 根证书 PEM
    func rootCAPEM() throws -> String {
        let info = try ensureRootCA()
        return Self.pemEncode(der: info.der, label: "CERTIFICATE")
    }

    // MARK: - 对外状态（主 App 通过隧道会话读取，保证和扩展签发的是同一张）

    struct CAState {
        let der: Data
        let sha256: String
        let createdAt: Date?
    }

    /// 当前根证书的完整状态。**主 App 不会自己调用它来生成证书**，
    /// 而是向扩展要——只有扩展这一份 CA 才和被解密的流量对得上。
    func caState() throws -> CAState {
        let info = try ensureRootCA()
        return CAState(der: info.der,
                       sha256: Self.sha256Hex(info.der),
                       createdAt: caCreationDate())
    }

    /// 作废旧 CA 并重新生成（用户主动点「重新生成」时才走这里）。
    /// 代价是系统里已安装的旧证书全部失效，必须重新安装描述文件。
    func resetRootCA() throws -> CAState {
        lock.lock()
        defer { lock.unlock() }

        if let paths = caPaths() {
            try? FileManager.default.removeItem(at: paths.cert)
            try? FileManager.default.removeItem(at: paths.key)
        }
        caKey = nil
        caCert = nil
        caCertDER = nil
        caIdentity = nil
        leafCache.removeAll()

        let info = try ensureRootCA()
        return CAState(der: info.der,
                       sha256: Self.sha256Hex(info.der),
                       createdAt: caCreationDate())
    }

    func caCreationDate() -> Date? {
        guard let paths = caPaths() else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: paths.cert.path) else { return nil }
        return (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date)
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    // MARK: - 叶子证书

    /// 为指定 host 取得可用于 TLS 的 identity，自动签发并缓存
    func identity(for host: String) throws -> SecIdentity {
        lock.lock()
        defer { lock.unlock() }

        let key = host.lowercased()
        if let entry = leafCache[key], entry.expires > Date() {
            return entry.identity
        }

        let ca = try ensureRootCA()
        guard let signingKey = caKey else { throw CertError.caNotReady }

        // 叶子证书用 ECDSA P-256：RSA 2048 每个域名都要生成一次密钥，
        // 几十个域名就是几十次大数运算，扩展进程很容易被系统按内存上限掐掉。
        // EC 的密钥生成是微秒级，签出来的证书体积也小一半。
        let leafKey = try Self.generateECKey()
        let now = Date()
        let notAfter = now.addingTimeInterval(60 * 60 * 24 * 397) // Apple 上限 398 天

        let caName = X509Name(commonName: "PacketLens Root CA", organization: "PacketLens")

        let der = try Self.buildCertificate(
            subject: X509Name(commonName: host, organization: "PacketLens"),
            issuer: caName,
            publicKey: leafKey,
            signingKey: signingKey,
            serial: Self.randomSerial(),
            notBefore: now.addingTimeInterval(-86400),
            notAfter: notAfter,
            isCA: false,
            hosts: [host],
            subjectKeyID: try Self.subjectKeyIdentifier(of: ca.certificate)
        )

        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
            throw CertError.certificateParseFailed
        }
        guard let identity = makeIdentity(cert: cert, key: leafKey) else {
            throw CertError.identityCreateFailed
        }

        leafCache[key] = LeafEntry(identity: identity, cert: cert, key: leafKey, expires: notAfter.addingTimeInterval(-3600))
        return identity
    }

    /// 清空叶子缓存（用于「重新生成证书」）
    func resetLeafCache() {
        lock.lock()
        defer { lock.unlock() }
        leafCache.removeAll()
    }

    // MARK: - Identity 构造

    private typealias SecIdentityCreateFn = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?

    private static let identityCreateFn: SecIdentityCreateFn? = {
        // 在 Security.framework 里查找私有符号
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else {
            return nil
        }
        guard let sym = dlsym(handle, "SecIdentityCreate") else { return nil }
        return unsafeBitCast(sym, to: SecIdentityCreateFn.self)
    }()

    /// 优先内存构造，失败退回 keychain
    func makeIdentity(cert: SecCertificate, key: SecKey) -> SecIdentity? {
        if let fn = Self.identityCreateFn {
            if let identity = fn(nil, cert, key)?.takeRetainedValue() {
                return identity
            }
        }
        return keychainIdentity(cert: cert, key: key)
    }

    /// 退回方案：临时写进 keychain 再读回 identity
    private func keychainIdentity(cert: SecCertificate, key: SecKey) -> SecIdentity? {
        let tag = "packetlens.\(UUID().uuidString)"

        guard let keyData = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }

        let keyAttrs: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyType as String: (Self.keyKind(of: key) == .ec
                ? (kSecAttrKeyTypeECSECPrimeRandom as String)
                : (kSecAttrKeyTypeRSA as String)),
            kSecValueData as String: keyData,
            kSecReturnRef as String: true
        ]
        var keyRef: CFTypeRef?
        var status = SecItemAdd(keyAttrs as CFDictionary, &keyRef)

        if status != errSecSuccess {
            // 已有同 tag，查出来
            let query: [String: Any] = [
                kSecClass as String: kSecClassKey,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecReturnRef as String: true
            ]
            status = SecItemCopyMatching(query as CFDictionary, &keyRef)
            guard status == errSecSuccess, let k = keyRef else { return nil }
            _ = k
        }

        let certAttrs: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrLabel as String: tag
        ]
        SecItemAdd(certAttrs as CFDictionary, nil)

        let idQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: tag,
            kSecReturnRef as String: true
        ]
        var idRef: CFTypeRef?
        guard SecItemCopyMatching(idQuery as CFDictionary, &idRef) == errSecSuccess,
              let identity = idRef,
              CFGetTypeID(identity) == SecIdentityGetTypeID() else { return nil }

        return (identity as! SecIdentity)
    }

    // MARK: - 密钥

    enum KeyKind {
        case rsa
        case ec
    }

    static func keyKind(of key: SecKey) -> KeyKind {
        guard let attrs = SecKeyCopyAttributes(key) as? [String: Any],
              let type = attrs[kSecAttrKeyType as String] as? String else {
            return .rsa
        }
        return type == (kSecAttrKeyTypeECSECPrimeRandom as String) ? .ec : .rsa
    }

    static func generateECKey() throws -> SecKey {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            throw CertError.keyGenerationFailed(error?.takeRetainedValue())
        }
        return key
    }

    static func generateRSAKey(bits: Int = 2048) throws -> SecKey {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: bits
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            throw CertError.keyGenerationFailed(error?.takeRetainedValue())
        }
        return key
    }

    // MARK: - 证书组装

    static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F          // 保证正数
        if bytes[0] == 0 { bytes[0] = 1 }
        return Data(bytes)
    }

    static func buildCertificate(subject: X509Name,
                                 issuer: X509Name,
                                 publicKey: SecKey,
                                 signingKey: SecKey,
                                 serial: Data,
                                 notBefore: Date,
                                 notAfter: Date,
                                 isCA: Bool,
                                 hosts: [String]?,
                                 subjectKeyID: Data?) throws -> Data {

        let subjectKind = Self.keyKind(of: publicKey)
        guard let spki = subjectPublicKeyInfo(for: publicKey, kind: subjectKind) else {
            throw CertError.publicKeyExportFailed
        }

        // 签名算法看的是**签名者**（CA）的密钥类型，跟主体公钥类型无关
        let issuerKind = Self.keyKind(of: signingKey)
        let sigAlg: Data = (issuerKind == .rsa)
            ? DER.sequence([DER.oid(OID.sha256WithRSA), DER.null()])
            : DER.sequence([DER.oid(OID.ecdsaWithSHA256)])

        // 有效期
        let validity = DER.sequence([
            DER.utcTime(notBefore),
            DER.utcTime(notAfter)
        ])

        // 扩展
        var extensions: [Data] = []

        if isCA {
            // basicConstraints: critical, CA:TRUE
            extensions.append(DER.sequence([
                DER.oid(OID.basicConstraints),
                DER.boolean(true),
                DER.octetString(DER.sequence([DER.boolean(true)]))
            ]))
            // keyUsage: critical, keyCertSign | cRLSign  -> bit 5,6
            // 位串：bit0=digitalSignature ... bit5=keyCertSign, bit6=cRLSign
            // 0b00000110 = 0x06，unusedBits = 1
            extensions.append(DER.sequence([
                DER.oid(OID.keyUsage),
                DER.boolean(true),
                DER.octetString(DER.bitString(Data([0x06]), unusedBits: 1))
            ]))
        } else {
            // basicConstraints: critical, CA:FALSE
            extensions.append(DER.sequence([
                DER.oid(OID.basicConstraints),
                DER.boolean(true),
                DER.octetString(DER.sequence([]))
            ]))
            // keyUsage: critical
            // EC 只能做签名（0x80 / unusedBits 7）；RSA 还要 keyEncipherment（0xA0 / unusedBits 5）
            let keyUsageBits: (Data, UInt8) = (subjectKind == .ec)
                ? (Data([0x80]), 7)
                : (Data([0xA0]), 5)
            extensions.append(DER.sequence([
                DER.oid(OID.keyUsage),
                DER.boolean(true),
                DER.octetString(DER.bitString(keyUsageBits.0, unusedBits: keyUsageBits.1))
            ]))
            // extKeyUsage: serverAuth
            extensions.append(DER.sequence([
                DER.oid(OID.extendedKeyUsage),
                DER.octetString(DER.sequence([DER.oid(OID.serverAuth)]))
            ]))
            // subjectAltName
            if let hosts = hosts, !hosts.isEmpty {
                let names: [Data] = hosts.map { h in
                    if isIPAddress(h) {
                        return DER.tlv(0x87, ipBytes(h))   // iPAddress [7]
                    } else {
                        return DER.tlv(0x82, Data(h.utf8)) // dNSName [2]
                    }
                }
                extensions.append(DER.sequence([
                    DER.oid(OID.subjectAltName),
                    DER.octetString(DER.sequence(names))
                ]))
            }
        }

        // subjectKeyIdentifier
        if let ski = subjectKeyID {
            extensions.append(DER.sequence([
                DER.oid(OID.authorityKeyID),
                DER.octetString(DER.sequence([DER.tlv(0x80, ski)]))
            ]))
        }

        let extensionsBlock = extensions.isEmpty ? Data() : DER.explicit(3, DER.sequence(extensions))

        // TBSCertificate
        var tbsItems: [Data] = [
            DER.explicit(0, DER.integer(2)),       // version v3
            DER.integer(serial),
            sigAlg,
            issuer.der,
            validity,
            subject.der,
            spki
        ]
        if !extensionsBlock.isEmpty {
            tbsItems.append(extensionsBlock)
        }
        let tbs = DER.sequence(tbsItems)

        // 签名
        let signatureAlgorithm: SecKeyAlgorithm = (issuerKind == .rsa)
            ? .rsaSignatureMessagePKCS1v15SHA256
            : .ecdsaSignatureMessageX962SHA256

        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(signingKey,
                                                    signatureAlgorithm,
                                                    tbs as CFData,
                                                    &error) as Data? else {
            throw CertError.signingFailed(error?.takeRetainedValue())
        }

        return DER.sequence([
            tbs,
            sigAlg,
            DER.bitString(signature)
        ])
    }

    /// SecKey -> SubjectPublicKeyInfo DER
    static func subjectPublicKeyInfo(for key: SecKey, kind: KeyKind) -> Data? {
        guard let pub = SecKeyCopyPublicKey(key),
              let raw = SecKeyCopyExternalRepresentation(pub, nil) as Data? else { return nil }

        switch kind {
        case .rsa:
            return DER.sequence([
                DER.sequence([DER.oid(OID.rsaEncryption), DER.null()]),
                DER.bitString(raw)
            ])
        case .ec:
            return DER.sequence([
                DER.sequence([DER.oid(OID.ecPublicKey), DER.oid(OID.prime256v1)]),
                // EC 的公钥外部表示就是 X9.62 未压缩点（04 || X || Y），正是 SPKI 需要的位串
                DER.bitString(raw)
            ])
        }
    }

    /// 从证书里取 subjectKeyIdentifier（简化：取 SHA1(SPKI) 前 20 字节）
    static func subjectKeyIdentifier(of cert: SecCertificate) throws -> Data {
        guard let data = SecCertificateCopyData(cert) as Data? else {
            throw CertError.certificateParseFailed
        }
        return Data(SHA1.hash(data).prefix(20))
    }

    // MARK: - 磁盘持久化

    private struct StoredCA {
        let cert: SecCertificate
        let key: SecKey
        let der: Data
    }

    private func caPaths() -> (cert: URL, key: URL)? {
        guard let dir = FlowStore.shared.containerDirectory else { return nil }
        let base = dir.appendingPathComponent("CA", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return (base.appendingPathComponent("ca.der"), base.appendingPathComponent("ca.key"))
    }

    private func saveRootCAToDisk(cert: SecCertificate, key: SecKey) {
        guard let paths = caPaths() else { return }
        if let der = SecCertificateCopyData(cert) as Data? {
            try? der.write(to: paths.cert, options: .atomic)
        }
        if let keyData = SecKeyCopyExternalRepresentation(key, nil) as Data? {
            try? keyData.write(to: paths.key, options: [.atomic, .completeFileProtectionUnlessOpen])
        }
    }

    private func loadRootCAFromDisk() throws -> StoredCA? {
        guard let paths = caPaths() else { return nil }
        guard let certData = try? Data(contentsOf: paths.cert),
              let keyData = try? Data(contentsOf: paths.key),
              let cert = SecCertificateCreateWithData(nil, certData as CFData) else {
            return nil
        }
        // 密钥类型没法从文件里读出来，只能试：先按 EC 解，不行再按 RSA 解。
        // 原来这里写的是 Self.keyKind(of: key)，而 key 要到下一行才定义 —— 那一行是编不过的。
        guard let key = Self.rebuildPrivateKey(from: keyData, type: kSecAttrKeyTypeECSECPrimeRandom)
                ?? Self.rebuildPrivateKey(from: keyData, type: kSecAttrKeyTypeRSA) else {
            return nil
        }
        return StoredCA(cert: cert, key: key, der: certData)
    }

    private static func rebuildPrivateKey(from data: Data, type: CFString) -> SecKey? {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: type,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        var error: Unmanaged<CFError>?
        return SecKeyCreateWithData(data as CFData, attrs as CFDictionary, &error)
    }

    // MARK: - 工具

    static func isIPAddress(_ s: String) -> Bool {
        var addr = in_addr()
        if inet_pton(AF_INET, s, &addr) == 1 { return true }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, s, &addr6) == 1 { return true }
        return false
    }

    static func ipBytes(_ s: String) -> Data {
        var addr = in_addr()
        if inet_pton(AF_INET, s, &addr) == 1 {
            return withUnsafeBytes(of: &addr) { Data($0) }
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, s, &addr6) == 1 {
            return withUnsafeBytes(of: &addr6) { Data($0) }
        }
        return Data()
    }

    static func pemEncode(der: Data, label: String) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }

    // MARK: - 错误

    enum CertError: LocalizedError {
        case keyGenerationFailed(CFError?)
        case publicKeyExportFailed
        case certificateParseFailed
        case signingFailed(CFError?)
        case identityCreateFailed
        case caNotReady

        var errorDescription: String? {
            switch self {
            case .keyGenerationFailed(let e): return "生成密钥失败: \(e?.localizedDescription ?? "unknown")"
            case .publicKeyExportFailed: return "导出公钥失败"
            case .certificateParseFailed: return "证书解析失败"
            case .signingFailed(let e): return "签名失败: \(e?.localizedDescription ?? "unknown")"
            case .identityCreateFailed: return "构造 SecIdentity 失败"
            case .caNotReady: return "根证书尚未就绪"
            }
        }
    }
}

/// 轻量 SHA1（仅用于 SKI 计算，不涉安全用途）
enum SHA1 {
    static func hash(_ data: Data) -> Data {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var msg = [UInt8](data)
        let bitLen = UInt64(msg.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in (0..<8).reversed() {
            msg.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        var i = 0
        while i < msg.count {
            for j in 0..<16 {
                let base = i + j * 4
                w[j] = (UInt32(msg[base]) << 24) | (UInt32(msg[base + 1]) << 16) |
                       (UInt32(msg[base + 2]) << 8) | UInt32(msg[base + 3])
            }
            for j in 16..<80 {
                w[j] = rotl(w[j - 3] ^ w[j - 8] ^ w[j - 14] ^ w[j - 16], 1)
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for j in 0..<80 {
                var f: UInt32 = 0
                var k: UInt32 = 0
                switch j {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = rotl(a, 5) &+ f &+ e &+ k &+ w[j]
                e = d; d = c; c = rotl(b, 30); b = a; a = temp
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c
            h[3] = h[3] &+ d; h[4] = h[4] &+ e
            i += 64
        }

        var out = Data()
        for v in h {
            out.append(UInt8((v >> 24) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }
        return out
    }

    private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
    }
}
