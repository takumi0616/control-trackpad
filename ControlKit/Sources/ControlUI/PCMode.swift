#if os(iOS)
import SwiftUI
import UIKit
import AVFoundation
import Combine
import ControlCore

/// 小さなパソコン：17e を画面役・SE2 をトラックパッド役にする 2 台の使い方（計画書 §4・§9）
struct PCModeView: View {
    @EnvironmentObject private var model: ControlModel
    @State private var openScreen = LaunchFlags.route == "pc-screen"
    @State private var openPad = LaunchFlags.route == "pad"
    @State private var scanningMac = false
    @State private var registering: MacRegistration?
    @State private var scanError: String?
    @State private var history: [PairStore.SavedPeer] = []
    @State private var openPeer: String?
    @State private var forgetting: PairStore.SavedPeer?

    private var store: PairStore { PairStore(secrets: model.secrets) }

    var body: some View {
        List {
            if !history.isEmpty {
                Section {
                    ForEach(history) { e in
                        Button {
                            store.select(e.id)
                            openPeer = e.id
                        } label: {
                            HStack {
                                Image(systemName: e.registered ? "laptopcomputer" : "display").frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(e.name).foregroundStyle(.primary)
                                    Text(Self.when(e)).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                            }
                        }
                        .accessibilityIdentifier("pc-history-\(e.name)")
                        .swipeActions {
                            Button(role: .destructive) { forgetting = e } label: { Label("忘れる", systemImage: "trash") }
                        }
                    }
                } header: { Text("つないだことのある相手") } footer: {
                    Text("押すと、その相手にすぐつなぎます（Bluetooth から）。左へなぞると忘れます（この iPhone から鍵を消す。Mac の登録を消すのは Mac のメニューから）。")
                }
            }
            Section {
                Button { scanningMac = true } label: {
                    Label { VStack(alignment: .leading) { Text("Mac を登録する（QR を読む）"); Text("Mac の Control のメニュー →「iPhone を登録する」の QR を読み、両方に出る 6 桁を見比べる").font(.footnote).foregroundStyle(.secondary) } }
                    icon: { Image(systemName: "qrcode.viewfinder") }
                }
                .accessibilityIdentifier("pc-register-mac")
            } footer: {
                Text("トラックパッドやキーボードが急に効かなくなった時に備えて、先に登録しておきます。登録した後は、「トラックパッド役になる」を開くだけでつながります。")
            }
            Section {
                NavigationLink { ScreenRolePicker(hosts: model.hosts) } label: {
                    Label { VStack(alignment: .leading) { Text("画面役になる"); Text("相手の画面を大きく出す方（17e など）").font(.footnote).foregroundStyle(.secondary) } }
                    icon: { Image(systemName: "display") }
                }
                .accessibilityIdentifier("pc-screen-role")
                NavigationLink { PadRoleView(role: PadRole(store: PairStore(secrets: model.secrets))) } label: {
                    Label { VStack(alignment: .leading) { Text("トラックパッド役になる"); Text("指で動かし、キーボードをつなぐ方（SE2 など）").font(.footnote).foregroundStyle(.secondary) } }
                    icon: { Image(systemName: "rectangle.and.hand.point.up.left") }
                }
                .accessibilityIdentifier("pc-pad-role")
            } footer: {
                Text("はじめに画面役で QR を出し、トラックパッド役で読み取ります。2 台は同じ Wi-Fi（または Tailscale）につないでください。合言葉はそれぞれの Keychain だけに置きます。")
            }
        }
        .navigationTitle("小さなパソコン")
        .onAppear { history = store.history }
        .onChange(of: openPeer) { _, v in if v == nil { history = store.history } }
        .navigationDestination(item: $openPeer) { _ in PadRoleView(role: PadRole(store: PairStore(secrets: model.secrets))) }
        .confirmationDialog("「\(forgetting?.name ?? "")」を忘れますか？", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            Button("忘れる", role: .destructive) {
                if let e = forgetting { store.removeFromHistory(e.id) }
                forgetting = nil
                history = store.history
            }
        } message: { Text("もう一度つなぐ時は、Mac の QR を読んで登録し直します。") }
        .sheet(isPresented: $scanningMac) {
            QRScanSheet { text in
                scanningMac = false
                if let p = PairingPayload.decode(text), p.isOneTime {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { registering = MacRegistration(payload: p) }
                } else {
                    scanError = "この QR は Mac の登録の QR ではありません。Mac の Control のメニュー →「iPhone を登録する」で出してください"
                }
            }
        }
        .sheet(item: $registering) { reg in
            MacRegistrationSheet(reg: reg) { saved in
                store.savedPairing = saved
                history = store.history
            }
        }
        .alert("読み取れません", isPresented: Binding(get: { scanError != nil }, set: { if !$0 { scanError = nil } })) {
            Button("閉じる", role: .cancel) { scanError = nil }
        } message: { Text(scanError ?? "") }
        .navigationDestination(isPresented: $openScreen) { ScreenRoleView(host: LaunchFlags.mockHost, model: model) }
        .navigationDestination(isPresented: $openPad) { PadRoleView(role: PadRole(store: PairStore(secrets: model.secrets))) }
    }
}

extension PCModeView {
    static func when(_ e: PairStore.SavedPeer) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "ja_JP"); f.dateFormat = "M/d HH:mm"
        let kind = e.lastKind == "ble" ? "Bluetooth" : (e.lastKind == nil ? "" : "Wi-Fi")
        if let t = e.lastConnected { return "最後につないだ \(f.string(from: t))" + (kind.isEmpty ? "" : "・\(kind)") }
        return "まだつないでいません（足した \(f.string(from: e.added))）"
    }
}

/// 画面役：どの接続先の画面を出すか選ぶ
struct ScreenRolePicker: View {
    @EnvironmentObject private var model: ControlModel
    @ObservedObject var hosts: HostStore

    var body: some View {
        List {
            if LaunchFlags.mockVNC {
                NavigationLink { ScreenRoleView(host: LaunchFlags.mockHost, model: model) } label: {
                    Label("見本の画面", systemImage: "display")
                }
            }
            if hosts.hosts.isEmpty && !LaunchFlags.mockVNC {
                Text("先に「接続先」で Mac を足してください。").foregroundStyle(.secondary)
            }
            ForEach(hosts.hosts) { h in
                NavigationLink { ScreenRoleView(host: h, model: model) } label: {
                    VStack(alignment: .leading) { Text(h.displayName); Text("画面 \(h.vncPort)").font(.footnote).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle("どの画面を出すか")
    }
}

/// 画面役の画面：相手の画面を全面に出し、トラックパッド役からの知らせを流す。左上の印で QR と状態
struct ScreenRoleView: View {
    @StateObject private var session: VNCSession
    @StateObject private var role: ScreenRole
    @State private var showPairing = false
    @Environment(\.dismiss) private var dismiss

    init(host: HostProfile, model: ControlModel) {
        _session = StateObject(wrappedValue: VNCSession(host: host, model: model))
        _role = StateObject(wrappedValue: ScreenRole(store: PairStore(secrets: model.secrets)))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VNCCanvas(session: session, zoomResetToken: 0, zoomEvent: role.zoomEvent)
                .ignoresSafeArea()
            if !role.composing.isEmpty {
                Text(role.composing)
                    .font(.title3)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .accessibilityIdentifier("pc-composing")
            }
            if session.phase != .open {
                phaseOverlay.frame(maxHeight: .infinity)
            }
        }
        .overlay(alignment: .topLeading) {
            Button { showPairing = true } label: {
                Image(systemName: role.padConnected ? "rectangle.and.hand.point.up.left.fill" : "qrcode")
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(12)
            .accessibilityIdentifier("pc-pairing")
            .accessibilityLabel(role.padConnected ? "トラックパッド役とつながっています" : "QR を見せる")
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            session.connect()
            role.start(session: session)
            showPairing = !role.padConnected
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            role.stop()
            session.disconnect()
        }
        .sheet(isPresented: $showPairing) {
            PairingSheet(role: role, onLeave: { showPairing = false; dismiss() })
                .presentationDetents([.medium, .large])
        }
        .onChange(of: role.padConnected) { _, on in if on { showPairing = false } }
    }

    @ViewBuilder private var phaseOverlay: some View {
        switch session.phase {
        case .connecting: VStack(spacing: 12) {
            ProgressView().tint(.white); Text("つないでいます…").foregroundStyle(.white)
            if !session.route.isEmpty { Text(session.route).font(.footnote).foregroundStyle(.white.opacity(0.7)) }
        }
        case .closed, .failed:
            VStack(spacing: 12) {
                if case .failed(let m) = session.phase { Text(m).foregroundStyle(.white).multilineTextAlignment(.center) } else { Text("切れました").foregroundStyle(.white) }
                Button("つなぎ直す") { session.connect() }.buttonStyle(.borderedProminent)
            }
            .padding().background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
        case .open: EmptyView()
        }
    }
}

/// 画面役の QR と状態（QR は合言葉を含む。撮らせるのはトラックパッド役だけ）
struct PairingSheet: View {
    @ObservedObject var role: ScreenRole
    let onLeave: () -> Void
    @State private var confirmRenew = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(role.status).font(.callout).foregroundStyle(.secondary)
                if !role.bleStatus.isEmpty { Text(role.bleStatus).font(.footnote).foregroundStyle(.secondary) }
                if let img = QRImage.make(role.pairingText) {
                    Image(uiImage: img).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 260)
                        .accessibilityLabel("組にする QR")
                }
                Text("トラックパッド役の「QR を読む」で、この絵を写してください。一度読めば、次からは「つなぐ」だけです。")
                    .font(.footnote).multilineTextAlignment(.center).padding(.horizontal)
                Spacer(minLength: 0)
            }
            .padding(.top)
            .navigationTitle("組にする")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { confirmRenew = true } label: { Label("合言葉を作り直す", systemImage: "arrow.triangle.2.circlepath") }
                        Button(role: .destructive) { onLeave() } label: { Label("画面役をやめる", systemImage: "xmark") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .confirmationDialog("合言葉を作り直しますか？", isPresented: $confirmRenew, titleVisibility: .visible) {
                Button("作り直す", role: .destructive) { role.renewKey() }
            } message: { Text("前の QR を読んだトラックパッド役は、つながらなくなります（もう一度読めば直ります）。") }
        }
    }
}

// MARK: - トラックパッド役

struct PadRoleView: View {
    @StateObject private var role: PadRole
    @State private var scanning = false
    @State private var scanError: String?
    @State private var registering: MacRegistration?

    init(role: PadRole) { _role = StateObject(wrappedValue: role) }

    var body: some View {
        Group {
            if role.showsSurface {
                PadSurfaceScreen(role: role)
            } else {
                setup
            }
        }
        .onDisappear { role.disconnect() }
        // 11/27 本人「小さなパソコンにする時、はじめから Bluetooth 接続に」：組があれば、開いたらすぐ（Bluetooth から）つなぐ
        .onAppear { if role.hasPairing, role.phase == .idle { role.connect() } }
        .sheet(isPresented: $scanning) {
            QRScanSheet { text in
                scanning = false
                if let p = PairingPayload.decode(text), p.isOneTime {
                    // Mac の受け手の QR：Mac で「登録する」を押してもらい、この iPhone だけの鍵を受け取る
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { registering = MacRegistration(payload: p) }
                } else if let p = PairingPayload.decode(text) {
                    role.remember(p)
                    role.connect()
                } else {
                    scanError = "この QR は Control の組の QR ではありません"
                }
            }
        }
        .sheet(item: $registering) { reg in
            MacRegistrationSheet(reg: reg) { saved in
                role.remember(saved)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { role.connect() }
            }
        }
        .alert("読み取れません", isPresented: Binding(get: { scanError != nil }, set: { if !$0 { scanError = nil } })) {
            Button("閉じる", role: .cancel) { scanError = nil }
        } message: { Text(scanError ?? "") }
    }

    private var setup: some View {
        List {
            Section {
                switch role.phase {
                case .idle: Text(role.hasPairing ? "前に組にした画面役へつなげます" : "まだ画面役と組になっていません").foregroundStyle(.secondary)
                case .connecting: HStack { ProgressView(); Text("\(role.peerName) へ Bluetooth でつないでいます…") }
                case .failed(let m): Text(m).foregroundStyle(.red)
                case .connected, .reconnecting: EmptyView()
                }
            }
            Section {
                if role.hasPairing {
                    Button { role.connect() } label: { Label("つなぐ", systemImage: "link") }
                        .accessibilityIdentifier("pad-connect")
                }
                Button { scanning = true } label: { Label("画面役の QR を読む", systemImage: "qrcode.viewfinder") }
                    .accessibilityIdentifier("pad-scan")
                if role.hasPairing {
                    Button(role: .destructive) { role.forget() } label: { Label("組を忘れる", systemImage: "trash") }
                }
            }
        }
        .navigationTitle("トラックパッド役")
    }
}

/// トラックパッドの面（全面）。下に文字の欄と修飾キーの帯
struct PadSurfaceScreen: View {
    @ObservedObject var role: PadRole
    @State private var sticky: Set<UInt32> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if case .reconnecting(let why) = role.phase {
                    // 切れた間も面は出したまま（指は届かない）。向こうへ自分でつなぎ直す
                    Circle().fill(.orange).frame(width: 8, height: 8)
                    Text(why).font(.footnote).foregroundStyle(.orange).lineLimit(2)
                } else {
                    Circle().fill(.green).frame(width: 8, height: 8)
                    Image(systemName: role.linkKind == "ble" ? "dot.radiowaves.left.and.right" : "wifi")
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(role.linkKind == "ble" ? "Bluetooth でつながっています" : "Wi-Fi でつながっています")
                    Text(role.remote.map { "\(role.peerName)・\($0.status == "open" ? "画面が出ています" : "画面：\($0.status)")" } ?? role.peerName)
                        .font(.footnote).foregroundStyle(.secondary)
                    if role.peerCaps.contains(PeerCaps.timed) {
                        // Mac の受け手が時刻どおりに均して流している（効いているかを本人が見て分かるように）
                        Label("なめらか", systemImage: "waveform.path").font(.caption2).foregroundStyle(.teal)
                    }
                }
                Spacer()
                Menu {
                    combo("Mission Control", KeyMap.Combo.missionControl)
                    combo("Spotlight", KeyMap.Combo.spotlight)
                    combo("アプリの切り替え", KeyMap.Combo.appSwitcher)
                    combo("入力の切り替え（英・かな）", KeyMap.Combo.inputSource)
                    Button(role: .destructive) { role.disconnect() } label: { Label("切る", systemImage: "xmark") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            PadSurface(role: role)
                .background(Color(white: 0.12))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 8)
            PadKeyBar(role: role, sticky: $sticky)
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private func combo(_ t: String, _ k: [UInt32]) -> some View {
        Button(t) { role.send([.combo(keysyms: k)]) }
    }
}

struct PadKeyBar: View {
    @ObservedObject var role: PadRole
    @Binding var sticky: Set<UInt32>

    var body: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    mod("⌘", KeyMap.XK.Super_L); mod("⌥", KeyMap.XK.Alt_L); mod("⌃", KeyMap.XK.Control_L); mod("⇧", KeyMap.XK.Shift_L)
                    key("esc", KeyMap.XK.Escape); key("tab", KeyMap.XK.Tab)
                    key("←", KeyMap.XK.Left); key("↑", KeyMap.XK.Up); key("↓", KeyMap.XK.Down); key("→", KeyMap.XK.Right)
                }
                .padding(.horizontal, 8)
            }
            ComposeField(onCompose: { role.send([.composing($0)]) },
                         onCommit: { role.send([.text($0)]); releaseSticky() },
                         onKey: { k in role.send([.key(keysym: k, down: true), .key(keysym: k, down: false)]); releaseSticky() })
                .frame(height: 36)
                .padding(.horizontal, 8)
        }
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }

    private func key(_ l: String, _ k: UInt32) -> some View {
        Button { role.send([.key(keysym: k, down: true), .key(keysym: k, down: false)]); releaseSticky() } label: { Text(l).frame(minWidth: 30) }
            .buttonStyle(.bordered)
    }

    private func mod(_ l: String, _ k: UInt32) -> some View {
        let on = sticky.contains(k)
        return Button {
            if on { sticky.remove(k); role.send([.key(keysym: k, down: false)]) } else { sticky.insert(k); role.send([.key(keysym: k, down: true)]) }
        } label: { Text(l).frame(minWidth: 30) }
        .buttonStyle(.bordered).tint(on ? .accentColor : .primary)
    }

    private func releaseSticky() {
        guard !sticky.isEmpty else { return }
        role.send(sticky.sorted().reversed().map { .key(keysym: $0, down: false) })
        sticky = []
    }
}

/// 文字の欄（変換の途中は composing で画面役に見せ、確定したら text で送って欄を空にする）
struct ComposeField: UIViewRepresentable {
    let onCompose: (String) -> Void
    let onCommit: (String) -> Void
    let onKey: (UInt32) -> Void

    func makeUIView(context: Context) -> ComposeTextField {
        let f = ComposeTextField()
        f.borderStyle = .roundedRect
        f.placeholder = "ここで打つと相手に届きます"
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.spellCheckingType = .no
        f.smartQuotesType = .no
        f.smartDashesType = .no
        f.returnKeyType = .default
        f.accessibilityIdentifier = "pad-text"
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.delegate = context.coordinator
        f.onEmptyBackspace = { onKey(KeyMap.XK.BackSpace) }
        return f
    }

    func updateUIView(_ f: ComposeTextField, context: Context) {
        context.coordinator.parent = self
        f.onEmptyBackspace = { onKey(KeyMap.XK.BackSpace) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ComposeField
        init(_ p: ComposeField) { parent = p }

        @objc func changed(_ f: UITextField) {
            let all = f.text ?? ""
            if let r = f.markedTextRange {
                parent.onCompose(f.text(in: r) ?? "")
                return
            }
            parent.onCompose("")
            guard !all.isEmpty else { return }
            parent.onCommit(all)
            f.text = ""
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool {
            if f.markedTextRange == nil { parent.onKey(KeyMap.XK.Return) }
            return false
        }
    }
}

final class ComposeTextField: UITextField {
    var onEmptyBackspace: (() -> Void)?
    override func deleteBackward() {
        if (text ?? "").isEmpty && markedTextRange == nil { onEmptyBackspace?() }
        super.deleteBackward()
    }
}

/// 指の面：TrackpadEngine に流して、出た知らせを画面役へ送る。つないだキーボードの押し・離しも送る
struct PadSurface: UIViewRepresentable {
    let role: PadRole
    func makeUIView(context: Context) -> PadSurfaceView {
        let v = PadSurfaceView()
        v.sink = { [weak role] ms in role?.send(ms) }
        v.observe(role)
        return v
    }
    func updateUIView(_ v: PadSurfaceView, context: Context) {
        v.applySettings(profile: role.profile)
        v.setCaps(role.peerCaps)
    }
}

final class PadSurfaceView: UIView {
    var sink: (([PeerMessage]) -> Void)?
    private var engine = TrackpadEngine()
    private let tracker = TouchTracker(tag: "pad")
    private let jolts = JoltSensor(tag: "pad")
    private var link: CADisplayLink?
    private var held: [Int: UInt32] = [:]
    private lazy var haptics = PadHaptics(view: self)
    private var profile = TrackpadProfile()
    private var lastTouching: TimeInterval = -10

    /// 送る（触った記録にも残す）
    private func send(_ t: TimeInterval, _ out: [PeerMessage]) {
        TouchRecorder.shared.output(t, out)
        sink?(out)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityLabel = "トラックパッド"
        accessibilityIdentifier = "pad-surface"
        applySettings(profile: profile)
        // クリック・押し込み・離す・3 本指の操作のたびに震える（本人「実際のマウスパッドのように振動」）。
        // SE2・17e は押す力を測れないので、押し込みは「強く押して指の当たる面が広がった」で決める（TrackpadEngine）
        let h = haptics
        engine.onFeedback = { f in h.play(f); TouchRecorder.shared.feedback(CACurrentMediaTime(), f) }
        Diag.opened("pad")
        TouchRecorder.shared.refreshEnabled()
        tracker.record = TouchRecorder.shared.enabled
        TouchRecorder.shared.event(CACurrentMediaTime(), "open", "pad")
        // 一気に押し込んだ時の本体の揺れ → 押し込み・力を抜く
        jolts.touching = { [weak self] in self?.tracker.isTouching ?? false }
        jolts.onJolt = { [weak self] g, t in
            guard let self else { return }
            // 揺れは触っている間と、離して 0.5 秒まで全部残す（押し込みの強さを合わせるため）
            if self.tracker.isTouching { self.lastTouching = t }
            if t - self.lastTouching <= 0.5 { TouchRecorder.shared.jolt(t, g: g, z: self.jolts.lastZ) }
            let out = self.engine.jolt(g, time: t)
            if !out.isEmpty { diagButtons("pad", out); self.send(t, out) }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    /// 画面役から届いた Mac の設定（タップでクリック・3 本指など）と、この iPhone の速さの倍率を入れる
    /// 相手が時刻つきの動きを受けられる（Mac の受け手）。慣性も相手が出す
    private var timed = false
    private var subs: Set<AnyCancellable> = []
    /// 相手ができること・Mac の設定が後から届いても、ここで直に受ける（SwiftUI の updateUIView は、面の引数が同じだと呼ばれない
    /// ことがあり、つないだ直後に届く「時刻つきを受けられる」を取りこぼした。11/27 06:4x の Air の記録で時刻つきが 1 つも無かった）
    func observe(_ role: PadRole) {
        subs = []
        role.$peerCaps.receive(on: RunLoop.main).sink { [weak self] c in self?.setCaps(c) }.store(in: &subs)
        role.$profile.receive(on: RunLoop.main).sink { [weak self] p in self?.applySettings(profile: p) }.store(in: &subs)
    }
    private var gestures = false
    func setCaps(_ caps: Set<String>) {
        let on = caps.contains(PeerCaps.timed), g = caps.contains(PeerCaps.gesture)
        guard on != timed || g != gestures else { return }
        timed = on; gestures = g
        engine.settings.timedOutput = on
        engine.settings.gestureOutput = g
        Diag.log("pad timed output \(on ? "on" : "off") gestures \(g ? "on" : "off")")
        TouchRecorder.shared.event(CACurrentMediaTime(), "settings", "\(engine.settings)")
    }

    func applySettings(profile p: TrackpadProfile) {
        profile = p
        engine.apply(profile: p)
        ControlModel.Pref.applyLocal(to: &engine.settings, profile: p)
        engine.settings.timedOutput = timed
        engine.settings.gestureOutput = gestures
        haptics.silent = p.silentClicking
        TouchRecorder.shared.event(CACurrentMediaTime(), "settings", "\(engine.settings)")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)   // 慣性のスクロール・押し込みの見直しをなめらかに
            l.add(to: .main, forMode: .common)
            link = l
            jolts.start()
            DispatchQueue.main.async { _ = self.becomeFirstResponder() }
        } else if window == nil {
            link?.invalidate(); link = nil
            jolts.stop()
            send(CACurrentMediaTime(), engine.cancel())
            TouchRecorder.shared.event(CACurrentMediaTime(), "close", "pad")
        }
    }

    @objc private func tick() {
        var out: [PeerMessage] = []
        if let t = tracker.refresh(in: self) { out += engine.update(touches: t, time: CACurrentMediaTime()) }
        out += engine.tick(time: CACurrentMediaTime())
        if !out.isEmpty { diagButtons("pad", out); send(CACurrentMediaTime(), out) }
    }

    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { feed(e) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { feed(e) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { feed(e) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) {
        tracker.reset()
        TouchRecorder.shared.event(CACurrentMediaTime(), "cancelled", "touches")
        send(CACurrentMediaTime(), engine.cancel())
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        TouchRecorder.shared.event(CACurrentMediaTime(), "size", String(format: "%.1fx%.1f", bounds.width, bounds.height))
    }

    private func feed(_ e: UIEvent?) {
        // 指を取った時刻で、間の歩みも全部流す（速さの見積もりが揺れない・受けた側が時刻どおりに均せる）
        var out: [PeerMessage] = []
        var last = CACurrentMediaTime()
        for s in tracker.samples(e, in: self) { out += engine.update(touches: s.touches, time: s.time); last = s.time }
        if !out.isEmpty { diagButtons("pad", out); send(last, out) }
    }

    // つないだキーボード（文字の欄に入っていない時）
    override var canBecomeFirstResponder: Bool { true }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key, let s = Self.keysym(k) else { rest.insert(p); continue }
            held[k.keyCode.rawValue] = s
            send(CACurrentMediaTime(), [.key(keysym: s, down: true)])
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { up(presses, event) }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { up(presses, event) }
    private func up(_ presses: Set<UIPress>, _ event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key, let s = held.removeValue(forKey: k.keyCode.rawValue) else { rest.insert(p); continue }
            send(CACurrentMediaTime(), [.key(keysym: s, down: false)])
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    static func keysym(_ k: UIKey) -> UInt32? {
        var m: KeyMap.Modifiers = []
        if k.modifierFlags.contains(.shift) { m.insert(.shift) }
        if k.modifierFlags.contains(.control) { m.insert(.control) }
        if k.modifierFlags.contains(.alternate) { m.insert(.option) }
        if k.modifierFlags.contains(.command) { m.insert(.command) }
        return KeyMap.keysym(usage: k.keyCode.rawValue, characters: k.characters,
                             charactersIgnoringModifiers: k.charactersIgnoringModifiers, modifiers: m)
    }
}

// MARK: - QR の読み取り（カメラ。写した絵は残さない）

struct QRScanSheet: View {
    let onFound: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    /// nil＝許可の答えを待っている。カメラは許可が出てから始める（許可の前に始めると、黒いまま映らないことがある）
    @State private var allowed: Bool?

    var body: some View {
        NavigationStack {
            Group {
                switch allowed {
                case .some(true): QRScannerView(onFound: onFound).ignoresSafeArea()
                case .some(false):
                    ContentUnavailableView("カメラが使えません", systemImage: "camera",
                                           description: Text("設定 → Control → カメラ を入れてください。"))
                case .none: ProgressView("カメラの許可を待っています")
                }
            }
            .navigationTitle("画面役の QR を写す")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("やめる") { dismiss() } } }
        }
        .task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: allowed = true
            case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .video)
            default: allowed = false
            }
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let onFound: (String) -> Void
    func makeUIViewController(context: Context) -> QRScannerController { QRScannerController(onFound: onFound) }
    func updateUIViewController(_ c: QRScannerController, context: Context) {}
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let onFound: (String) -> Void
    private let captureSession = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private var done = false

    init(onFound: @escaping (String) -> Void) { self.onFound = onFound; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev),
              captureSession.canAddInput(input) else { return }
        captureSession.addInput(input)
        let out = AVCaptureMetadataOutput()
        guard captureSession.canAddOutput(out) else { return }
        captureSession.addOutput(out)
        out.setMetadataObjectsDelegate(self, queue: .main)
        out.metadataObjectTypes = [.qr]
        let p = AVCaptureVideoPreviewLayer(session: captureSession)
        p.videoGravity = .resizeAspectFill
        view.layer.addSublayer(p)
        preview = p
    }

    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview?.frame = view.bounds }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let s = captureSession
        DispatchQueue.global(qos: .userInitiated).async { if !s.isRunning { s.startRunning() } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let s = captureSession
        DispatchQueue.global(qos: .userInitiated).async { if s.isRunning { s.stopRunning() } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objs: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !done, let o = objs.first as? AVMetadataMachineReadableCodeObject, let s = o.stringValue else { return }
        done = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onFound(s)
    }
}
#endif
