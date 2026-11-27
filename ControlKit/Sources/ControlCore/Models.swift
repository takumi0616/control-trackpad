import Foundation
import Combine

/// 接続先 1 件。パスワードは Keychain（アカウント名は `Vault` の表）。ここには入れない。
public struct HostProfile: Codable, Identifiable, Hashable {
    public enum AuthMethod: String, Codable, CaseIterable { case password, key }

    public var id: UUID
    public var name: String
    public var address: String
    public var sshPort: Int
    public var username: String
    public var authMethod: AuthMethod
    /// authMethod が key の時に使う鍵（SSHKeyInfo.id）
    public var keyID: UUID?
    public var vncPort: Int
    /// 画面共有のユーザー名。空なら ssh と同じ
    public var vncUsername: String
    /// 端末に送る LANG（空なら送らない）
    public var locale: String
    /// 日本語を貼り付けで送る時に、ssh で相手の `pbcopy` を使う（相手が Mac の時）
    public var pasteViaSSH: Bool
    public var note: String
    public var lastUsed: Date?

    public init(id: UUID = UUID(), name: String = "", address: String = "", sshPort: Int = 22, username: String = "",
                authMethod: AuthMethod = .password, keyID: UUID? = nil, vncPort: Int = 5900, vncUsername: String = "",
                locale: String = "en_US.UTF-8", pasteViaSSH: Bool = true, note: String = "", lastUsed: Date? = nil) {
        self.id = id; self.name = name; self.address = address; self.sshPort = sshPort; self.username = username
        self.authMethod = authMethod; self.keyID = keyID; self.vncPort = vncPort; self.vncUsername = vncUsername
        self.locale = locale; self.pasteViaSSH = pasteViaSSH; self.note = note; self.lastUsed = lastUsed
    }

    public var effectiveVNCUsername: String { vncUsername.isEmpty ? username : vncUsername }
    public var displayName: String { name.isEmpty ? address : name }

    // Keychain のアカウント名
    public var sshPasswordAccount: String { "host.\(id.uuidString).ssh" }
    public var vncPasswordAccount: String { "host.\(id.uuidString).vnc" }
    /// 近くで直接つなぐ（網なし）ための、Mac の受け手の QR の中身（合言葉を含むので Keychain）
    public var relayAccount: String { "host.\(id.uuidString).relay" }
}

/// 接続先の一覧（JSON を Application Support に置く。秘密は入れない）
public final class HostStore: ObservableObject {
    @Published public private(set) var hosts: [HostProfile] = []
    public let secrets: SecretStore
    private let url: URL

    public init(secrets: SecretStore, directory: URL? = nil) {
        self.secrets = secrets
        let dir = directory ?? Self.defaultDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir.appendingPathComponent("hosts.json")
        load()
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ControlApp", isDirectory: true)
    }

    private func load() {
        guard let d = try? Data(contentsOf: url), let h = try? JSONDecoder().decode([HostProfile].self, from: d) else { return }
        hosts = h
    }

    private func save() {
        guard let d = try? JSONEncoder().encode(hosts) else { return }
        try? d.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    public func upsert(_ h: HostProfile, sshPassword: String? = nil, vncPassword: String? = nil) {
        if let i = hosts.firstIndex(where: { $0.id == h.id }) { hosts[i] = h } else { hosts.append(h) }
        if let p = sshPassword { if p.isEmpty { secrets.delete(account: h.sshPasswordAccount) } else { secrets.setString(p, account: h.sshPasswordAccount) } }
        if let p = vncPassword { if p.isEmpty { secrets.delete(account: h.vncPasswordAccount) } else { secrets.setString(p, account: h.vncPasswordAccount) } }
        save()
    }

    /// 起動の引数で接続先を足す（-CTL_ADD_HOST "名前|住所|ユーザー名;名前|住所|ユーザー名"）。
    /// 住所はソースや資料に書かず、入れる時の引数で一度だけ渡すため。パスワードは受け取らない（本人が画面で打つ）。
    /// 同じ住所・ユーザー名の接続先が既にあれば足さない（何度起動しても増えない）。足した数を返す。
    @discardableResult
    public func addFromLaunchArgument(_ spec: String) -> Int {
        var added = 0
        for entry in spec.split(separator: ";") {
            let f = entry.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard f.count == 3, !f[1].isEmpty, !f[2].isEmpty else { continue }
            if hosts.contains(where: { $0.address.lowercased() == f[1].lowercased() && $0.username == f[2] }) { continue }
            // 日本語の貼り付けは画面共有のクリップボードで（ssh のパスワードがまだ無いので）
            hosts.append(HostProfile(name: f[0], address: f[1], username: f[2], pasteViaSSH: false))
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    public func touch(_ id: UUID) {
        guard let i = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[i].lastUsed = Date()
        save()
    }

    public func delete(_ h: HostProfile) {
        secrets.delete(account: h.sshPasswordAccount)
        secrets.delete(account: h.vncPasswordAccount)
        secrets.delete(account: h.relayAccount)
        hosts.removeAll { $0.id == h.id }
        save()
    }

    public func sshPassword(for h: HostProfile) -> String? { secrets.getString(account: h.sshPasswordAccount) }
    /// 近くで直接つなぐための組（Mac の受け手の QR を読んだ物）。nil で外す
    public func relayPairing(for h: HostProfile) -> PairingPayload? { secrets.getString(account: h.relayAccount).flatMap(PairingPayload.decode) }
    public func setRelayPairing(_ p: PairingPayload?, for h: HostProfile) {
        if let p { secrets.setString(p.encoded(), account: h.relayAccount) } else { secrets.delete(account: h.relayAccount) }
        objectWillChange.send()
    }
    public func vncPassword(for h: HostProfile) -> String? {
        // 画面共有の合言葉が別に無ければ ssh のパスワードを使う（Mac は同じ物）
        secrets.getString(account: h.vncPasswordAccount) ?? secrets.getString(account: h.sshPasswordAccount)
    }
}
