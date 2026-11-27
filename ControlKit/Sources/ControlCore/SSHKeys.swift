import Foundation
import Crypto
import NIOSSH
import Security
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct SSHKeyInfo: Codable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    /// authorized_keys に 1 行で足せる公開鍵
    public var publicKey: String
    public var created: Date
    /// 鍵の種類（"se-p256"＝Secure Enclave の P-256・書き出せない／nil・"ed25519"＝Keychain に置いた ed25519）
    public var kind: String?
    public var isSecureEnclave: Bool { kind == SSHKeyInfo.secureEnclaveKind }
    public static let secureEnclaveKind = "se-p256"
    public var fingerprint: String { SSHFingerprint.fingerprint(ofOpenSSHKey: publicKey) ?? "" }
}

public enum SSHFingerprint {
    /// "ssh-ed25519 AAAA… comment" → "SHA256:…"（OpenSSH と同じ形）
    public static func fingerprint(ofOpenSSHKey line: String) -> String? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        let digest = Data(SHA256.hash(data: blob))
        let b64 = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + b64
    }
}

/// ed25519 の鍵を作り、Keychain に置く。秘密鍵は端末の外へ出さない（公開鍵だけ見せる・渡す）。
public final class KeyStore: ObservableObject {
    @Published public private(set) var keys: [SSHKeyInfo] = []
    private let secrets: SecretStore
    private let url: URL

    public init(secrets: SecretStore, directory: URL? = nil) {
        self.secrets = secrets
        let dir = directory ?? HostStore.defaultDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir.appendingPathComponent("keys.json")
        if let d = try? Data(contentsOf: url), let k = try? JSONDecoder().decode([SSHKeyInfo].self, from: d) { keys = k }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(keys) { try? d.write(to: url, options: [.atomic]) }
    }

    private func account(_ id: UUID) -> String { "key.\(id.uuidString)" }

    /// この端末で Secure Enclave の鍵が作れるか（シミュレータ・古い Mac では作れない）
    public static var secureEnclaveAvailable: Bool {
        #if canImport(CryptoKit) && !targetEnvironment(simulator)
        return SecureEnclave.isAvailable
        #else
        return false
        #endif
    }

    /// Control 専用の鍵を作る（方針：端末ごとに 1 本・できれば Secure Enclave の書き出せない形）。
    /// Secure Enclave が使えればそちら、使えなければ ed25519。name は authorized_keys の注記（例 control-se2-20261127）
    @discardableResult
    public func generatePreferred(name: String) -> SSHKeyInfo {
        #if canImport(CryptoKit) && !targetEnvironment(simulator)
        if Self.secureEnclaveAvailable, let k = try? generateSecureEnclave(name: name) { return k }
        #endif
        return generate(name: name)
    }

    #if canImport(CryptoKit) && !targetEnvironment(simulator)
    /// Secure Enclave の P-256 の鍵を作る。Keychain に置くのは、この端末の Secure Enclave でしか使えない包み（dataRepresentation）だけ
    public func generateSecureEnclave(name: String) throws -> SSHKeyInfo {
        var err: Unmanaged<CFError>?
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, [.privateKeyUsage], &err) else {
            throw err?.takeRetainedValue() ?? OpenSSHKeyParser.ParseError.corrupt
        }
        let priv = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
        let id = UUID()
        secrets.set(priv.dataRepresentation, account: account(id))
        let pub = String(openSSHPublicKey: NIOSSHPrivateKey(secureEnclaveP256Key: priv).publicKey)
        let line = pub.split(separator: " ").prefix(2).joined(separator: " ") + " " + name.replacingOccurrences(of: " ", with: "_")
        let info = SSHKeyInfo(id: id, name: name, publicKey: line, created: Date(), kind: SSHKeyInfo.secureEnclaveKind)
        keys.append(info)
        save()
        return info
    }
    #endif

    @discardableResult
    public func generate(name: String) -> SSHKeyInfo {
        let priv = Curve25519.Signing.PrivateKey()
        let id = UUID()
        secrets.set(priv.rawRepresentation, account: account(id))
        let info = SSHKeyInfo(id: id, name: name, publicKey: Self.openSSHPublicLine(priv.publicKey.rawRepresentation, comment: name), created: Date())
        keys.append(info)
        save()
        return info
    }

    /// OpenSSH の秘密鍵（-----BEGIN OPENSSH PRIVATE KEY-----・暗号なし・ed25519）を取り込む
    @discardableResult
    public func importOpenSSH(name: String, pem: String) throws -> SSHKeyInfo {
        let seed = try OpenSSHKeyParser.ed25519Seed(fromPEM: pem)
        let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let id = UUID()
        secrets.set(priv.rawRepresentation, account: account(id))
        let info = SSHKeyInfo(id: id, name: name, publicKey: Self.openSSHPublicLine(priv.publicKey.rawRepresentation, comment: name), created: Date())
        keys.append(info)
        save()
        return info
    }

    public func delete(_ k: SSHKeyInfo) {
        secrets.delete(account: account(k.id))
        keys.removeAll { $0.id == k.id }
        save()
    }

    public func privateKey(id: UUID) -> NIOSSHPrivateKey? {
        if keys.first(where: { $0.id == id })?.isSecureEnclave == true {
            #if canImport(CryptoKit) && !targetEnvironment(simulator)
            guard let blob = secrets.get(account: account(id)),
                  let k = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob) else { return nil }
            return NIOSSHPrivateKey(secureEnclaveP256Key: k)
            #else
            return nil
            #endif
        }
        guard let raw = secrets.get(account: account(id)), let p = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { return nil }
        return NIOSSHPrivateKey(ed25519Key: p)
    }

    public static func openSSHPublicLine(_ pub32: Data, comment: String) -> String {
        var blob = Data()
        func put(_ d: Data) {
            var n = UInt32(d.count).bigEndian
            blob.append(Data(bytes: &n, count: 4)); blob.append(d)
        }
        put(Data("ssh-ed25519".utf8)); put(pub32)
        return "ssh-ed25519 " + blob.base64EncodedString() + (comment.isEmpty ? "" : " " + comment.replacingOccurrences(of: " ", with: "_"))
    }
}

public enum OpenSSHKeyParser {
    public enum ParseError: Error, LocalizedError {
        case notOpenSSH, encrypted, unsupported(String), corrupt
        public var errorDescription: String? {
            switch self {
            case .notOpenSSH: "OpenSSH 形式（-----BEGIN OPENSSH PRIVATE KEY-----）ではありません"
            case .encrypted: "パスフレーズ付きの鍵は取り込めません（先にパスフレーズを外してください）"
            case .unsupported(let t): "この種類の鍵（\(t)）は取り込めません。ed25519 だけです"
            case .corrupt: "鍵の中身が壊れています"
            }
        }
    }

    public static func ed25519Seed(fromPEM pem: String) throws -> Data {
        let lines = pem.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.first?.contains("BEGIN OPENSSH PRIVATE KEY") == true else { throw ParseError.notOpenSSH }
        let body = lines.dropFirst().filter { !$0.hasPrefix("-----") }.joined()
        guard let raw = Data(base64Encoded: body) else { throw ParseError.corrupt }
        var r = Reader(raw)
        let magic = Data("openssh-key-v1\0".utf8)
        guard r.take(magic.count) == magic else { throw ParseError.notOpenSSH }
        guard let cipher = r.string(), let kdf = r.string(), r.string(allowEmpty: true) != nil else { throw ParseError.corrupt }
        guard cipher == "none", kdf == "none" else { throw ParseError.encrypted }
        guard let n = r.uint32(), n == 1 else { throw ParseError.corrupt }
        guard r.bytes() != nil, let priv = r.bytes() else { throw ParseError.corrupt }
        var p = Reader(priv)
        guard let c1 = p.uint32(), let c2 = p.uint32(), c1 == c2 else { throw ParseError.corrupt }
        guard let type = p.string() else { throw ParseError.corrupt }
        guard type == "ssh-ed25519" else { throw ParseError.unsupported(type) }
        guard let pub = p.bytes(), pub.count == 32, let sec = p.bytes(), sec.count == 64 else { throw ParseError.corrupt }
        return sec.prefix(32)
    }

    struct Reader {
        var d: Data
        var i = 0
        init(_ d: Data) { self.d = d }
        mutating func take(_ n: Int) -> Data? {
            guard n >= 0, i + n <= d.count else { return nil }
            defer { i += n }
            return d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + n))
        }
        mutating func uint32() -> UInt32? {
            guard let x = take(4) else { return nil }
            return x.reduce(0) { ($0 << 8) | UInt32($1) }
        }
        mutating func bytes() -> Data? {
            guard let n = uint32() else { return nil }
            return take(Int(n))
        }
        mutating func string(allowEmpty: Bool = false) -> String? {
            guard let b = bytes() else { return nil }
            if b.isEmpty && !allowEmpty { return "" }
            return String(data: b, encoding: .utf8) ?? ""
        }
    }
}
