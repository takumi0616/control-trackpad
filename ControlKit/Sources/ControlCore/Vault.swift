import Foundation
import Security

/// 秘密（パスワード・鍵・端末どうしの合言葉）を入れる所。Keychain に、この端末だけ（iCloud には出ない）・最初のロック解除の後から読める形で置く。
public protocol SecretStore: AnyObject {
    func set(_ value: Data, account: String)
    func get(account: String) -> Data?
    func delete(account: String)
}

public extension SecretStore {
    func setString(_ s: String, account: String) { set(Data(s.utf8), account: account) }
    func getString(account: String) -> String? { get(account: account).flatMap { String(data: $0, encoding: .utf8) } }
}

public final class KeychainSecretStore: SecretStore {
    public let service: String
    public init(service: String = "net.personalcast.control") { self.service = service }

    private func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func set(_ value: Data, account: String) {
        SecItemDelete(base(account) as CFDictionary)
        var q = base(account)
        q[kSecValueData as String] = value
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    public func get(account: String) -> Data? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public func delete(account: String) { SecItemDelete(base(account) as CFDictionary) }
}

/// 試験用（メモリだけ）
public final class MemorySecretStore: SecretStore {
    private var d: [String: Data] = [:]
    public init() {}
    public func set(_ value: Data, account: String) { d[account] = value }
    public func get(account: String) -> Data? { d[account] }
    public func delete(account: String) { d[account] = nil }
}
