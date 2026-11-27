import Testing
import Foundation
@testable import ControlCore

/// 2 台の伝言と暗号の枠（計画書 §2：HKDF(SHA-256)＋ChaChaPoly）
@Suite struct PeerTests {
    let psk = Data((0..<32).map { UInt8($0) })
    let nA = Data(repeating: 0xA1, count: 16), nB = Data(repeating: 0xB2, count: 16)

    func pair() -> (SecureSession, SecureSession) {
        (SecureSession(psk: psk, initiatorNonce: nA, responderNonce: nB, isInitiator: true),
         SecureSession(psk: psk, initiatorNonce: nA, responderNonce: nB, isInitiator: false))
    }

    @Test func roundTripBothDirections() throws {
        var (pad, screen) = pair()
        for i in 0..<5 {
            let m = Data("こんにちは \(i)".utf8)
            let frame = try pad.seal(m)
            #expect(frame.count == 4 + m.count + 16)
            var r = FrameReader(); r.append(frame)
            let got = try r.next(); let body = try #require(got)
            #expect(try screen.open(body: body) == m)
            let back = try screen.seal(Data("返事 \(i)".utf8))
            var r2 = FrameReader(); r2.append(back)
            let got2 = try r2.next(); let body2 = try #require(got2)
            #expect(try pad.open(body: body2) == Data("返事 \(i)".utf8))
        }
    }

    @Test func wrongKeyCannotOpen() throws {
        var pad = SecureSession(psk: psk, initiatorNonce: nA, responderNonce: nB, isInitiator: true)
        var other = SecureSession(psk: Data(repeating: 9, count: 32), initiatorNonce: nA, responderNonce: nB, isInitiator: false)
        let f = try pad.seal(Data("x".utf8))
        #expect(throws: SecureChannelError.self) { try other.open(body: f.dropFirst(4)) }
    }

    @Test func replayAndTamperAreRejected() throws {
        var (pad, screen) = pair()
        let f1 = Data(try pad.seal(Data("1".utf8)).dropFirst(4))
        _ = try screen.open(body: f1)
        // 同じ枠をもう一度（再送）：通し番号が進んでいるので開けない
        #expect(throws: SecureChannelError.self) { try screen.open(body: f1) }
        var (p2, s2) = pair()
        var f2 = Data(try p2.seal(Data("abc".utf8)).dropFirst(4))
        f2[f2.startIndex] ^= 0x01
        #expect(throws: SecureChannelError.self) { try s2.open(body: f2) }
    }

    @Test func frameReaderSplitsAndJoins() throws {
        var (pad, _) = pair()
        let a = try pad.seal(Data("aa".utf8)), b = try pad.seal(Data("bbbb".utf8))
        let all = a + b
        var r = FrameReader()
        // 1 バイトずつ届いても、2 つの枠に切れる
        var bodies: [Data] = []
        for byte in all {
            r.append(Data([byte]))
            while let body = try r.next() { bodies.append(body) }
        }
        #expect(bodies.count == 2)
        #expect(bodies[0] == Data(a.dropFirst(4)))
        #expect(bodies[1] == Data(b.dropFirst(4)))
    }

    @Test func frameReaderRejectsHugeLength() {
        var r = FrameReader()
        r.append(Data([0x7F, 0xFF, 0xFF, 0xFF]))
        #expect(throws: SecureChannelError.self) { try r.next() }
    }

    @Test func messagesRoundTrip() {
        let all: [PeerMessage] = [
            .hello(name: "SE", role: "pad", version: 1), .move(dx: 1.5, dy: -2), .button(button: 1, down: true),
            .scroll(dx: 0, dy: 12), .key(keysym: 0xffeb, down: false), .text("日本語の文"), .composing("にほん"),
            .combo(keysyms: [0xffe3, 0xff52]), .zoom(factor: 1.1), .state(width: 2560, height: 1600, status: "ok", x: 1, y: 2, scale: 0.5),
            .ping(id: 3), .pong(id: 3), .command("fit"),
        ]
        for m in all { #expect(PeerCodec.decode(PeerCodec.encode(m)) == m) }
        #expect(PeerCodec.decode(Data("{}".utf8)) == nil)
    }

    @Test func pairingPayloadRoundTrip() throws {
        let p = PairingPayload(name: "17e", key: psk, addresses: ["192.0.2.1", "198.51.100.7"], port: 47401)
        let s = p.encoded()
        #expect(s.hasPrefix("control-pair:"))
        let q = try #require(PairingPayload.decode(s))
        #expect(q == p)
        #expect(q.keyData == psk)
        // 合言葉が 32 バイトでない・頭が違う物は受けない
        #expect(PairingPayload.decode(PairingPayload(name: "x", key: Data(count: 8), addresses: [], port: 1).encoded()) == nil)
        #expect(PairingPayload.decode("other:" + s) == nil)
    }
}
