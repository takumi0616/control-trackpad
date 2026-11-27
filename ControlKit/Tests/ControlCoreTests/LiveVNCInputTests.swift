#if os(macOS)
import Foundation
import Testing
import RoyalVNCKit

/// 画面共有（VNC）へ、指・キーの入力が本当に出ていくかの試験（11/27 B の試しで「Mac のポインタが動かない」の確かめ）。
/// Air の上に、届いた入力を書き留めるだけの偽の画面共有（RFB 3.8・認証なし・127.0.0.1 だけ）を python で立て、
/// アプリと同じ RoyalVNCKit でつないで送る。本物の Mac の画面共有にはつながない（パスワードが要るため）。
/// 普段の check.sh では走らない。`CTL_LIVE_VNC=1 swift test --filter LiveVNCInput` の時だけ。
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CTL_LIVE_VNC"] == "1"))
struct LiveVNCInputTests {

    static let serverPy = #"""
import socket, struct, sys
port, log = int(sys.argv[1]), sys.argv[2]
out = open(log, "w", buffering=1)
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port)); s.listen(1); s.settimeout(20)
c, _ = s.accept(); c.settimeout(20)
def rd(n):
    b = b""
    while len(b) < n:
        x = c.recv(n - len(b))
        if not x: raise SystemExit(0)
        b += x
    return b
c.sendall(b"RFB 003.008\n"); rd(12)
c.sendall(bytes([1, 1])); rd(1); c.sendall(struct.pack(">I", 0))
rd(1)
pf = struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
c.sendall(struct.pack(">HH", 800, 600) + pf + struct.pack(">I", 4) + b"fake")
out.write("init\n")
sent_update = False
while True:
    t = rd(1)[0]
    if t == 0: rd(19)
    elif t == 2:
        _, n = struct.unpack(">BH", rd(3)); rd(4 * n)
    elif t == 3:
        rd(9)
        if not sent_update:
            c.sendall(struct.pack(">BxH", 0, 0)); sent_update = True
    elif t == 4:
        down, key = struct.unpack(">B2xI", rd(7)); out.write("key %d %d\n" % (down, key))
    elif t == 5:
        mask, x, y = struct.unpack(">BHH", rd(5)); out.write("pointer %d %d %d\n" % (mask, x, y))
    elif t == 6:
        n = struct.unpack(">3xI", rd(7))[0]; out.write("cut %s\n" % rd(n).decode("latin-1"))
    else:
        out.write("unknown %d\n" % t); break
"""#

    final class Watcher: NSObject, VNCConnectionDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var created = false
        var hasFramebuffer: Bool { lock.lock(); defer { lock.unlock() }; return created }
        func connection(_ connection: VNCConnection, stateDidChange connectionState: VNCConnection.ConnectionState) {}
        func connection(_ connection: VNCConnection, credentialFor authenticationType: VNCAuthenticationType, completion: @escaping (VNCCredential?) -> Void) { completion(nil) }
        func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) { lock.lock(); created = true; lock.unlock() }
        func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {}
        func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer, x: UInt16, y: UInt16, width: UInt16, height: UInt16) {}
        func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {}
    }

    /// 偽の画面共有を立て、つないで、ポインタ・クリック・キー・クリップボードを送り、届いた行を返す
    static func sendThrough(inputMode: VNCConnection.Settings.InputMode) async throws -> [String] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctl-live-vnc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let py = dir.appendingPathComponent("fake_rfb.py"), log = dir.appendingPathComponent("got.log")
        try serverPy.write(to: py, atomically: true, encoding: .utf8)
        let port = Int.random(in: 49000...50999)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [py.path, String(port), log.path]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        try await Task.sleep(nanoseconds: 600_000_000)

        let settings = VNCConnection.Settings(isDebugLoggingEnabled: false, hostname: "127.0.0.1", port: UInt16(port),
                                              isShared: true, isScalingEnabled: false, useDisplayLink: false,
                                              inputMode: inputMode, isClipboardRedirectionEnabled: false,
                                              colorDepth: .depth24Bit, frameEncodings: VNCFrameEncodingType.defaultFrameEncodings)
        let c = VNCConnection(settings: settings)
        let w = Watcher()
        c.delegate = w
        c.connect()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, !w.hasFramebuffer { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(w.hasFramebuffer, "偽の画面共有につながらない")
        c.mouseMove(x: 100, y: 200)
        c.mouseButtonDown(.left, x: 100, y: 200)
        c.mouseButtonUp(.left, x: 100, y: 200)
        c.mouseButtonDown(.right, x: 110, y: 210)
        c.mouseButtonUp(.right, x: 110, y: 210)
        c.keyDown(VNCKeyCode(0x61))
        c.keyUp(VNCKeyCode(0x61))
        c.sendClipboardText("abc")
        try await Task.sleep(nanoseconds: 1_200_000_000)
        c.disconnect()
        try await Task.sleep(nanoseconds: 300_000_000)
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @Test func pointerClicksAndKeysReachTheServer() async throws {
        let got = try await Self.sendThrough(inputMode: .forwardKeyboardShortcutsIfNotInUseLocally)
        #expect(got.first == "init")
        #expect(got.contains("pointer 0 100 200"))       // 動かす
        #expect(got.contains("pointer 1 100 200"))       // 左を押す
        #expect(got.contains("pointer 4 110 210"))       // 右を押す（RFB の右は 3 番目のビット）
        #expect(got.contains("key 1 97") && got.contains("key 0 97"))
        #expect(got.contains("cut abc"))
    }

    /// 前の設定（.none）では、ポインタもキーも 1 つも出ない＝本人の「Mac のポインタが動かない」の原因
    @Test func inputModeNoneSendsNothing() async throws {
        let got = try await Self.sendThrough(inputMode: .none)
        #expect(got.first == "init")
        #expect(!got.contains { $0.hasPrefix("pointer") || $0.hasPrefix("key") })
    }
}
#endif
