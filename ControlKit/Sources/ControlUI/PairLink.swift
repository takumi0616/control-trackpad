#if os(iOS)
import SwiftUI
import UIKit
import Network
import CoreBluetooth
import CoreImage.CIFilterBuiltins
import ControlCore

/// 2 台の組（小さなパソコン）の合言葉と、つなぎの状態。
/// 合言葉（32 バイト）は Keychain だけに置く。画面役が作って QR で見せ、トラックパッド役が読む
@MainActor
final class PairStore {
    static let screenKeyAccount = "pair.screen.psk"        // 画面役の合言葉
    static let padPairingAccount = "pair.pad.payload"      // トラックパッド役が覚えた相手（QR の中身）

    let secrets: SecretStore
    init(secrets: SecretStore) { self.secrets = secrets }

    /// 画面役の合言葉（無ければ作る）
    func screenKey(renew: Bool = false) -> Data {
        if !renew, let s = secrets.getString(account: Self.screenKeyAccount), let d = Data(base64Encoded: s), d.count == 32 { return d }
        var d = Data(count: 32)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        if ok != errSecSuccess { d = Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
        secrets.setString(d.base64EncodedString(), account: Self.screenKeyAccount)
        return d
    }

    /// いま選んでいる相手（「トラックパッド役になる」で開くとつなぐ相手）。入れると履歴にも足す
    var savedPairing: PairingPayload? {
        get { secrets.getString(account: Self.padPairingAccount).flatMap(PairingPayload.decode) }
        set {
            if let p = newValue {
                secrets.setString(p.encoded(), account: Self.padPairingAccount)
                addToHistory(p)
            } else { secrets.delete(account: Self.padPairingAccount) }
        }
    }

    // MARK: つないだことのある相手（11/28 本人「これまでつなげたことあるのは履歴で出せて、そこからパッと繋げる」）

    static let padHistoryAccount = "pair.pad.history.v1"

    /// 履歴の 1 件。鍵を含むので、丸ごと Keychain に置く（画面には名前と日時だけ出す）
    struct SavedPeer: Codable, Identifiable, Equatable {
        /// 相手の Bluetooth の印（同じ Mac なら、登録し直しても同じ）
        var id: String
        var payload: String
        var added: Date
        var lastConnected: Date?
        var lastKind: String?
        var pairing: PairingPayload? { PairingPayload.decode(payload) }
        var name: String { pairing?.name ?? "（読めません）" }
        /// この iPhone だけの鍵で登録した相手か（前の版の QR で組んだ相手は false）
        var registered: Bool { pairing?.svc != nil }
    }

    static func peerID(_ p: PairingPayload) -> String? {
        if let s = p.svc { return s.uppercased() }
        return p.keyData.map { PeerBLE.serviceUUID(psk: $0).uuidString.uppercased() }
    }

    /// 新しい順（最後につないだ・足した時刻）
    var history: [SavedPeer] {
        var list = secrets.getString(account: Self.padHistoryAccount).flatMap { try? JSONDecoder().decode([SavedPeer].self, from: Data($0.utf8)) } ?? []
        // 前の版から：履歴が無くて、いまの相手だけある時は、それを 1 件目にする
        if list.isEmpty, let cur = secrets.getString(account: Self.padPairingAccount), let p = PairingPayload.decode(cur), let id = Self.peerID(p) {
            list = [SavedPeer(id: id, payload: cur, added: Date(), lastConnected: nil, lastKind: nil)]
            saveHistory(list)
        }
        return list.sorted { ($0.lastConnected ?? $0.added) > ($1.lastConnected ?? $1.added) }
    }

    private func saveHistory(_ list: [SavedPeer]) {
        if let d = try? JSONEncoder().encode(list), let s = String(data: d, encoding: .utf8) { secrets.setString(s, account: Self.padHistoryAccount) }
    }

    /// 同じ相手（同じ印）は 1 件にまとめ、新しい鍵で上書きする
    private func addToHistory(_ p: PairingPayload) {
        guard let id = Self.peerID(p) else { return }
        var list = history
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].payload = p.encoded()
        } else {
            list.append(SavedPeer(id: id, payload: p.encoded(), added: Date(), lastConnected: nil, lastKind: nil))
        }
        saveHistory(list)
    }

    /// 履歴から選ぶ（次に開いた時、この相手につなぐ）
    func select(_ id: String) {
        guard let e = history.first(where: { $0.id == id }) else { return }
        secrets.setString(e.payload, account: Self.padPairingAccount)
    }

    /// つながった時に、いまの相手の日時と線の種類を残す
    func noteConnected(kind: String) {
        guard let p = savedPairing, let id = Self.peerID(p) else { return }
        var list = history
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].lastConnected = Date(); list[i].lastKind = kind
        saveHistory(list)
    }

    /// 履歴から消す（鍵もこの iPhone から消える。いまの相手なら、いまの相手も外す）
    func removeFromHistory(_ id: String) {
        saveHistory(history.filter { $0.id != id })
        if let p = savedPairing, Self.peerID(p) == id { secrets.delete(account: Self.padPairingAccount) }
    }
}

/// 画面役：待ち受けて、来た知らせを画面共有へ流す
@MainActor
final class ScreenRole: ObservableObject {
    @Published private(set) var status = "まだ待っていません"
    /// Bluetooth の待ちの様子（Wi-Fi の待ちとは別に出す）
    @Published private(set) var bleStatus = ""
    /// いまの線の運び手（"wifi"・"ble"）
    @Published private(set) var linkKind = ""
    @Published private(set) var padConnected = false
    @Published private(set) var composing = ""
    @Published private(set) var pairingText = ""
    /// トラックパッド役から来た拡大（画面の面が受け取る。token が増えたら factor を掛ける）
    @Published private(set) var zoomEvent = ZoomEvent()

    private let store: PairStore
    private var listener: PeerListener?
    private var bleListener: BLEListener?
    /// いま使っている 1 本（トラックパッド役が「使う」と言った線）
    private var current: PeerConnection?
    /// つながったが、まだ「使う」と言われていない線。トラックパッド役は複数の道（Bonjour・Wi-Fi・Tailscale）で同時に来て、
    /// 勝った 1 本にだけ「使う」を送る。来た順に乗り換えると、使っている線を自分で閉じてしまう（11/27「接続が不安定」の原因）
    private var candidates: [PeerConnection] = []
    private weak var session: VNCSession?
    private var stateTimer: Timer?

    init(store: PairStore) { self.store = store }

    func start(session: VNCSession, renew: Bool = false) {
        Diag.opened("screen-role")
        self.session = session
        let key = store.screenKey(renew: renew)
        let name = "Control-" + ControlModel.deviceShortName()
        let l = PeerListener(psk: key, name: name)
        l.onState = { [weak self] s in Task { @MainActor in self?.status = s } }
        l.onConnection = { [weak self] pc in Task { @MainActor in self?.adopt(pc) } }
        listener?.stop()
        listener = l
        l.start()
        // Bluetooth でも待つ（トラックパッド役は Bluetooth を先に試し、だめなら Wi-Fi。11/27 本人「Bluetooth を作る」）
        let b = BLEListener(psk: key, name: name)
        b.onState = { [weak self] s in Task { @MainActor in self?.bleStatus = s } }
        b.onConnection = { [weak self] pc in Task { @MainActor in self?.adopt(pc) } }
        bleListener?.stop()
        bleListener = b
        b.start()
        pairingText = PairingPayload(name: name, key: key, addresses: PeerNet.localIPv4Addresses(), port: Int(PeerNet.defaultPort)).encoded()
        stateTimer?.invalidate()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sendState() }
        }
    }

    /// 合言葉を作り直して待ち受け直す（前の QR は使えなくなる）
    func renewKey() {
        guard let s = session else { return }
        stop()
        start(session: s, renew: true)
    }

    func stop() {
        stateTimer?.invalidate(); stateTimer = nil
        current?.cancel(); current = nil
        candidates.forEach { $0.cancel() }; candidates = []
        listener?.stop(); listener = nil
        bleListener?.stop(); bleListener = nil
        padConnected = false
        if let s = session { s.send(s.mapper.releaseAll()) }
    }

    private func adopt(_ pc: PeerConnection) {
        candidates.append(pc)
        pc.onMessage = { [weak self, weak pc] m in
            Task { @MainActor in
                guard let self, let pc else { return }
                self.receive(m, from: pc)
            }
        }
        pc.onState = { [weak self, weak pc] st in
            Task { @MainActor in
                guard let self, let pc else { return }
                guard pc === self.current else {
                    if case .failed = st { self.candidates.removeAll { $0 === pc } }
                    if case .closed = st { self.candidates.removeAll { $0 === pc } }
                    return
                }
                switch st {
                case .ready: break   // 「使う」が来た時に、つながったと出す
                case .failed(let m): self.padConnected = false; self.current = nil; self.status = "合言葉が合わないか、切れました（\(m)）"; self.releaseInputs()
                case .closed: self.padConnected = false; self.current = nil; self.status = "トラックパッド役が離れました（向こうがつなぎ直します）"; self.releaseInputs()
                case .waiting(let m): self.status = "経路を待っています（\(m)）"
                case .connecting: break
                }
            }
        }
        pc.start()
        // 「使う」と言われないまま 15 秒たった線は閉じる（負けた道の線）
        Task { @MainActor [weak self, weak pc] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, let pc, pc !== self.current, self.candidates.contains(where: { $0 === pc }) else { return }
            self.candidates.removeAll { $0 === pc }
            pc.cancel()
        }
    }

    private func receive(_ m: PeerMessage, from pc: PeerConnection) {
        if case .command(let c) = m, c == PeerCommand.use {
            if current !== pc {
                let old = current
                current = pc
                candidates.removeAll { $0 === pc }
                if old != nil { releaseInputs() }
                old?.cancel()
            }
            padConnected = true
            linkKind = pc.kind
            status = pc.kind == "ble" ? "トラックパッド役と Bluetooth でつながりました" : "トラックパッド役と Wi-Fi でつながりました"
            Diag.log("screen link use kind=\(pc.kind)")
            sendProfile(force: true)
            return
        }
        if case .ping(let id) = m { pc.send(.pong(id: id)); return }
        guard pc === current else { return }   // 使っていない線の指の知らせは捨てる
        handle(m)
    }

    private func releaseInputs() {
        guard let s = session else { return }
        s.send(s.mapper.releaseAll())
        composing = ""
    }

    private func handle(_ m: PeerMessage) {
        switch m {
        case .composing(let s): composing = s
        case .text: composing = ""; session?.apply([m])
        case .zoom(let f): zoomEvent = ZoomEvent(token: zoomEvent.token + 1, factor: f)
        case .hello, .pong, .state, .command, .ping: break
        default: session?.apply([m])
        }
    }

    /// トラックパッド役へ最後に送った Mac の設定
    private var lastSentProfile: TrackpadProfile?

    /// つないだ Mac のトラックパッドの設定を、トラックパッド役へ渡す（指の決まりを Mac と同じにするため）。
    /// 「使う」と言われた時と、ssh で読み終えて変わった時に送る
    private func sendProfile(force: Bool = false) {
        guard padConnected, let s = session, let c = current else { return }
        let p = s.trackpadProfile
        guard force || p != lastSentProfile else { return }
        lastSentProfile = p
        c.send(.command(p.command))
    }

    private func sendState() {
        sendProfile()
        guard padConnected, let s = session, let c = current else { return }
        let status: String
        switch s.phase {
        case .open: status = "open"
        case .connecting: status = "connecting"
        case .closed: status = "closed"
        case .failed: status = "failed"
        }
        c.send(.state(width: Int(s.size.width), height: Int(s.size.height), status: status,
                      x: Double(s.pointer.x), y: Double(s.pointer.y), scale: 1))
    }
}

/// 2 台の間の取り決めの言葉（`PeerMessage.command`）
enum PeerCommand {
    /// トラックパッド役が「この線を使う」と画面役に言う（勝った 1 本にだけ送る）
    static let use = "use"
}

/// トラックパッド役：画面役へつなぎ、指とキーの知らせを送る。切れたら、自分で止めるまでつなぎ直し続ける
@MainActor
final class PadRole: ObservableObject {
    enum Phase: Equatable { case idle, connecting, connected, reconnecting(String), failed(String) }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var remote: (status: String, width: Int, height: Int)? = nil
    @Published private(set) var peerName = ""
    /// Mac の受け手の備えの状態（"ax=1;login=1;ver=0.2.0"。Mac の時だけ）
    @Published private(set) var macStatus: [String: String] = [:]
    /// いまの線の運び手（"wifi"・"ble"）
    @Published private(set) var linkKind = ""
    /// 相手ができること（Mac の受け手は "timed1"＝時刻つきの動きを均して流し、慣性も出す）。17e の画面役は何も言わない
    @Published private(set) var peerCaps: Set<String> = []
    /// 画面役から届いた、つないだ Mac のトラックパッドの設定（前に届いた物を覚えておく）
    @Published private(set) var profile: TrackpadProfile = {
        guard let d = UserDefaults.standard.data(forKey: PadRole.profileKey),
              let p = try? JSONDecoder().decode(TrackpadProfile.self, from: d) else { return TrackpadProfile() }
        return p
    }()
    nonisolated static let profileKey = "ctl_pad_trackpad"

    let store: PairStore
    private var conn: PeerConnection?
    private var browser: PeerBrowser?
    private var bonjour: [NWEndpoint] = []
    private var pingTimer: Timer?
    private var pingID = 0
    /// 往復の時間を測る（送った時刻・測った値）。10 秒ごとに記録へまとめる
    private var pingSent: [Int: CFTimeInterval] = [:]
    private var useTicks = 0
    private var rtts: [Double] = []
    private var rttReported = CACurrentMediaTime()
    /// 本人が「つなぐ」を押してから、「切る」か画面を閉じるまで true（その間は切れてもつなぎ直す）
    private var wantConnected = false
    private var dialToken = 0
    private var retries = 0
    /// 一度でもつながった（その後に見つからない時は、あきらめずに探し続ける＝画面役を後から起こしてもつながる）
    private var everConnected = false
    /// 画面役から最後に何か届いた時刻（画面役は 1 秒ごとに状態を送る）
    private var lastHeard = Date()

    init(store: PairStore) { self.store = store }

    var hasPairing: Bool { store.savedPairing != nil }
    /// 指の面を出しておく間（つながっている・つなぎ直している）
    var showsSurface: Bool {
        switch phase { case .connected, .reconnecting: return true; default: return false }
    }

    func remember(_ p: PairingPayload) { store.savedPairing = p }
    func forget() {
        disconnect()
        if let p = store.savedPairing, let id = PairStore.peerID(p) { store.removeFromHistory(id) } else { store.savedPairing = nil }
    }

    func connect() {
        Diag.opened("pad-connect")
        wantConnected = true
        retries = 0
        dial()
    }

    private func dial() {
        guard let p = store.savedPairing, let key = p.keyData else { wantConnected = false; phase = .failed("先に画面役の QR を読んでください"); return }
        tearDown()
        if case .reconnecting = phase {} else { phase = .connecting }
        peerName = p.name
        dialToken += 1
        let token = dialToken
        // Bonjour で見つかった相手を少し待ってから、住所＋番号と一緒に競争させる
        let b = PeerBrowser()
        b.onResults = { [weak self] list in
            let eps = list.filter { $0.name == p.name }.map(\.endpoint)
            Task { @MainActor in self?.bonjour = eps }
        }
        browser = b
        b.start()
        Task {
            // Bluetooth を先に試す（設定で切れる）。Wi-Fi の省電力の眠りが無いので、指の知らせの遅れのばらつきが小さい見込み
            if UserDefaults.standard.object(forKey: ControlModel.Pref.preferBluetooth) as? Bool ?? true {
                let t0 = CACurrentMediaTime()
                // 11/27 本人「はじめから Bluetooth 接続に」：4 秒では、起こしたばかりの画面役の広告が見える前に Wi-Fi へ流れた。8 秒待つ
                let bpc = await PeerDial.connectBLE(psk: key, label: p.name, service: p.svc.map { CBUUID(string: $0) }, timeout: 8)
                Diag.log(String(format: "pad ble dial %@ in %.2fs", bpc == nil ? "failed" : "ok", CACurrentMediaTime() - t0))
                guard token == self.dialToken, self.wantConnected else { bpc?.cancel(); return }
                if let bpc { self.browser?.stop(); self.browser = nil; self.adopt(bpc); return }
            } else {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            guard token == self.dialToken, self.wantConnected else { return }
            var eps = self.bonjour
            for a in p.addresses {
                if let port = NWEndpoint.Port(rawValue: UInt16(clamping: p.port)) { eps.append(.hostPort(host: NWEndpoint.Host(a), port: port)) }
            }
            let pc = await PeerDial.connect(psk: key, label: p.name, endpoints: eps)
            guard token == self.dialToken, self.wantConnected else { pc?.cancel(); return }
            self.browser?.stop(); self.browser = nil
            guard let pc else {
                if case .reconnecting = self.phase { self.scheduleRetry("画面役が見つかりません") }
                else if self.everConnected { self.phase = .reconnecting("画面役が見つかりません"); self.scheduleRetry("画面役が見つかりません") }
                else { self.wantConnected = false; self.phase = .failed("画面役が見つかりません。画面役で QR を出しているか、Bluetooth が入か、同じ Wi-Fi（または Tailscale）か確かめてください。初めての時は「ローカルネットワーク」の許可の後に、もう一度「つなぐ」を押してください") }
                return
            }
            self.adopt(pc)
        }
    }

    private func adopt(_ pc: PeerConnection) {
        conn = pc
        linkKind = pc.kind
        peerCaps = []
        Diag.log("pad link adopt kind=\(pc.kind)")
        phase = .connected
        store.noteConnected(kind: pc.kind)
        everConnected = true
        retries = 0
        lastHeard = Date()
        pc.onMessage = { [weak self] m in
            Task { @MainActor in
                guard let self else { return }
                self.lastHeard = Date()
                if case .pong(let id) = m, let t = self.pingSent.removeValue(forKey: id) { self.noteRTT(CACurrentMediaTime() - t) }
                if case let .state(w, h, s, _, _, _) = m { self.remote = (s, w, h) }
                if case .command(let c) = m, let caps = PeerCaps.parse(c), caps != self.peerCaps {
                    self.peerCaps = caps
                    Diag.log("pad peer caps \(caps.sorted().joined(separator: ","))")
                }
                if case .command(let c) = m, c.hasPrefix(PairingCommand.statusPrefix) {
                    var d: [String: String] = [:]
                    for kv in c.dropFirst(PairingCommand.statusPrefix.count).split(separator: ";") {
                        let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
                        if p.count == 2 { d[p[0]] = p[1] }
                    }
                    self.macStatus = d
                }
                // 直接の線の鍵が作り直された（Mac で 1 台を取り消した時など）：覚えた組の中の鍵を新しくする
                if case .command(let c) = m, c.hasPrefix(PairingCommand.relayKeyPrefix),
                   let rk = Data(base64Encoded: String(c.dropFirst(PairingCommand.relayKeyPrefix.count))), rk.count == 32,
                   var saved = self.store.savedPairing, saved.relayKeyData != rk, saved.svc != nil {
                    saved = saved.with(relay: rk)
                    self.store.savedPairing = saved
                }
                if case .command(let c) = m, let p = TrackpadProfile.fromCommand(c), p != self.profile {
                    self.profile = p
                    if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: Self.profileKey) }
                }
            }
        }
        pc.onState = { [weak self, weak pc] st in
            Task { @MainActor in
                guard let self, let pc, pc === self.conn else { return }
                switch st {
                case .closed: self.lost("画面役との線が切れました")
                case .failed(let m): self.lost("切れました（\(m)）")
                case .waiting(let m): self.phase = .reconnecting("経路を待っています（\(m)）")
                default: break
                }
            }
        }
        pc.send(.hello(name: ControlModel.deviceShortName(), role: "pad", version: 2))
        pc.send(.command(PeerCommand.use))
        useTicks = 0
        if pc.kind != "ble" { scheduleBLEUpgrade() }
        pingTimer?.invalidate()
        // 0.2 秒ごとに小さな確かめを送る。往復の時間を測るのと、iPhone の Wi-Fi が省電力で眠って指の知らせを溜めるのを防ぐため
        // （眠った Wi-Fi は、次に起きるまで 0.1〜0.3 秒ほど届かない＝動き始めがかくつく。11/27 本人「かくつき」）
        pingTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let c = self.conn else { return }
                // 6 秒なにも届かなければ、線が死んでいると見てつなぎ直す（Wi-Fi の切り替わりなど）
                if Date().timeIntervalSince(self.lastHeard) > 6 { self.lost("画面役から返事がありません"); return }
                // 「使う」が届かなかった時の取り直し（11/27 15:12 の 3 回目のつなぎで、Air が「使う」を受けておらず、
                // なめらか・ズームが効かない古い形のまま動いた）。相手ができることが 1 秒来なければ、1 秒ごとに 5 回まで送り直す
                self.useTicks += 1
                if self.peerCaps.isEmpty, self.useTicks % 5 == 0, self.useTicks <= 25 {
                    Diag.log("pad resend use (no caps yet)")
                    c.send(.command(PeerCommand.use))
                }
                self.pingID += 1
                self.pingSent[self.pingID] = CACurrentMediaTime()
                if self.pingSent.count > 100 { self.pingSent = self.pingSent.filter { $0.key > self.pingID - 50 } }
                c.send(.ping(id: self.pingID))
            }
        }
    }

    /// Wi-Fi でつながった時、裏で Bluetooth を 8 秒ごとに試し、つながったら乗り換える
    /// （初めての許可の間に 4 秒を過ぎて Wi-Fi になった時など。11/27 05:1x の記録で SE が Wi-Fi のままだった）
    private func scheduleBLEUpgrade() {
        guard UserDefaults.standard.object(forKey: ControlModel.Pref.preferBluetooth) as? Bool ?? true else { return }
        let token = dialToken
        Task {
            // 回数の上限なし（Wi-Fi のままの間はずっと、8 秒ごとに Bluetooth を試す）
            while true {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard token == self.dialToken, self.wantConnected, let old = self.conn, old.kind != "ble",
                      let saved = self.store.savedPairing, let key = saved.keyData else { return }
                let bpc = await PeerDial.connectBLE(psk: key, label: self.peerName, service: saved.svc.map { CBUUID(string: $0) }, timeout: 6)
                Diag.log("pad ble upgrade \(bpc == nil ? "failed" : "ok")")
                guard let bpc else { continue }
                guard token == self.dialToken, self.wantConnected, self.conn === old else { bpc.cancel(); return }
                self.adopt(bpc)   // 「使う」を送る＝画面役が乗り換える
                old.cancel()
                return
            }
        }
    }

    private func lost(_ why: String) {
        tearDown()
        if wantConnected { phase = .reconnecting(why); scheduleRetry(why) } else { phase = .failed(why) }
    }

    private func noteRTT(_ v: Double) {
        rtts.append(v * 1000)
        let now = CACurrentMediaTime()
        guard now - rttReported >= 10, !rtts.isEmpty else { return }
        let r = rtts.sorted()
        func q(_ f: Double) -> Double { r[min(r.count - 1, Int(Double(r.count) * f))] }
        Diag.log(String(format: "link rtt kind=\(linkKind) n=%d min=%.0f med=%.0f p90=%.0f max=%.0f ms", r.count, r.first!, q(0.5), q(0.9), r.last!))
        rtts = []; rttReported = now
    }

    private func scheduleRetry(_ why: String) {
        retries += 1
        phase = .reconnecting("\(why)・つなぎ直しています（\(retries) 回目）")
        let delay = min(5.0, 0.5 * Double(retries))
        let token = dialToken
        Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard self.wantConnected, token == self.dialToken else { return }
            self.dial()
        }
    }

    func send(_ ms: [PeerMessage]) {
        guard let c = conn else { return }
        for m in ms { c.send(m) }
    }

    private func tearDown() {
        pingTimer?.invalidate(); pingTimer = nil
        browser?.stop(); browser = nil
        let c = conn
        conn = nil
        c?.cancel()
        remote = nil
    }

    /// 本人が切る・画面を閉じる（つなぎ直さない）
    func disconnect() {
        wantConnected = false
        dialToken += 1
        tearDown()
        phase = .idle
    }
}

struct ZoomEvent: Equatable { var token = 0; var factor = 1.0 }

/// QR の絵（中身は合言葉を含むので、画面役の画面にだけ出す・保存しない）
enum QRImage {
    static func make(_ text: String, size: CGFloat = 280) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage else { return nil }
        let scale = size / out.extent.width
        let scaled = out.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
#endif
