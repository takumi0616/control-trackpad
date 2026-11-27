import Foundation
import Network
import Crypto

/// 近くの iPhone から Mac へ、網（Wi-Fi の親機・Tailscale）なしで直接つなぐ線（11/27 本人「完全なオフライン環境でも、
/// 端末や機器が全て近くにあれば、Apple のキーボード・SE2 のトラックパッド・17e の画面を機能させたい」）。
///
/// しくみ：Mac の受け手（ControlMac）が `_controlrelay._tcp` を Bonjour で出して待つ。`includePeerToPeer` なので、
/// 同じ Wi-Fi に居なくても、AirDrop と同じ端末どうしの Wi-Fi（AWDL）で見つかってつながる。
/// 線は TLS の合言葉方式（PSK・TLS_PSK_WITH_AES_128_GCM_SHA256）で包む。合言葉は ControlMac の QR の合言葉から HKDF で作る
/// （合言葉を知らない相手はつなげない）。最初の 1 バイトで行き先を選ぶ（'v'＝画面共有 5900・'s'＝ssh 22）。
/// Mac の中では 127.0.0.1 の画面共有・ssh へ流すだけ（画面共有のログイン〈Mac の利用者のパスワード〉はいつもどおり要る）。
///
/// iPhone の側は、手元の 127.0.0.1 に小さな受け口（`RelayBridge`）を開き、VNC と ssh をそこへつなぐ（VNC・ssh の作りは変えない）。
public enum RelayNet {
    public static let bonjourType = "_controlrelay._tcp"
    public static let targetVNC: UInt8 = 0x76   // "v"
    public static let targetSSH: UInt8 = 0x73   // "s"

    /// TLS（合言葉方式）＋ TCP。端末どうしの Wi-Fi も使う
    public static func parameters(psk: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: psk), salt: Data("control-relay".utf8),
                                         info: Data("ControlApp relay v1".utf8), outputByteCount: 32)
        let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let idData = Data("control-relay".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, keyData as __DispatchData, idData as __DispatchData)
        let suite: tls_ciphersuite_t? = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))
        if let suite { sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, suite) }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let p = NWParameters(tls: tls, tcp: tcp)
        p.includePeerToPeer = true
        return p
    }

    /// 名前の合う Mac の受け口を探す（見つからなければ nil）
    public static func find(name: String, timeout: TimeInterval = 3) async -> NWEndpoint? {
        let p = NWParameters()
        p.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: p)
        let once = Once<NWEndpoint?>()
        return await withCheckedContinuation { (c: CheckedContinuation<NWEndpoint?, Never>) in
            once.set { c.resume(returning: $0) }
            b.browseResultsChangedHandler = { results, _ in
                for r in results {
                    if case let .service(n, _, _, _) = r.endpoint, n == name { b.cancel(); once.fire(r.endpoint); return }
                }
            }
            b.stateUpdateHandler = { st in
                if case .failed = st { b.cancel(); once.fire(nil) }
            }
            b.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { b.cancel(); once.fire(nil) }
        }
    }

    /// 2 本の線の間でバイトを流す（どちらかが終われば両方閉じる）
    static func pipe(_ a: NWConnection, _ b: NWConnection, onEnd: (@Sendable () -> Void)? = nil) {
        let end = Once<Void>()
        end.set { _ in a.cancel(); b.cancel(); onEnd?() }
        pump(a, b) { end.fire(()) }
        pump(b, a) { end.fire(()) }
    }

    private static func pump(_ from: NWConnection, _ to: NWConnection, done: @escaping @Sendable () -> Void) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, complete, error in
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { e in
                    if e != nil || complete { done(); return }
                    pump(from, to, done: done)
                })
            } else if complete || error != nil {
                done()
            } else {
                pump(from, to, done: done)
            }
        }
    }
}

/// 1 回だけ呼ぶ（時間切れと見つかったのが重なっても 1 回）
public final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var f: ((T) -> Void)?
    public init() {}
    public func set(_ f: @escaping (T) -> Void) { lock.lock(); self.f = f; lock.unlock() }
    public func fire(_ v: T) {
        lock.lock(); let g = f; f = nil; lock.unlock()
        g?(v)
    }
}

/// Mac の側：合言葉つきの受け口。つながった線を 127.0.0.1 の画面共有・ssh へ流す
public final class RelayServer: @unchecked Sendable {
    public var onState: ((String) -> Void)?
    /// つながった・切れた（記録用。行き先 "vnc"／"ssh"）
    public var onLink: ((String) -> Void)?
    private let psk: Data
    private let name: String?
    private let targets: [UInt8: UInt16]
    private let targetHost: String
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "relay.server")
    private var live = 0

    /// name が nil なら Bonjour に出さない（試験用）
    public init(psk: Data, name: String?, targets: [UInt8: UInt16] = [RelayNet.targetVNC: 5900, RelayNet.targetSSH: 22], targetHost: String = "127.0.0.1") {
        self.psk = psk; self.name = name; self.targets = targets; self.targetHost = targetHost
    }

    public var port: UInt16? { listener?.port?.rawValue }

    /// 待ち始める（ready になるまで待つ）
    public func start(port: NWEndpoint.Port = .any) async throws {
        let l = try NWListener(using: RelayNet.parameters(psk: psk), on: port)
        if let name { l.service = NWListener.Service(name: name, type: RelayNet.bonjourType) }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener = l
        let once = Once<Error?>()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            once.set { e in if let e { c.resume(throwing: e) } else { c.resume() } }
            l.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready: self?.onState?("近くの iPhone から直接つなげます"); once.fire(nil)
                case .failed(let e): self?.onState?("直接の受け口を開けません：\(e)"); once.fire(e)
                case .waiting(let e): self?.onState?("直接の受け口を待っています：\(e)")
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    public func stop() { listener?.cancel(); listener = nil }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        // 最初の 1 バイト＝行き先。TLS の合言葉が違えば、ここまで来ない
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] d, _, _, _ in
            guard let self, let b = d?.first, let tp = self.targets[b], let port = NWEndpoint.Port(rawValue: tp) else { c.cancel(); return }
            let what = b == RelayNet.targetVNC ? "vnc" : "ssh"
            let t = NWConnection(host: NWEndpoint.Host(self.targetHost), port: port, using: .tcp)
            t.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready:
                    t.stateUpdateHandler = nil
                    guard let self else { return }
                    self.queue.async { self.live += 1; self.onLink?("open \(what) live=\(self.live)") }
                    RelayNet.pipe(c, t) { [weak self] in
                        guard let self else { return }
                        self.queue.async { self.live -= 1; self.onLink?("close \(what) live=\(self.live)") }
                    }
                case .failed, .waiting:
                    t.cancel(); c.cancel()
                    self?.onLink?("refused \(what)（Mac の中で受けていません）")
                default: break
                }
            }
            t.start(queue: self.queue)
        }
    }
}

/// iPhone の側：手元の 127.0.0.1 に受け口を開き、つながった線を Mac の受け口へ流す（VNC・ssh はここへつなぐ）
public final class RelayBridge: @unchecked Sendable {
    private let endpoint: NWEndpoint
    private let psk: Data
    private let target: UInt8
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "relay.bridge")

    public init(endpoint: NWEndpoint, psk: Data, target: UInt8) {
        self.endpoint = endpoint; self.psk = psk; self.target = target
    }

    /// 開いた手元の番号を返す
    public func start() async throws -> UInt16 {
        let p = NWParameters.tcp
        p.requiredInterfaceType = .loopback
        p.acceptLocalOnly = true
        let l = try NWListener(using: p, on: .any)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener = l
        let once = Once<Result<UInt16, Error>>()
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            once.set { c.resume(with: $0) }
            l.stateUpdateHandler = { st in
                switch st {
                case .ready: once.fire(l.port.map { .success($0.rawValue) } ?? .failure(NWError.posix(.EADDRNOTAVAIL)))
                case .failed(let e): once.fire(.failure(e))
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    public func stop() { listener?.cancel(); listener = nil }

    private func accept(_ local: NWConnection) {
        local.start(queue: queue)
        let remote = NWConnection(to: endpoint, using: RelayNet.parameters(psk: psk))
        remote.stateUpdateHandler = { [target] st in
            switch st {
            case .ready:
                remote.stateUpdateHandler = nil
                remote.send(content: Data([target]), completion: .contentProcessed { e in
                    if e != nil { local.cancel(); remote.cancel(); return }
                    RelayNet.pipe(local, remote)
                })
            case .failed, .cancelled:
                local.cancel()
            case .waiting:
                remote.cancel(); local.cancel()
            default: break
            }
        }
        remote.start(queue: queue)
    }
}
