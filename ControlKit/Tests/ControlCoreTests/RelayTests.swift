import Testing
import Foundation
import Network
@testable import ControlCore

/// 近くの iPhone から Mac へ直接つなぐ線（RelayServer ↔ RelayBridge）。網の代わりに 127.0.0.1 で、
/// 「画面共有」の代わりの声を返す受け口へ、合言葉つきで流れるか・合言葉が違えば流れないかを見る
@Suite(.serialized) struct RelayTests {
    final class Echo: @unchecked Sendable {
        let l: NWListener
        init() throws { l = try NWListener(using: .tcp, on: .any) }
        func start() async -> UInt16 {
            l.newConnectionHandler = { c in
                c.start(queue: .global())
                c.send(content: Data("RFB 003.889\n".utf8), completion: .contentProcessed { _ in })   // 画面共有の最初の挨拶の代わり
                func loop() {
                    c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { d, _, done, _ in
                        if let d, !d.isEmpty { c.send(content: d, completion: .contentProcessed { _ in loop() }) }
                        else if !done { loop() }
                    }
                }
                loop()
            }
            return await withCheckedContinuation { k in
                let once = Once<UInt16>()
                once.set { k.resume(returning: $0) }
                l.stateUpdateHandler = { [l] st in if case .ready = st { once.fire(l.port!.rawValue) } }
                l.start(queue: .global())
            }
        }
    }

    /// 手元の番号へつなぎ、送って、want の長さまで受ける（時間切れは空）
    func talk(port: UInt16, send: Data, want: Int, timeout: Double = 3) async -> Data {
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let box = Once<Data>()
        let got = LockedData()
        return await withCheckedContinuation { k in
            box.set { k.resume(returning: $0) }
            func loop() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { d, _, done, e in
                    if let d { got.append(d) }
                    if got.count >= want { box.fire(got.value); c.cancel(); return }
                    if done || e != nil { box.fire(got.value); return }
                    loop()
                }
            }
            c.stateUpdateHandler = { st in
                if case .ready = st { c.send(content: send, completion: .contentProcessed { _ in }); loop() }
                if case .failed = st { box.fire(got.value) }
            }
            c.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { c.cancel(); box.fire(got.value) }
        }
    }

    final class LockedData: @unchecked Sendable {
        private let lock = NSLock(); private var d = Data()
        func append(_ x: Data) { lock.lock(); d.append(x); lock.unlock() }
        var value: Data { lock.lock(); defer { lock.unlock() }; return d }
        var count: Int { value.count }
    }

    @Test func bytesFlowThroughBridgeAndServer() async throws {
        let echo = try Echo(); let ep = await echo.start()
        let key = Data((0..<32).map { UInt8($0) })
        let server = RelayServer(psk: key, name: nil, targets: [RelayNet.targetVNC: ep])
        try await server.start()
        let bridge = RelayBridge(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port!)!), psk: key, target: RelayNet.targetVNC)
        let local = try await bridge.start()
        let hello = "RFB 003.889\n"
        let big = Data((0..<200_000).map { UInt8($0 % 251) })   // 画面の絵くらいの量も崩れずに通る
        let got = await talk(port: local, send: big, want: hello.utf8.count + big.count, timeout: 6)
        #expect(got.prefix(hello.utf8.count) == Data(hello.utf8))
        #expect(got.dropFirst(hello.utf8.count) == big)
        bridge.stop(); server.stop(); echo.l.cancel()
    }

    @Test func wrongKeyGetsNothing() async throws {
        let echo = try Echo(); let ep = await echo.start()
        let server = RelayServer(psk: Data(repeating: 1, count: 32), name: nil, targets: [RelayNet.targetVNC: ep])
        try await server.start()
        let bridge = RelayBridge(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port!)!), psk: Data(repeating: 2, count: 32), target: RelayNet.targetVNC)
        let local = try await bridge.start()
        let got = await talk(port: local, send: Data("x".utf8), want: 1, timeout: 2)
        #expect(got.isEmpty)
        bridge.stop(); server.stop(); echo.l.cancel()
    }

    @Test func unknownTargetIsRefused() async throws {
        let echo = try Echo(); let ep = await echo.start()
        let key = Data(repeating: 3, count: 32)
        let server = RelayServer(psk: key, name: nil, targets: [RelayNet.targetVNC: ep])
        try await server.start()
        let bridge = RelayBridge(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port!)!), psk: key, target: RelayNet.targetSSH)
        let local = try await bridge.start()
        let got = await talk(port: local, send: Data("x".utf8), want: 1, timeout: 2)
        #expect(got.isEmpty)
        bridge.stop(); server.stop(); echo.l.cancel()
    }
}
