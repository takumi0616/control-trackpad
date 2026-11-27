import Foundation
import Testing
@testable import ControlCore

/// 登録した iPhone ごとの鍵（2026-11-28・製品向けのセキュリティ）
@Suite struct PeerKeysTests {
    /// 2 本の端をつなぐ、手元だけの運び手
    final class Pipe: PeerTransport, @unchecked Sendable {
        var stateHandler: ((PeerTransportState) -> Void)?
        var dataHandler: ((Data) -> Void)?
        let kind = "test"
        weak var other: Pipe?
        private var queue: DispatchQueue?
        func start(queue: DispatchQueue) { self.queue = queue; queue.async { self.stateHandler?(.ready) } }
        func send(_ d: Data) { other?.deliver(d) }
        func deliver(_ d: Data) { queue?.async { self.dataHandler?(d) } }
        func cancel() { queue?.async { self.stateHandler?(.closed) } }
        static func pair() -> (Pipe, Pipe) { let a = Pipe(), b = Pipe(); a.other = b; b.other = a; return (a, b) }
    }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var states: [PeerConnection.State] = []
        var messages: [PeerMessage] = []
        func add(_ s: PeerConnection.State) { lock.lock(); states.append(s); lock.unlock() }
        func add(_ m: PeerMessage) { lock.lock(); messages.append(m); lock.unlock() }
        var ready: Bool { lock.lock(); defer { lock.unlock() }; return states.contains(.ready) }
        var failed: Bool { lock.lock(); defer { lock.unlock() }; return states.contains { if case .failed = $0 { return true } else { return false } } }
        var all: [PeerMessage] { lock.lock(); defer { lock.unlock() }; return messages }
    }

    static func key(_ b: UInt8) -> Data { Data(repeating: b, count: 32) }

    func run(initiatorKey: Data, responderKeys: [PeerKey]) async -> (PeerConnection, PeerConnection, Box, Box) {
        let (a, b) = Pipe.pair()
        let pad = PeerConnection(transport: a, psk: initiatorKey, isInitiator: true, label: "iPhone テスト")
        let mac = PeerConnection(transport: b, keys: { responderKeys }, isInitiator: false, label: "Mac")
        let pb = Box(), mb = Box()
        pad.onState = { pb.add($0) }; pad.onMessage = { pb.add($0) }
        mac.onState = { mb.add($0) }; mac.onMessage = { mb.add($0) }
        mac.start(); pad.start()
        for _ in 0..<100 where !(pb.ready && mb.ready) && !(mb.failed || pb.failed) { try? await Task.sleep(nanoseconds: 10_000_000) }
        return (pad, mac, pb, mb)
    }

    @Test func responderPicksTheMatchingDeviceKey() async {
        let (pad, mac, pb, mb) = await run(initiatorKey: Self.key(2),
                                           responderKeys: [PeerKey(id: "dev1", key: Self.key(1)), PeerKey(id: "dev2", key: Self.key(2))])
        #expect(pb.ready && mb.ready)
        #expect(mac.keyID == "dev2")
        #expect(pad.confirmCode != nil && pad.confirmCode == mac.confirmCode)
        #expect(mb.all.contains(.hello(name: "iPhone テスト", role: "pad", version: 1)))
        pad.send(.button(button: 1, down: true))
        for _ in 0..<50 where !mb.all.contains(.button(button: 1, down: true)) { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(mb.all.contains(.button(button: 1, down: true)))
        pad.cancel(); mac.cancel()
    }

    @Test func unknownKeyIsRefusedAndDeliversNothing() async {
        let (pad, mac, _, mb) = await run(initiatorKey: Self.key(9), responderKeys: [PeerKey(id: "dev1", key: Self.key(1))])
        #expect(mb.failed)
        #expect(!mb.ready)
        #expect(mb.all.isEmpty)
        #expect(mac.keyID == nil)
        pad.cancel(); mac.cancel()
    }

    @Test func confirmCodeDiffersPerConnection() async {
        let keys = [PeerKey(id: "pairing", key: Self.key(5))]
        let (p1, m1, _, _) = await run(initiatorKey: Self.key(5), responderKeys: keys)
        let (p2, m2, _, _) = await run(initiatorKey: Self.key(5), responderKeys: keys)
        #expect(p1.confirmCode != nil && p2.confirmCode != nil)
        #expect(p1.confirmCode != p2.confirmCode)   // 乱数が毎回違う（ごく稀に同じでもよいが、固定の値でないこと）
        #expect(p1.confirmCode?.count == 7)          // "123 456"
        p1.cancel(); m1.cancel(); p2.cancel(); m2.cancel()
    }

    @Test func pairingCommandsRoundTrip() {
        let k = Self.key(7)
        let c = PairingCommand.ok(id: "abc123", key: k)
        #expect(PairingCommand.parseOK(c)?.id == "abc123")
        #expect(PairingCommand.parseOK(c)?.key == k)
        #expect(PairingCommand.parseOK("pair-ok:abc:short") == nil)
        #expect(PairingCommand.parseOK("pair-ok::" + k.base64EncodedString()) == nil)
    }

    @Test func payloadKeepsOldFormAndNewFields() {
        let old = PairingPayload(name: "Control-Mac", key: Self.key(1), addresses: [], port: 47401)
        let back = PairingPayload.decode(old.encoded())
        #expect(back == old && back?.isOneTime == false && back?.svc == nil)
        let new = old.with(service: "8F1C2D3E-4A5B-4C6D-9E7F-10A2B3C4D5E9", once: true)
        let nb = PairingPayload.decode(new.encoded())
        #expect(nb?.isOneTime == true && nb?.svc == "8F1C2D3E-4A5B-4C6D-9E7F-10A2B3C4D5E9")
        let r = old.with(relay: Self.key(3))
        #expect(PairingPayload.decode(r.encoded())?.relayKeyData == Self.key(3))
    }
}
