#if os(iOS)
import SwiftUI
import UIKit
import QuartzCore
import ControlCore

/// 画面共有の絵を描き、指をトラックパッドとして扱う面（Screens の「トラックパッドの形」と同じ考え）。
/// 1 本指でなぞる＝ポインタ・軽く叩く＝クリック・止めて押し続ける＝押し込み・2 本指＝右クリックとスクロール・つまむ＝この iPhone の中で拡大・3 本指＝Mac の操作（4 本は何もしない。表は TrackpadEngine）。
/// 指の決まりは、つないだ Mac のトラックパッドの設定（VNCSession.trackpadProfile）に合わせる
final class VNCCanvasView: UIView {
    weak var session: VNCSession?
    private let imageLayer = CALayer()
    private let cursorLayer = CALayer()
    private var link: CADisplayLink?
    private var lastGeneration = -1
    private var engine = TrackpadEngine()
    private let tracker = TouchTracker(tag: "screen")
    private let jolts = JoltSensor(tag: "screen")
    /// この iPhone の中の拡大（1＝全体が入る）
    private(set) var zoom: CGFloat = 1
    /// 押したままの修飾キー（キーボードの）
    private var heldHardwareKeys: [Int: UInt32] = [:]
    private lazy var haptics = PadHaptics(view: self)
    /// いま指の決まりに入れている Mac の設定（変わったら入れ直す）
    private var appliedProfile: TrackpadProfile?
    /// 相手から来たポインタの絵を使っているか（false＝こちらの矢印）
    private var usingRemoteCursor = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        layer.addSublayer(imageLayer)
        cursorLayer.contentsGravity = .resize
        cursorLayer.zPosition = 10
        layer.addSublayer(cursorLayer)
        isAccessibilityElement = true
        accessibilityLabel = "相手の画面"
        accessibilityIdentifier = "vnc-canvas"
        let h = haptics   // クリック・押し込み・離す・3 本指の操作のたびに震える（本物のトラックパッドの手ごたえの代わり）
        engine.onFeedback = { f in h.play(f) }
        Diag.opened("screen")
        jolts.touching = { [weak self] in self?.tracker.isTouching ?? false }
        jolts.onJolt = { [weak self] g, t in
            guard let self else { return }
            let out = self.engine.jolt(g, time: t)
            if !out.isEmpty { self.forward(out) }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, link == nil {
            let l = CADisplayLink(target: self, selector: #selector(frameTick))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)   // ポインタを画面の書き換えごとに動かす（11/27 本人「かくつき」）
            l.add(to: .main, forMode: .common)
            link = l
            jolts.start()
        } else if window == nil {
            link?.invalidate(); link = nil
            jolts.stop()
        }
    }

    func applySettings() {
        let p = session?.trackpadProfile ?? TrackpadProfile()
        appliedProfile = p
        engine.apply(profile: p)
        ControlModel.Pref.applyLocal(to: &engine.settings, profile: p)
        haptics.silent = p.silentClicking
        session?.mapper.settings.naturalScroll = p.naturalScroll
    }

    // MARK: - 描く

    @objc private func frameTick() {
        guard let session else { return }
        if appliedProfile != session.trackpadProfile { applySettings() }
        if let t = tracker.refresh(in: self) { forward(engine.update(touches: t, time: CACurrentMediaTime())) }
        session.apply(engine.tick(time: CACurrentMediaTime()))
        if session.generation != lastGeneration {
            lastGeneration = session.generation
            CATransaction.begin(); CATransaction.setDisableActions(true)
            imageLayer.contents = session.currentImage()
            usingRemoteCursor = session.cursorImage != nil
            cursorLayer.contents = session.cursorImage ?? FallbackCursor.image
            CATransaction.commit()
        }
        place()
    }

    /// 框の絵を置く。拡大している時は、ポインタが見える所へ寄せる
    private func place() {
        guard let session, session.size.width > 0, bounds.width > 0 else { return }
        let fb = session.size
        let fit = min(bounds.width / fb.width, bounds.height / fb.height)
        let s = fit * zoom
        let w = fb.width * s, h = fb.height * s
        var ox = (bounds.width - w) / 2, oy = (bounds.height - h) / 2
        if w > bounds.width { ox = min(0, max(bounds.width - w, bounds.width / 2 - session.pointer.x * s)) }
        if h > bounds.height { oy = min(0, max(bounds.height - h, bounds.height / 2 - session.pointer.y * s)) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        imageLayer.frame = CGRect(x: ox, y: oy, width: w, height: h)
        cursorLayer.isHidden = false
        let px = ox + session.pointer.x * s, py = oy + session.pointer.y * s
        // 11/27 本人「17e の画面のマウスカーソルがデカくて使いづらい」：前は高さ 18pt（矢印は 22pt）まで広げていた。
        // いまは Mac の画面の上と同じ比（框の倍率のまま）で描き、点にならない下限だけ 10pt。設定の「ポインタの大きさ」を掛ける
        let user = CGFloat(UserDefaults.standard.object(forKey: ControlModel.Pref.cursorScale) as? Double ?? 1.0)
        if usingRemoteCursor, let c = session.cursorImage {
            let cw = CGFloat(c.width) * s, ch = CGFloat(c.height) * s
            let k = max(1, 10 / max(ch, 1)) * user
            cursorLayer.frame = CGRect(x: px - session.cursorHotspot.x * s * k, y: py - session.cursorHotspot.y * s * k,
                                       width: cw * k, height: ch * k)
        } else {
            // 相手からポインタの絵が来ない（または透明）：こちらの矢印を同じ大きさで描く（11/27 本人「17eの画面にマウスが映らない」）
            // Mac の矢印は高さ約 24pt。框が Retina（幅 2200 画素以上）なら 1pt＝2 画素
            let r: CGFloat = fb.width >= 2200 ? 2 : 1
            let hgt = max(10, 24 * r * s) * user
            let z = CGSize(width: hgt * FallbackCursor.size.width / FallbackCursor.size.height, height: hgt)
            cursorLayer.frame = CGRect(x: px - FallbackCursor.hotspot.x * z.width, y: py - FallbackCursor.hotspot.y * z.height,
                                       width: z.width, height: z.height)
        }
        CATransaction.commit()
    }

    // MARK: - 指

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { feed(event) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { feed(event) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { feed(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        tracker.reset()
        session?.apply(engine.cancel())
    }

    private func feed(_ event: UIEvent?) {
        forward(engine.update(touches: tracker.touches(event, in: self), time: CACurrentMediaTime()))
    }

    private func forward(_ out: [PeerMessage]) {
        diagButtons("screen", out)
        var forward: [PeerMessage] = []
        for m in out {
            if case .zoom(let f) = m {
                zoomBy(CGFloat(f))
            } else {
                forward.append(m)
            }
        }
        session?.apply(forward)
    }

    func resetZoom() { zoom = 1 }
    func zoomBy(_ f: CGFloat) { zoom = min(max(zoom * f, 1), 6) }

    // MARK: - キーボード（つないだキーボードの押し・離し）

    override var canBecomeFirstResponder: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key, let sym = keysym(k) else { rest.insert(p); continue }
            heldHardwareKeys[k.keyCode.rawValue] = sym
            session?.apply([.key(keysym: sym, down: true)])
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { release(presses, event) }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { release(presses, event) }

    private func release(_ presses: Set<UIPress>, _ event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key, let sym = heldHardwareKeys.removeValue(forKey: k.keyCode.rawValue) else { rest.insert(p); continue }
            session?.apply([.key(keysym: sym, down: false)])
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    private func keysym(_ k: UIKey) -> UInt32? {
        var m: KeyMap.Modifiers = []
        if k.modifierFlags.contains(.shift) { m.insert(.shift) }
        if k.modifierFlags.contains(.control) { m.insert(.control) }
        if k.modifierFlags.contains(.alternate) { m.insert(.option) }
        if k.modifierFlags.contains(.command) { m.insert(.command) }
        if k.modifierFlags.contains(.alphaShift) { m.insert(.capsLock) }
        return KeyMap.keysym(usage: k.keyCode.rawValue, characters: k.characters,
                             charactersIgnoringModifiers: k.charactersIgnoringModifiers, modifiers: m)
    }
}

struct VNCCanvas: UIViewRepresentable {
    let session: VNCSession
    let zoomResetToken: Int
    /// よそ（トラックパッド役）から来た拡大
    var zoomEvent = ZoomEvent()

    func makeUIView(context: Context) -> VNCCanvasView {
        let v = VNCCanvasView(frame: .zero)
        v.session = session
        v.applySettings()
        DispatchQueue.main.async { _ = v.becomeFirstResponder() }
        return v
    }

    func updateUIView(_ v: VNCCanvasView, context: Context) {
        v.session = session
        v.applySettings()
        if context.coordinator.lastToken != zoomResetToken {
            context.coordinator.lastToken = zoomResetToken
            v.resetZoom()
        }
        if context.coordinator.lastZoomToken != zoomEvent.token {
            context.coordinator.lastZoomToken = zoomEvent.token
            v.zoomBy(CGFloat(zoomEvent.factor))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var lastToken = 0; var lastZoomToken = 0 }
}

/// 画面共有の画面（上に名前と操作・真ん中に相手の画面・下に修飾キーの帯と文字の欄）
struct VNCScreen: View {
    @EnvironmentObject private var model: ControlModel
    @StateObject private var session: VNCSession
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sticky: Set<UInt32> = []
    @State private var zoomReset = 0
    @State private var passwordInput = ""
    @State private var savePassword = false
    @FocusState private var textFocused: Bool

    init(host: HostProfile, model: ControlModel) {
        _session = StateObject(wrappedValue: VNCSession(host: host, model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                VNCCanvas(session: session, zoomResetToken: zoomReset)
                    .ignoresSafeArea(edges: .horizontal)
                overlay
            }
            keyBar
        }
        .background(Color.black)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(session.host.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Section("Mac の操作") {
                        comboButton("Mission Control", "rectangle.3.group", KeyMap.Combo.missionControl)
                        comboButton("アプリの窓を並べる", "rectangle.grid.2x2", KeyMap.Combo.appExpose)
                        comboButton("左のデスクトップ", "arrow.left.square", KeyMap.Combo.desktopLeft)
                        comboButton("右のデスクトップ", "arrow.right.square", KeyMap.Combo.desktopRight)
                        comboButton("Spotlight", "magnifyingglass", KeyMap.Combo.spotlight)
                        comboButton("アプリの切り替え", "square.stack", KeyMap.Combo.appSwitcher)
                        comboButton("入力の切り替え（英・かな）", "globe", KeyMap.Combo.inputSource)
                    }
                    Button { zoomReset += 1 } label: { Label("全体を見る", systemImage: "arrow.down.right.and.arrow.up.left") }
                    Button { if let s = UIPasteboard.general.string { session.type(s) } } label: { Label("この iPhone の文を貼り付け", systemImage: "doc.on.clipboard") }
                    Button { session.connect() } label: { Label("つなぎ直す", systemImage: "arrow.clockwise") }
                    Button(role: .destructive) { session.disconnect(); dismiss() } label: { Label("切る", systemImage: "xmark") }
                } label: { Label("操作", systemImage: "ellipsis.circle") }
                .accessibilityIdentifier("vnc-menu")
            }
        }
        .onAppear { if session.phase == .connecting { session.connect() } }
        .onDisappear { session.disconnect() }
        .alert("画面共有のパスワード", isPresented: Binding(get: { session.passwordPrompt != nil },
                                                    set: { if !$0 { session.answerPassword(nil, save: false) } })) {
            SecureField("パスワード", text: $passwordInput)
            Button("この iPhone に覚えてつなぐ") { session.answerPassword(passwordInput, save: true); passwordInput = "" }
            Button("今回だけつなぐ") { session.answerPassword(passwordInput, save: false); passwordInput = "" }
            Button("やめる", role: .cancel) { session.answerPassword(nil, save: false); passwordInput = "" }
        } message: {
            Text(session.passwordPrompt?.requiresUsername == true
                 ? "\(session.host.effectiveVNCUsername) の Mac のパスワードを入れてください。覚える時は、この iPhone の Keychain だけに置きます。"
                 : "画面共有のパスワードを入れてください。")
        }
        .alert("お知らせ", isPresented: Binding(get: { session.notice != nil }, set: { if !$0 { session.notice = nil } })) {
            Button("閉じる", role: .cancel) { session.notice = nil }
        } message: { Text(session.notice ?? "") }
    }

    private func comboButton(_ title: String, _ icon: String, _ keys: [UInt32]) -> some View {
        Button { session.apply([.combo(keysyms: keys)]) } label: { Label(title, systemImage: icon) }
    }

    @ViewBuilder private var overlay: some View {
        switch session.phase {
        case .open: EmptyView()
        case .connecting:
            VStack(spacing: 12) { ProgressView().tint(.white); Text("つないでいます…").foregroundStyle(.white.opacity(0.85)) }
        case .closed:
            VStack(spacing: 12) {
                Text("切れました").foregroundStyle(.white.opacity(0.9))
                Button("つなぎ直す") { session.connect() }.buttonStyle(.borderedProminent)
            }
        case .failed(let m):
            VStack(spacing: 12) {
                Text(m).foregroundStyle(.white.opacity(0.9)).multilineTextAlignment(.center).padding(.horizontal)
                Button("つなぎ直す") { session.connect() }.buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    // MARK: - 下の帯

    private var keyBar: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    modKey("⌘", KeyMap.XK.Super_L)
                    modKey("⌥", KeyMap.XK.Alt_L)
                    modKey("⌃", KeyMap.XK.Control_L)
                    modKey("⇧", KeyMap.XK.Shift_L)
                    key("esc", KeyMap.XK.Escape)
                    key("tab", KeyMap.XK.Tab)
                    key("←", KeyMap.XK.Left); key("↑", KeyMap.XK.Up); key("↓", KeyMap.XK.Down); key("→", KeyMap.XK.Right)
                    key("⌫", KeyMap.XK.BackSpace)
                    key("⏎", KeyMap.XK.Return)
                    key("英数", KeyMap.XK.Eisu_toggle)
                    key("かな", KeyMap.XK.Kana_Shift)
                }
                .padding(.horizontal, 8)
            }
            HStack(spacing: 8) {
                TextField("文字を送る（日本語は確定してから）", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($textFocused)
                    .submitLabel(.send)
                    .onSubmit(sendText)
                    .accessibilityIdentifier("vnc-text")
                Button(action: sendText) { Image(systemName: "paperplane.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.isEmpty)
            }
            .padding(.horizontal, 8)
        }
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }

    private func sendText() {
        guard !text.isEmpty else { return }
        session.type(text)
        text = ""
        releaseSticky()
    }

    private func key(_ label: String, _ sym: UInt32) -> some View {
        Button {
            session.apply([.key(keysym: sym, down: true), .key(keysym: sym, down: false)])
            releaseSticky()
        } label: { Text(label).font(.system(.callout, design: .rounded)).frame(minWidth: 30) }
        .buttonStyle(.bordered)
        .tint(.white)
    }

    /// 修飾キーは押すと次のキーまで押したまま（もう一度押すと離す）
    private func modKey(_ label: String, _ sym: UInt32) -> some View {
        let on = sticky.contains(sym)
        return Button {
            if on { sticky.remove(sym); session.apply([.key(keysym: sym, down: false)]) }
            else { sticky.insert(sym); session.apply([.key(keysym: sym, down: true)]) }
        } label: { Text(label).font(.system(.callout, design: .rounded)).frame(minWidth: 30) }
        .buttonStyle(.bordered)
        .tint(on ? .accentColor : .white)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func releaseSticky() {
        guard !sticky.isEmpty else { return }
        session.apply(sticky.sorted().reversed().map { .key(keysym: $0, down: false) })
        sticky = []
    }
}
#endif
