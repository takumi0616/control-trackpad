#if os(macOS)
import Foundation
import Testing
import Crypto
import NIOSSH
@testable import ControlCore

/// 本物の sshd へつなぐ試験（計画書 段 2「SSH の実接続」）。
/// Air（macOS）の上で、使い捨ての sshd を利用者の権限で 127.0.0.1 だけに立てる。
/// ~/.ssh/authorized_keys には触らない（使い捨ての置き場の鍵の表だけを読ませる）。終わったら止めて消す。
/// 普段の check.sh では走らない。`CTL_LIVE_SSH=1 swift test --filter LiveSSH` の時だけ。
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CTL_LIVE_SSH"] == "1"))
struct LiveSSHTests {

    final class Server {
        let dir: URL
        let port: Int
        let process: Process
        let clientPEM: String
        let otherPEM: String

        init() throws {
            // 前の回が途中で落ちて残した使い捨ての sshd と置き場を片付ける（defer が走らなかった時）
            _ = try? Self.run("/usr/bin/pkill", ["-f", "sshd -D -e -f .*/ctl-live-ssh-"])
            let tmp = FileManager.default.temporaryDirectory
            for old in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [] where old.hasPrefix("ctl-live-ssh-") {
                try? FileManager.default.removeItem(at: tmp.appendingPathComponent(old))
            }
            dir = tmp.appendingPathComponent("ctl-live-ssh-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for name in ["host", "client", "other"] {
                try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "ctl-live-\(name)", "-f", dir.appendingPathComponent(name).path])
            }
            clientPEM = try String(contentsOf: dir.appendingPathComponent("client"), encoding: .utf8)
            otherPEM = try String(contentsOf: dir.appendingPathComponent("other"), encoding: .utf8)
            try FileManager.default.copyItem(at: dir.appendingPathComponent("client.pub"), to: dir.appendingPathComponent("authorized_keys"))
            port = Int.random(in: 41000...48999)
            let cfg = """
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey \(dir.appendingPathComponent("host").path)
            AuthorizedKeysFile \(dir.appendingPathComponent("authorized_keys").path)
            PidFile \(dir.appendingPathComponent("sshd.pid").path)
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            PubkeyAuthentication yes
            UsePAM no
            StrictModes no
            AllowUsers \(NSUserName())
            """
            try cfg.write(to: dir.appendingPathComponent("sshd_config"), atomically: true, encoding: .utf8)
            process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
            process.arguments = ["-D", "-e", "-f", dir.appendingPathComponent("sshd_config").path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle(forWritingAtPath: "/dev/null")
            try process.run()
            // 待ち受けが始まるまで待つ（最長 5 秒）
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if Self.canConnect(port: port) { return }
                Thread.sleep(forTimeInterval: 0.1)
            }
            stop()
            throw SSHError.connectFailed("使い捨ての sshd が立ちません")
        }

        func stop() {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: dir)
        }

        static func run(_ path: String, _ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            try p.run(); p.waitUntilExit()
            if p.terminationStatus != 0 { throw SSHError.channelFailed("\(path) \(p.terminationStatus)") }
        }

        static func canConnect(port: Int) -> Bool {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = in_port_t(UInt16(port).bigEndian)
            a.sin_addr.s_addr = inet_addr("127.0.0.1")
            return withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
            }
        }
    }

    final class Prompts: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [HostKeyPrompt] = []
        func add(_ p: HostKeyPrompt) { lock.lock(); list.append(p); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return list.count }
    }

    static func key(_ pem: String) throws -> NIOSSHPrivateKey {
        let seed = try OpenSSHKeyParser.ed25519Seed(fromPEM: pem)
        return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
    }

    @Test func keyLoginExecShellAndHostKeys() async throws {
        let server = try Server()
        defer { server.stop() }
        let known = KnownHostsStore(persist: false)
        let prompts = Prompts()
        let creds = SSHCredentials(username: NSUserName(), privateKey: try Self.key(server.clientPEM))

        // 1) 初めての相手：鍵を見せて（ここでは受け入れて）つなぐ。命令・標準入力・終わりの番号・日本語
        let c1 = SSHConnection(host: "127.0.0.1", port: server.port, credentials: creds, knownHosts: known) { p in
            prompts.add(p); return true
        }
        try await c1.connect()
        let r = try await c1.exec("printf 'hi:'; cat; exit 3", stdin: Data("あいう\n".utf8))
        #expect(String(decoding: r.stdout, as: UTF8.self) == "hi:あいう\n")
        #expect(r.status == 3)
        #expect(prompts.count == 1)

        // 2) 対話の端末（PTY）：打った字が返り、計算の答えが出る
        let out = Prompts.Buffer()
        let shell = try await c1.openShell(cols: 80, rows: 24, onData: { out.append($0) }, onClose: {})
        shell.write(Data("echo CTL$((6*7))END\n".utf8))
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, !out.text.contains("CTL42END") { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(out.text.contains("CTL42END"))
        shell.write(Data("exit\n".utf8))
        c1.close()

        // 3) 2 回目：覚えた鍵と合うので、聞かずにつながる
        let c2 = SSHConnection(host: "127.0.0.1", port: server.port, credentials: creds, knownHosts: known) { p in
            prompts.add(p); return true
        }
        try await c2.connect()
        let r2 = try await c2.exec("echo ok")
        #expect(String(decoding: r2.stdout, as: UTF8.self) == "ok\n")
        #expect(prompts.count == 1)
        c2.close()

        // 4〜6 の失敗は、相手の待ち時間（sshd は 120 秒）を待たずに、すぐ返ること
        let failStart = Date()

        // 4) 違う鍵：ログインできない
        let bad = SSHConnection(host: "127.0.0.1", port: server.port,
                                credentials: SSHCredentials(username: NSUserName(), privateKey: try Self.key(server.otherPEM)),
                                knownHosts: known) { _ in true }
        try await bad.connect()
        await #expect(throws: SSHError.self) { _ = try await bad.exec("echo no") }
        bad.close()

        // 5) 相手の鍵が変わった（別の鍵を覚えさせておく）：つながない
        let other = KnownHostsStore(persist: false)
        let fake = try String(contentsOf: server.dir.appendingPathComponent("other.pub"), encoding: .utf8)
        other.remember(host: "127.0.0.1", port: server.port, openSSHKey: fake.trimmingCharacters(in: .whitespacesAndNewlines))
        let c3 = SSHConnection(host: "127.0.0.1", port: server.port, credentials: creds, knownHosts: other) { _ in true }
        var changed = false
        do {
            try await c3.connect()
            _ = try await c3.exec("echo no")
        } catch SSHError.hostKeyChanged {
            changed = true
        } catch {
            Issue.record("鍵の変化ではない失敗：\(error)")
        }
        #expect(changed)
        c3.close()

        // 6) 鍵を断ったら：つながない
        let c4 = SSHConnection(host: "127.0.0.1", port: server.port, credentials: creds, knownHosts: KnownHostsStore(persist: false)) { _ in false }
        var rejected = false
        do {
            try await c4.connect()
            _ = try await c4.exec("echo no")
        } catch SSHError.hostKeyRejected {
            rejected = true
        } catch {
            Issue.record("断ったのに別の失敗：\(error)")
        }
        #expect(rejected)
        c4.close()
        #expect(Date().timeIntervalSince(failStart) < 20, "失敗が返るまで \(Int(Date().timeIntervalSince(failStart))) 秒")
    }
}

extension LiveSSHTests.Prompts {
    final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }
}
#endif
