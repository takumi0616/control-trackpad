import Foundation
import Network
import Crypto

/// 線の下の運び手（バイトを運ぶだけ）。Wi-Fi などの TCP（`NWTransport`）と Bluetooth LE（`BLETransport`）がある。
/// 暗号・合言葉の確かめ・区切りは上の `PeerConnection` が持つので、どの運び手でも同じ（11/27 本人「Bluetooth を作る」）
public enum PeerTransportState: Equatable { case ready, waiting(String), failed(String), closed }

public protocol PeerTransport: AnyObject {
    /// 状態・届いたバイト（どの糸から呼んでもよい。PeerConnection が自分の待ち行列へ移す）
    var stateHandler: ((PeerTransportState) -> Void)? { get set }
    var dataHandler: ((Data) -> Void)? { get set }
    /// 何で運んでいるか（記録・画面の表示用）。"wifi"・"ble"
    var kind: String { get }
    func start(queue: DispatchQueue)
    func send(_ d: Data)
    func cancel()
}

/// TCP（Network.framework）の運び手
public final class NWTransport: PeerTransport, @unchecked Sendable {
    private let conn: NWConnection
    public var stateHandler: ((PeerTransportState) -> Void)?
    public var dataHandler: ((Data) -> Void)?
    public let kind = "wifi"
    private var stopped = false

    public init(_ c: NWConnection) { conn = c }

    public func start(queue: DispatchQueue) {
        conn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready: self.stateHandler?(.ready); self.receiveLoop()
            case .failed(let e): self.stateHandler?(.failed("\(e)"))
            case .cancelled: self.stateHandler?(.closed)
            case .waiting(let e): self.stateHandler?(.waiting("\(e)"))   // 経路が無い間（失敗ではない）
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func receiveLoop() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty { self.dataHandler?(data) }
            if error != nil || isComplete { self.stateHandler?(.closed); return }
            self.receiveLoop()
        }
    }

    public func send(_ d: Data) { conn.send(content: d, completion: .contentProcessed { _ in }) }
    public func cancel() { stopped = true; conn.cancel() }
}

/// 端末どうしの暗号つきの接続 1 本（運び手は TCP か Bluetooth LE）。
public final class PeerConnection: @unchecked Sendable {
    /// waiting＝経路が無くて待っている（失敗ではない。経路が戻れば続く・画面に出して黙って待たない）
    public enum State: Equatable { case connecting, waiting(String), ready, failed(String), closed }

    private let transport: PeerTransport
    /// 使える鍵（つなぎに行く側は 1 つ。待つ側は登録した端末ぶん＋組を作る途中の一回きりの鍵。最初の暗号文が開けた鍵で決める）
    private let keys: () -> [PeerKey]
    private var theirNonce: Data?
    /// どの鍵でつながったか（待つ側。"pairing"＝組を作る途中の一回きりの鍵）
    public private(set) var keyID: String?
    /// 組を作る時に両方の画面に出す 6 桁（同じ線の両端でだけ同じになる）
    public private(set) var confirmCode: String?
    private let isInitiator: Bool
    private let queue: DispatchQueue
    private var session: SecureSession?
    private var reader = FrameReader()
    /// こちらの乱数は最初に決める（相手の印が、こちらの ready より先に届いても合わせられるように）
    private let myNonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    private var handshakeBuf = Data()
    private var closed = false

    public var onMessage: ((PeerMessage) -> Void)?
    public var onState: ((State) -> Void)?
    public let label: String
    /// 運び手の種類（"wifi"・"ble"）
    public var kind: String { transport.kind }

    public convenience init(transport: PeerTransport, psk: Data, isInitiator: Bool, label: String = "", queue: DispatchQueue = DispatchQueue(label: "peer.conn")) {
        self.init(transport: transport, keys: { [PeerKey(id: "", key: psk)] }, isInitiator: isInitiator, label: label, queue: queue)
    }

    /// 待つ側で鍵を何本も持つ時（Mac の受け手：登録した iPhone ごとの鍵）。keys は線が来るたびに読む
    public init(transport: PeerTransport, keys: @escaping () -> [PeerKey], isInitiator: Bool, label: String = "", queue: DispatchQueue = DispatchQueue(label: "peer.conn")) {
        self.transport = transport; self.keys = keys; self.isInitiator = isInitiator; self.label = label; self.queue = queue
    }

    public convenience init(connection: NWConnection, psk: Data, isInitiator: Bool, label: String = "", queue: DispatchQueue = DispatchQueue(label: "peer.conn")) {
        self.init(transport: NWTransport(connection), psk: psk, isInitiator: isInitiator, label: label, queue: queue)
    }

    public func start() {
        transport.stateHandler = { [weak self] st in
            self?.queue.async {
                guard let self, !self.closed else { return }
                switch st {
                // 最初に 4 バイトの印（CTL1）＋ 16 バイトの乱数を送る
                case .ready: self.transport.send(Data("CTL1".utf8) + self.myNonce)
                case .failed(let e): self.finish(.failed(e))
                case .closed: self.finish(.closed)
                case .waiting(let e): self.onState?(.waiting(e))
                }
            }
        }
        transport.dataHandler = { [weak self] d in
            self?.queue.async { guard let self, !self.closed else { return }; self.consume(d) }
        }
        onState?(.connecting)
        transport.start(queue: queue)
    }

    private func finish(_ s: State) {
        guard !closed else { return }
        closed = true
        onState?(s)
        transport.cancel()
    }

    public func cancel() { queue.async { self.finish(.closed) } }

    private func consume(_ d: Data) {
        var input = d
        // 相手の乱数がまだ：最初の 20 バイト（印＋乱数）を待つ。待つ側は、乱数の後も最初の暗号文が開けるまで session が無いので、
        // session ではなく乱数の有無で分ける（session で分けると、届いた暗号文を印と読み違えて切っていた・11/28 試験で見つけた）
        if theirNonce == nil {
            handshakeBuf.append(input)
            input = Data()
            guard handshakeBuf.count >= 20 else { return }
            guard handshakeBuf.prefix(4) == Data("CTL1".utf8) else { finish(.failed("相手が違います")); return }
            let nonce = handshakeBuf.subdata(in: handshakeBuf.startIndex + 4 ..< handshakeBuf.startIndex + 20)
            input = Data(handshakeBuf.dropFirst(20))
            handshakeBuf = Data()
            theirNonce = nonce
            if isInitiator {
                guard let k = keys().first else { finish(.failed("鍵がありません")); return }
                session = SecureSession(psk: k.key, initiatorNonce: myNonce, responderNonce: nonce, isInitiator: true)
                keyID = k.id
                confirmCode = SecureSession.confirmCode(psk: k.key, initiatorNonce: myNonce, responderNonce: nonce)
                // 最初の暗号文（hello）が開けるか＝合言葉が合っているか
                send(.hello(name: label, role: "pad", version: 1))
            }
            // 待つ側は、相手の最初の暗号文が開けた鍵で決めてから hello を返す（登録した端末ごとに鍵が違うため）
            established = false
        }
        guard theirNonce != nil else { return }
        reader.append(input)
        do {
            while let body = try reader.next() {
                if session == nil, let nonce = theirNonce {
                    var found = false
                    for k in keys() {
                        var s = SecureSession(psk: k.key, initiatorNonce: nonce, responderNonce: myNonce, isInitiator: false)
                        if let plain = try? s.open(body: body) {
                            session = s; keyID = k.id
                            confirmCode = SecureSession.confirmCode(psk: k.key, initiatorNonce: nonce, responderNonce: myNonce)
                            found = true
                            send(.hello(name: label, role: "screen", version: 1))
                            if !established { established = true; onState?(.ready) }
                            if let m = PeerCodec.decode(plain) { onMessage?(m) }
                            break
                        }
                    }
                    if !found { throw SecureChannelError.decryptFailed }
                    continue
                }
                let plain = try session!.open(body: body)
                if !established { established = true; onState?(.ready) }
                if let m = PeerCodec.decode(plain) { onMessage?(m) }
            }
        } catch {
            finish(.failed("合言葉が合いません（ペアリングをやり直してください）"))
        }
    }

    private var established = false

    public func send(_ m: PeerMessage) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.session != nil else { return }
            guard let frame = try? self.session!.seal(PeerCodec.encode(m)) else { return }
            self.transport.send(frame)
        }
    }
}

public enum PeerNet {
    public static let bonjourType = "_controlpad._tcp"
    public static let defaultPort: UInt16 = 47401

    public static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = true
        // Wi-Fi の中で、声の通話と同じ急ぎの扱いにする（指の動きは小さく、遅れが目立つ。11/27 本人「かくつき」）
        p.serviceClass = .interactiveVoice
        return p
    }

    /// この端末の IPv4（Wi-Fi・Tailscale など）。QR に入れて、相手が直接つなげるようにする。
    public static func localIPv4Addresses() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: host)
                if !s.hasPrefix("169.254.") { out.append(s) }
            }
        }
        return out
    }
}

/// 画面役が待ち受ける（Bonjour で見つけてもらい、固定の番号でも受ける）
public final class PeerListener: @unchecked Sendable {
    private var listener: NWListener?
    private let psk: Data
    private let name: String
    private let queue = DispatchQueue(label: "peer.listener")
    public var onConnection: ((PeerConnection) -> Void)?
    public var onState: ((String) -> Void)?
    public private(set) var port: UInt16 = PeerNet.defaultPort

    public init(psk: Data, name: String) { self.psk = psk; self.name = name }

    public func start() {
        stop()
        do {
            let l = try NWListener(using: PeerNet.parameters(), on: NWEndpoint.Port(rawValue: PeerNet.defaultPort)!)
            l.service = NWListener.Service(name: name, type: PeerNet.bonjourType)
            l.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready: self?.onState?("待っています")
                case .failed(let e): self?.onState?("待ち受けに失敗：\(e)")
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in
                guard let self else { return }
                let pc = PeerConnection(connection: c, psk: self.psk, isInitiator: false, label: self.name)
                self.onConnection?(pc)
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onState?("待ち受けを始められません：\(error)")
        }
    }

    public func stop() { listener?.cancel(); listener = nil }
}

/// トラックパッド役が相手を探す（Bonjour）
public final class PeerBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "peer.browser")
    public var onResults: (([(name: String, endpoint: NWEndpoint)]) -> Void)?

    public init() {}

    public func start() {
        stop()
        let b = NWBrowser(for: .bonjour(type: PeerNet.bonjourType, domain: nil), using: PeerNet.parameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let list: [(String, NWEndpoint)] = results.compactMap { r in
                if case let .service(name, _, _, _) = r.endpoint { return (name, r.endpoint) }
                return nil
            }
            self?.onResults?(list)
        }
        b.start(queue: queue)
        browser = b
    }

    public func stop() { browser?.cancel(); browser = nil }
}

public enum PeerDial {
    /// つなぎに行く（Bonjour の見つけた相手、または住所＋番号）。最初に ready（合言葉が合った）になった 1 本を返す。
    /// 全部が失敗・切れた時と、時間切れの時は nil。待っている（waiting）だけの線は、時間切れまで待つ。
    public static func connect(psk: Data, label: String, endpoints: [NWEndpoint], timeout: TimeInterval = 8) async -> PeerConnection? {
        guard !endpoints.isEmpty else { return nil }
        let race = DialRace(count: endpoints.count)
        return await withCheckedContinuation { cont in
            race.onDecide = { cont.resume(returning: $0) }
            let conns = endpoints.map { PeerConnection(connection: NWConnection(to: $0, using: PeerNet.parameters()), psk: psk, isInitiator: true, label: label) }
            race.conns = conns
            for pc in conns {
                pc.onState = { [weak pc] st in
                    guard let pc else { return }
                    switch st {
                    case .ready: race.won(pc)
                    case .failed, .closed: race.lost(pc)
                    case .connecting, .waiting: break
                    }
                }
            }
            conns.forEach { $0.start() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { race.timedOut() }
        }
    }
}

/// つなぎの競争の決め（最初に勝った 1 本・全部負けたら nil・時間切れで nil）。決めは 1 回だけ
final class DialRace: @unchecked Sendable {
    private let lock = NSLock()
    private var decided = false
    private var lostIDs = Set<ObjectIdentifier>()
    private let count: Int
    var conns: [PeerConnection] = []
    var onDecide: ((PeerConnection?) -> Void)?
    init(count: Int) { self.count = count }

    func won(_ pc: PeerConnection) { decide(pc) }
    func lost(_ pc: PeerConnection) {
        lock.lock()
        lostIDs.insert(ObjectIdentifier(pc))
        let all = lostIDs.count >= count
        lock.unlock()
        if all { decide(nil) }
    }
    func timedOut() { decide(nil) }

    private func decide(_ winner: PeerConnection?) {
        lock.lock()
        if decided { lock.unlock(); return }
        decided = true
        let others = conns.filter { $0 !== winner }
        let done = onDecide
        onDecide = nil
        lock.unlock()
        // 負けた線を閉じる（閉じた知らせが lost に来ても、もう決まっているので何もしない）
        others.forEach { $0.cancel() }
        done?(winner)
    }
}
