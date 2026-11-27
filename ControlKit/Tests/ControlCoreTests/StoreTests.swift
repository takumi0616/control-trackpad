import Testing
import Foundation
import Crypto
@testable import ControlCore

/// 鍵・指紋・接続先・相手の鍵の覚え（秘密は試験用のメモリの入れ物だけ。本物の鍵・住所は書かない）
@Suite struct StoreTests {
    func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("control-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// ssh-keygen -lf で出した指紋と同じになる（使い捨ての鍵の公開鍵だけ。秘密鍵は作ってすぐ消した）
    @Test func fingerprintMatchesOpenSSH() {
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMDzI8pQo6ELXnTs69VJ9ah4w2xApWFStCtFYtB2iBl/ test-vector"
        #expect(SSHFingerprint.fingerprint(ofOpenSSHKey: line) == "SHA256:+vRp2+Lnn1mPnMZZlS1/lCGhA89O4yn2HjxS2E5mMWU")
        #expect(SSHFingerprint.fingerprint(ofOpenSSHKey: "壊れた") == nil)
    }

    /// 公開鍵の 1 行は「ssh-ed25519 <本体> <注記>」で、本体を読み直すと同じ鍵
    @Test func publicLineFormat() throws {
        let k = Curve25519.Signing.PrivateKey()
        let line = KeyStore.openSSHPublicLine(k.publicKey.rawRepresentation, comment: "control se2")
        let parts = line.split(separator: " ")
        #expect(parts.count == 3)
        #expect(parts[0] == "ssh-ed25519")
        #expect(parts[2] == "control_se2")
        let blob = try #require(Data(base64Encoded: String(parts[1])))
        #expect(blob.count == 4 + 11 + 4 + 32)
        #expect(blob.suffix(32) == k.publicKey.rawRepresentation)
    }

    /// OpenSSH の秘密鍵の形を試験の中で組み立てて、取り込めるか（暗号つき・別の種類は断る）
    static func openSSHPEM(seed: Data, pub: Data, cipher: String = "none", type: String = "ssh-ed25519") -> String {
        func u32(_ n: Int) -> Data { var b = UInt32(n).bigEndian; return Data(bytes: &b, count: 4) }
        func str(_ d: Data) -> Data { u32(d.count) + d }
        let pubBlob = str(Data(type.utf8)) + str(pub)
        var priv = u32(0x1234_5678) + u32(0x1234_5678) + str(Data(type.utf8)) + str(pub) + str(seed + pub) + str(Data("c".utf8))
        var pad: UInt8 = 1
        while priv.count % 8 != 0 { priv.append(pad); pad += 1 }
        let body = Data("openssh-key-v1\0".utf8) + str(Data(cipher.utf8)) + str(Data((cipher == "none" ? "none" : "bcrypt").utf8)) + str(Data())
            + u32(1) + str(pubBlob) + str(priv)
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n" + body.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    @Test func importOpenSSHKey() throws {
        let k = Curve25519.Signing.PrivateKey()
        let pem = Self.openSSHPEM(seed: k.rawRepresentation, pub: k.publicKey.rawRepresentation)
        #expect(try OpenSSHKeyParser.ed25519Seed(fromPEM: pem) == k.rawRepresentation)
        let store = KeyStore(secrets: MemorySecretStore(), directory: tempDir())
        let info = try store.importOpenSSH(name: "取り込み", pem: pem)
        #expect(info.publicKey.hasPrefix(KeyStore.openSSHPublicLine(k.publicKey.rawRepresentation, comment: "").trimmingCharacters(in: .whitespaces)))
        #expect(store.privateKey(id: info.id) != nil)
        #expect(throws: OpenSSHKeyParser.ParseError.self) {
            try OpenSSHKeyParser.ed25519Seed(fromPEM: Self.openSSHPEM(seed: k.rawRepresentation, pub: k.publicKey.rawRepresentation, cipher: "aes256-ctr"))
        }
        #expect(throws: OpenSSHKeyParser.ParseError.self) { try OpenSSHKeyParser.ed25519Seed(fromPEM: "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n") }
    }

    @Test func keyStoreGenerateAndDelete() {
        let secrets = MemorySecretStore()
        let dir = tempDir()
        let store = KeyStore(secrets: secrets, directory: dir)
        let k = store.generate(name: "control-se2")
        #expect(store.keys.count == 1)
        #expect(store.privateKey(id: k.id) != nil)
        #expect(k.fingerprint.hasPrefix("SHA256:"))
        // 読み直しても一覧が残る（秘密は一覧のファイルに入らない）
        let again = KeyStore(secrets: secrets, directory: dir)
        #expect(again.keys.map(\.id) == [k.id])
        let json = (try? String(contentsOf: dir.appendingPathComponent("keys.json"), encoding: .utf8)) ?? ""
        #expect(!json.contains(secrets.get(account: "key.\(k.id.uuidString)")!.base64EncodedString()))
        store.delete(k)
        #expect(store.keys.isEmpty)
        #expect(store.privateKey(id: k.id) == nil)
    }

    @Test func knownHostsFlow() {
        let kh = KnownHostsStore(directory: tempDir())
        let a = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMDzI8pQo6ELXnTs69VJ9ah4w2xApWFStCtFYtB2iBl/ one"
        let b = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB two"
        #expect(kh.check(host: "Air", port: 22, openSSHKey: a) == .unknown)
        kh.remember(host: "Air", port: 22, openSSHKey: a)
        // 注記と大文字小文字は見ない
        #expect(kh.check(host: "air", port: 22, openSSHKey: a.replacingOccurrences(of: " one", with: " 別の注記")) == .match)
        if case .changed = kh.check(host: "air", port: 22, openSSHKey: b) {} else { Issue.record("鍵が変わったのに changed にならない") }
        // 番号が違えば別の相手
        #expect(kh.check(host: "air", port: 2222, openSSHKey: a) == .unknown)
        kh.replace(host: "air", port: 22, openSSHKey: b)
        #expect(kh.check(host: "air", port: 22, openSSHKey: b) == .match)
        #expect(kh.check(host: "air", port: 22, openSSHKey: a) != .match)
    }

    @Test func hostStoreKeepsSecretsInVault() {
        let secrets = MemorySecretStore()
        let dir = tempDir()
        let hs = HostStore(secrets: secrets, directory: dir)
        var h = HostProfile(name: "見本", address: "host.invalid", username: "user")
        hs.upsert(h, sshPassword: "pw-ssh-test")
        #expect(hs.sshPassword(for: h) == "pw-ssh-test")
        // 画面共有の合言葉が無ければ ssh のパスワード
        #expect(hs.vncPassword(for: h) == "pw-ssh-test")
        hs.upsert(h, vncPassword: "pw-vnc-test")
        #expect(hs.vncPassword(for: h) == "pw-vnc-test")
        let json = (try? String(contentsOf: dir.appendingPathComponent("hosts.json"), encoding: .utf8)) ?? ""
        #expect(!json.contains("pw-ssh-test") && !json.contains("pw-vnc-test"))
        h.name = "見本 2"
        hs.upsert(h)
        #expect(HostStore(secrets: secrets, directory: dir).hosts.map(\.name) == ["見本 2"])
        hs.delete(h)
        #expect(hs.hosts.isEmpty)
        #expect(secrets.get(account: h.sshPasswordAccount) == nil && secrets.get(account: h.vncPasswordAccount) == nil)
    }

    @Test func addFromLaunchArgumentOnce() {
        let dir = tempDir()
        let hs = HostStore(secrets: MemorySecretStore(), directory: dir)
        #expect(hs.addFromLaunchArgument("見本 A|a.invalid|user; 見本 B | b.invalid | user ;壊れた|c.invalid") == 2)
        #expect(hs.hosts.map(\.name) == ["見本 A", "見本 B"])
        #expect(hs.hosts.allSatisfy { !$0.pasteViaSSH && $0.authMethod == .password })
        // 2 回目の起動：同じ住所・ユーザー名は増やさない
        #expect(hs.addFromLaunchArgument("見本 A|A.INVALID|user") == 0)
        #expect(HostStore(secrets: MemorySecretStore(), directory: dir).hosts.count == 2)
    }
}

/// Secure Enclave の鍵（使える Mac・iPhone の時だけ。署名の無い試験では作れないことがあるので、作れなければ飛ばす）
@Suite struct SecureEnclaveKeyTests {
    @Test func generatePreferredGivesUsableKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("control-se-\(UUID().uuidString)")
        let store = KeyStore(secrets: MemorySecretStore(), directory: dir)
        let k = store.generatePreferred(name: "control-test-20261127")
        #expect(store.privateKey(id: k.id) != nil)
        #expect(k.publicKey.hasSuffix(" control-test-20261127"))
        if k.isSecureEnclave { #expect(k.publicKey.hasPrefix("ecdsa-sha2-nistp256 ")) }
        else { #expect(k.publicKey.hasPrefix("ssh-ed25519 ")) }
        #expect(k.fingerprint.hasPrefix("SHA256:"))
    }
}
