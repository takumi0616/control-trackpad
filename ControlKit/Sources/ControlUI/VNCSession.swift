#if os(iOS)
import SwiftUI
import UIKit
import RoyalVNCKit
import ControlCore

/// 画面共有（VNC）1 本。接続・框（フレームバッファ）・カーソル・入力の送り出し。
/// 見本（-CTL_MOCK_VNC 1）の時は相手につながず、作った絵を框にする（シミュレータの確かめ用・計画書 §5 段 3）
@MainActor
final class VNCSession: NSObject, ObservableObject {
    enum Phase: Equatable {
        case connecting
        case open
        case closed
        case failed(String)
    }

    @Published private(set) var phase: Phase = .connecting
    /// 框の大きさ（画素）。0 はまだ無い
    @Published private(set) var size: CGSize = .zero
    /// ポインタの位置（框の画素）。★@Published にしない：動くたびに SwiftUI の画面全体を作り直して、かくついた（11/27 本人「かくつき」）。
    /// 描く側（VNCCanvasView）は画面の書き換えごとに読みに来る
    private(set) var pointer: CGPoint = .zero
    /// パスワードを聞く（Keychain に無い時。本人が打つ）
    @Published var passwordPrompt: VNCAuthenticationType?
    /// 貼り付けの結果などの短い知らせ
    @Published var notice: String?
    /// つないだ Mac のトラックパッドの設定（11/27 本人「接続したmacの設定と全く一緒にしたい」）。
    /// つながったら ssh で 1 回読む。読めない時は前に読んだ物（接続先ごとに覚える）か、Mac の初期値
    @Published private(set) var trackpadProfile: TrackpadProfile

    let host: HostProfile
    let isMock: Bool
    let mapper = RemoteInputMapper()
    private weak var model: ControlModel?
    private var connection: VNCConnection?
    /// ホイールの段の待ち行列（まとめて送ると Mac の画面が段の数だけ一度に跳ぶ＝ガクガクするので、1/120 秒に 1 段ずつ均して送る）
    private var wheelQueue: [(wheel: VNCMouseWheel, x: UInt16, y: UInt16)] = []
    private var wheelTimer: Timer?
    private var framebuffer: VNCFramebuffer?
    private var mockImage: CGImage?
    private(set) var cursorImage: CGImage?
    private(set) var cursorHotspot: CGPoint = .zero
    /// 框が変わった印（描画側が見て、変わっていれば絵を取り直す）
    private(set) var generation = 0
    private var credentialCompletion: ((VNCCredential?) -> Void)?
    private var triedSavedPassword = false
    private var profileTask: Task<Void, Never>?
    /// 近くで直接つないでいる時の手元の受け口（網なし・P2PRelay.swift）。nil ならいつもの住所へ
    private var relayVNC: RelayBridge?
    private var relaySSH: RelayBridge?
    private(set) var relaySSHPort: UInt16?
    /// いまの道（画面の上に出す）
    @Published private(set) var route = ""
    private var connectTask: Task<Void, Never>?
    private var sshDial: (host: String, port: Int)? { relaySSHPort.map { ("127.0.0.1", Int($0)) } }

    init(host: HostProfile, model: ControlModel, mock: Bool = LaunchFlags.mockVNC) {
        self.host = host
        self.model = model
        self.isMock = mock
        self.trackpadProfile = Self.cachedProfile(for: host.id)
        super.init()
        mapper.settings.naturalScroll = trackpadProfile.naturalScroll
    }

    // MARK: - Mac のトラックパッドの設定

    private static func profileKey(_ id: UUID) -> String { "ctl_trackpad_\(id.uuidString)" }

    static func cachedProfile(for id: UUID) -> TrackpadProfile {
        guard let d = UserDefaults.standard.data(forKey: profileKey(id)),
              let p = try? JSONDecoder().decode(TrackpadProfile.self, from: d) else { return TrackpadProfile() }
        return p
    }

    private func setProfile(_ p: TrackpadProfile) {
        if let d = try? JSONEncoder().encode(p) { UserDefaults.standard.set(d, forKey: Self.profileKey(host.id)) }
        mapper.settings.naturalScroll = p.naturalScroll
        if p != trackpadProfile { trackpadProfile = p }
    }

    /// 画面共有がつながったら、同じ Mac の設定を ssh で読む（`defaults read` だけ。何も書かない）。
    /// ssh のパスワードか鍵があればそれで、無ければ画面共有で覚えたパスワード（ARD は Mac の利用者のパスワード）で入る。
    /// 読めなくても何も言わない（前の設定のまま動く）
    private func readMacProfile() {
        guard !isMock, profileTask == nil, let model else { return }
        var creds = model.credentials(for: host)
        if creds.privateKey == nil, (creds.password ?? "").isEmpty {
            guard let p = model.hosts.vncPassword(for: host), !p.isEmpty else { return }
            creds = SSHCredentials(username: host.effectiveVNCUsername, password: p)
        }
        let c = SSHConnection(host: host.address, port: host.sshPort, credentials: creds, knownHosts: model.knownHosts,
                              confirmHostKey: { [weak model] p in await model?.confirmHostKey(p) ?? false })
        c.dial = sshDial
        profileTask = Task { [weak self] in
            defer { c.close() }
            do {
                try await c.connect()
                let r = try await c.exec(TrackpadProfile.readCommand, timeout: 10)
                let text = String(decoding: r.stdout, as: UTF8.self)
                guard r.status == 0, text.contains("=") else { return }
                self?.setProfile(TrackpadProfile.parse(text))
            } catch {
                // 読めない時は黙って前の設定のまま
            }
        }
    }

    // MARK: - つなぐ・切る

    func connect() {
        disconnect(silently: true)
        phase = .connecting
        triedSavedPassword = false
        if isMock { startMock(); return }
        guard let port = UInt16(exactly: host.vncPort) else { phase = .failed("画面の番号が正しくありません"); return }
        // 近くで直接つなぐ組があれば、まず近くを 2.5 秒探す（網が無くても、AirDrop と同じ端末どうしの Wi-Fi で見つかる）。
        // 見つからなければ、いつもの住所（同じ網・Tailscale）へ
        if let pairing = model?.hosts.relayPairing(for: host), let key = pairing.relayKeyData ?? pairing.keyData {
            route = "近くの Mac を探しています…"
            connectTask = Task { [weak self] in
                let ep = await RelayNet.find(name: pairing.name, timeout: 2.5)
                guard let self, !Task.isCancelled else { return }
                if let ep {
                    let v = RelayBridge(endpoint: ep, psk: key, target: RelayNet.targetVNC)
                    let s = RelayBridge(endpoint: ep, psk: key, target: RelayNet.targetSSH)
                    if let vp = try? await v.start() {
                        guard !Task.isCancelled else { v.stop(); return }
                        self.relayVNC = v
                        if let sp = try? await s.start() { self.relaySSH = s; self.relaySSHPort = sp }
                        self.route = "近くで直接（網なし）"
                        Diag.log("vnc route relay")
                        self.open(hostname: "127.0.0.1", port: vp)
                        return
                    }
                }
                self.route = "網（\(self.host.address)）"
                Diag.log("vnc route address (relay not found)")
                self.open(hostname: self.host.address, port: port)
            }
            return
        }
        route = ""
        open(hostname: host.address, port: port)
    }

    private func open(hostname: String, port: UInt16) {
        let settings = VNCConnection.Settings(isDebugLoggingEnabled: false,
                                              hostname: hostname,
                                              port: port,
                                              isShared: true,
                                              isScalingEnabled: false,
                                              useDisplayLink: false,
                                              // ★.none だと RoyalVNCKit は指・キーを 1 つも送らない（11/27 B の試しで「Mac のポインタが動かない」の原因）。
                                              // iOS では RoyalVNCKit の画面の部品を使わないので、どの値でも送るだけになる
                                              inputMode: .forwardKeyboardShortcutsIfNotInUseLocally,
                                              isClipboardRedirectionEnabled: false,
                                              colorDepth: .depth24Bit,
                                              frameEncodings: VNCFrameEncodingType.defaultFrameEncodings)
        let c = VNCConnection(settings: settings)
        c.delegate = self
        connection = c
        c.connect()
    }

    func disconnect(silently: Bool = false) {
        wheelQueue = []; wheelTimer?.invalidate(); wheelTimer = nil
        if let c = connection {
            send(mapper.releaseAll())
            c.delegate = nil
            c.disconnect()
        }
        profileTask?.cancel(); profileTask = nil
        connectTask?.cancel(); connectTask = nil
        relayVNC?.stop(); relayVNC = nil
        relaySSH?.stop(); relaySSH = nil; relaySSHPort = nil
        connection = nil
        framebuffer = nil
        credentialCompletion?(nil); credentialCompletion = nil
        passwordPrompt = nil
        if !silently { phase = .closed }
    }

    /// 本人が打ったパスワードで続ける（nil ならやめる）。保存するかは本人が決める
    func answerPassword(_ password: String?, save: Bool) {
        guard let type = passwordPrompt else { return }
        passwordPrompt = nil
        guard let p = password, !p.isEmpty else { credentialCompletion?(nil); credentialCompletion = nil; return }
        if save { model?.hosts.upsert(host, vncPassword: p) }
        credentialCompletion?(credential(type: type, password: p)); credentialCompletion = nil
    }

    private func credential(type: VNCAuthenticationType, password: String) -> VNCCredential {
        type.requiresUsername
            ? VNCUsernamePasswordCredential(username: host.effectiveVNCUsername, password: password)
            : VNCPasswordCredential(password: password)
    }

    // MARK: - 絵

    /// 今の框の絵（描画側がこまごとに呼ぶ。変わっていなければ呼ばない）
    func currentImage() -> CGImage? {
        if isMock { return mockImage }
        return framebuffer?.cgImage
    }

    // MARK: - 入力

    /// 指の動きの知らせ（TrackpadEngine・トラックパッド役から）を送る
    func apply(_ messages: [PeerMessage]) {
        for m in messages { send(mapper.apply(m)) }
    }

    /// 画面を直接触った所へポインタを置く（框の画素）
    func pointAt(_ p: CGPoint) { send(mapper.moveTo(x: p.x, y: p.y)) }

    func send(_ events: [RemoteEvent]) {
        guard !events.isEmpty else { return }
        let p = mapper.pointer
        pointer = CGPoint(x: Double(p.x), y: Double(p.y))
        guard let c = connection else { return }
        for e in events {
            switch e {
            case .move(let x, let y): c.mouseMove(x: x, y: y)
            case .button(let b, let down, let x, let y):
                let btn: VNCMouseButton = b == 2 ? .right : (b == 3 ? .middle : .left)
                if down { c.mouseButtonDown(btn, x: x, y: y) } else { c.mouseButtonUp(btn, x: x, y: y) }
            case .wheel(let w, let steps, let x, let y):
                let wheel: VNCMouseWheel
                switch w { case .up: wheel = .up; case .down: wheel = .down; case .left: wheel = .left; case .right: wheel = .right }
                queueWheel(wheel, steps: steps, x: x, y: y)
            case .key(let k, let down):
                if down { c.keyDown(VNCKeyCode(k)) } else { c.keyUp(VNCKeyCode(k)) }
            case .paste(let s):
                Task { await self.pasteText(s) }
            }
        }
    }

    /// ホイールの段を待ち行列に足す。逆の向きが来たら、残っている前の向きは捨てる（指を戻した時に遅れて逆へ流れない）
    private func queueWheel(_ wheel: VNCMouseWheel, steps: UInt32, x: UInt16, y: UInt16) {
        let opposite: VNCMouseWheel
        switch wheel { case .up: opposite = .down; case .down: opposite = .up; case .left: opposite = .right; case .right: opposite = .left }
        wheelQueue.removeAll { $0.wheel == opposite }
        for _ in 0..<steps { wheelQueue.append((wheel, x, y)) }
        if wheelQueue.count > 90 { wheelQueue.removeFirst(wheelQueue.count - 90) }
        guard wheelTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drainWheel() }
        }
        RunLoop.main.add(t, forMode: .common)
        wheelTimer = t
        drainWheel()
    }

    /// 1/120 秒ごとに 1 段（溜まっていれば 2〜3 段）送る。
    /// RoyalVNCKit の mouseWheel は「押す」だけ送って「放す」を送らないので（何段送っても 1 段に数えられる・11/27 本人「スクロールが遅い」の原因）、
    /// 1 段ごとに今のボタンの状態（ホイールを放した）を送り直す
    private func drainWheel() {
        guard let c = connection, !wheelQueue.isEmpty else {
            wheelTimer?.invalidate(); wheelTimer = nil; wheelQueue = []
            return
        }
        let n = wheelQueue.count > 30 ? 3 : (wheelQueue.count > 10 ? 2 : 1)
        for _ in 0..<min(n, wheelQueue.count) {
            let w = wheelQueue.removeFirst()
            c.mouseWheel(w.wheel, x: w.x, y: w.y, steps: 1)
            c.mouseMove(x: w.x, y: w.y)
        }
    }

    /// 確定した字を送る（ASCII はキー・日本語などは貼り付け）
    func type(_ text: String) { apply([.text(text)]) }

    /// 日本語などを送る：相手が Mac で「ssh で貼り付け」が入っていれば、ssh で pbcopy してから ⌘V。
    /// そうでなければ VNC のクリップボード（Latin-1 の外は相手しだい）に入れて ⌘V
    func pasteText(_ s: String) async {
        if host.pasteViaSSH, let model {
            let c = model.makeConnection(for: host, dial: sshDial)
            do {
                try await c.connect()
                let r = try await c.exec("export LANG=en_US.UTF-8; pbcopy", stdin: Data(s.utf8))
                c.close()
                guard r.status == 0 else { notice = "貼り付けの準備に失敗しました（pbcopy）"; return }
            } catch {
                c.close()
                notice = "ssh につながらないので貼り付けられません：\((error as? LocalizedError)?.errorDescription ?? "\(error)")"
                return
            }
        } else {
            connection?.sendClipboardText(s)
        }
        send(mapper.apply(.combo(keysyms: KeyMap.Combo.paste)))
    }

    // MARK: - 見本

    private func startMock() {
        let w = 1440, h = 900
        mockImage = Self.makeMockImage(width: w, height: h)
        mapper.resize(width: w, height: h)
        size = CGSize(width: w, height: h)
        cursorImage = Self.makeMockCursor()
        cursorHotspot = CGPoint(x: 1, y: 1)
        generation += 1
        let p = mapper.pointer
        pointer = CGPoint(x: Double(p.x), y: Double(p.y))
        phase = .open
    }

    /// 中立な見本の画面（題名や人の物を含まない・色の帯と窓の形だけ）
    static func makeMockImage(width w: Int, height h: Int) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        let colors = [UIColor(red: 0.16, green: 0.25, blue: 0.45, alpha: 1).cgColor, UIColor(red: 0.42, green: 0.27, blue: 0.55, alpha: 1).cgColor]
        if let g = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
        }
        // 上の帯（メニューバーの形）
        ctx.setFillColor(UIColor(white: 1, alpha: 0.75).cgColor)
        ctx.fill(CGRect(x: 0, y: h - 28, width: w, height: 28))
        // 窓 2 つ
        for (i, r) in [CGRect(x: 120, y: 260, width: 620, height: 420), CGRect(x: 640, y: 160, width: 680, height: 460)].enumerated() {
            ctx.setFillColor(UIColor(white: i == 0 ? 0.93 : 0.98, alpha: 1).cgColor)
            let path = CGPath(roundedRect: r, cornerWidth: 12, cornerHeight: 12, transform: nil)
            ctx.addPath(path); ctx.fillPath()
            for (j, c) in [UIColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                ctx.setFillColor(c.cgColor)
                ctx.fillEllipse(in: CGRect(x: r.minX + 16 + CGFloat(j) * 22, y: r.maxY - 26, width: 13, height: 13))
            }
            ctx.setFillColor(UIColor(white: 0.8, alpha: 1).cgColor)
            for k in 0..<6 { ctx.fill(CGRect(x: r.minX + 30, y: r.maxY - 80 - CGFloat(k) * 44, width: r.width * (k % 2 == 0 ? 0.7 : 0.5), height: 14)) }
        }
        // 下のドック
        ctx.setFillColor(UIColor(white: 1, alpha: 0.35).cgColor)
        ctx.addPath(CGPath(roundedRect: CGRect(x: w / 2 - 300, y: 10, width: 600, height: 70), cornerWidth: 18, cornerHeight: 18, transform: nil))
        ctx.fillPath()
        for i in 0..<8 {
            ctx.setFillColor(UIColor(hue: CGFloat(i) / 8, saturation: 0.6, brightness: 0.9, alpha: 1).cgColor)
            ctx.addPath(CGPath(roundedRect: CGRect(x: CGFloat(w / 2 - 280 + i * 72), y: 18, width: 54, height: 54), cornerWidth: 12, cornerHeight: 12, transform: nil))
            ctx.fillPath()
        }
        return ctx.makeImage()
    }

    nonisolated static func makeMockCursor() -> CGImage? {
        let r = UIGraphicsImageRenderer(size: CGSize(width: 18, height: 26))
        let img = r.image { c in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 1, y: 1)); p.addLine(to: CGPoint(x: 1, y: 22)); p.addLine(to: CGPoint(x: 6.5, y: 17))
            p.addLine(to: CGPoint(x: 10, y: 25)); p.addLine(to: CGPoint(x: 13.5, y: 23.5)); p.addLine(to: CGPoint(x: 10, y: 16))
            p.addLine(to: CGPoint(x: 17, y: 16)); p.close()
            UIColor.black.setFill(); p.fill()
            UIColor.white.setStroke(); p.lineWidth = 1.2; p.stroke()
        }
        return img.cgImage
    }
}

// MARK: - RoyalVNCKit からの知らせ（裏の待ち行列から来る → 画面の糸へ移す）

extension VNCSession: VNCConnectionDelegate {
    nonisolated func connection(_ connection: VNCConnection, stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let message = connectionState.error.map { Self.describe($0) }
        Task { @MainActor in
            guard connection === self.connection else { return }
            switch status {
            case .connecting: self.phase = .connecting
            case .connected: self.phase = .open; self.model?.hosts.touch(self.host.id); self.readMacProfile()
            case .disconnecting: break
            case .disconnected:
                if let m = message { self.phase = .failed(m) } else if self.phase != .closed { self.phase = .closed }
                self.connection = nil; self.framebuffer = nil
            }
        }
    }

    nonisolated func connection(_ connection: VNCConnection, credentialFor authenticationType: VNCAuthenticationType,
                                completion: @escaping (VNCCredential?) -> Void) {
        Task { @MainActor in
            guard connection === self.connection else { completion(nil); return }
            // まず Keychain の保存（初回だけ）。断られて聞き直す時は本人に打ってもらう
            if !self.triedSavedPassword, let p = self.model?.hosts.vncPassword(for: self.host), !p.isEmpty {
                self.triedSavedPassword = true
                completion(self.credential(type: authenticationType, password: p))
                return
            }
            self.credentialCompletion?(nil)
            self.credentialCompletion = completion
            self.passwordPrompt = authenticationType
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in self.adopt(framebuffer, from: connection) }
    }

    nonisolated func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in self.adopt(framebuffer, from: connection) }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer,
                                x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        Task { @MainActor in
            guard connection === self.connection else { return }
            self.generation &+= 1
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        let img = cursor.isEmpty ? nil : cursor.cgImage.flatMap { FallbackCursor.isVisible($0) ? $0 : nil }
        let hot = cursor.cgHotspot
        Task { @MainActor in
            guard connection === self.connection else { return }
            self.cursorImage = img
            self.cursorHotspot = hot
            self.generation &+= 1
        }
    }

    private func adopt(_ fb: VNCFramebuffer, from c: VNCConnection) {
        guard c === connection else { return }
        framebuffer = fb
        mapper.resize(width: Int(fb.size.width), height: Int(fb.size.height))
        size = fb.cgSize
        let p = mapper.pointer
        pointer = CGPoint(x: Double(p.x), y: Double(p.y))
        generation &+= 1
    }

    nonisolated static func describe(_ e: Error) -> String {
        if let l = e as? LocalizedError, let d = l.errorDescription { return d }
        return "\(e)"
    }
}

/// 起動の時の印（DEBUG の確かめ用）
enum LaunchFlags {
    /// -CTL_MOCK_VNC 1：画面共有を見本の絵にする（シミュレータ・撮影用）。撮影の道具（tools/shot.sh）の -KN_MOCK 1 でも同じ
    static var mockVNC: Bool { UserDefaults.standard.bool(forKey: "CTL_MOCK_VNC") || UserDefaults.standard.bool(forKey: "KN_MOCK") }
    /// -KN_ROUTE <画面>：起動してすぐ開く画面（撮影用。見本の時だけ効く）。vnc・pc-screen・pad・keys・settings
    static var route: String { mockVNC ? (UserDefaults.standard.string(forKey: "KN_ROUTE") ?? "") : "" }
    static let mockHost = HostProfile(name: "見本の Mac", address: "example.invalid", username: "user", pasteViaSSH: false)
}
#endif
