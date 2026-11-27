#if os(macOS)
import AppKit
import ApplicationServices
import CoreImage
import QuartzCore
import ControlCore
import Network

/// Mac の受け手。SE2（トラックパッド役）を Bluetooth で直接つなぎ、指とキーの知らせをこの Mac の入力にする。
/// 17e の画面役と同じ取り決め（合言葉の QR・暗号の枠・「使う」・ping・1 秒ごとの状態・Mac のトラックパッドの設定）で話すので、SE2 の側は変えずに使える。
/// 11/27 本人「SE2 を直接 MacBook に Bluetooth で繋いでトラックパッドの代わりに」
@MainActor
final class Receiver {
    var onChange: (() -> Void)?
    private(set) var status = "まだ待っていません"
    private(set) var bleStatus = ""
    /// 近くの iPhone（17e の画面役）から直接つなぐ受け口の状態（網なしでも。P2PRelay.swift）
    private(set) var relayStatus = ""
    private var relay: RelayServer?
    private(set) var connected = false

    let injector = Injector()
    private var exposeStarted = false
    private let secrets = KeychainSecretStore(service: "net.personalcast.control.mac")
    private static let keyAccount = "pair.screen.psk"
    let name = "Control-Mac"
    private var ble: BLEListener?
    private var current: PeerConnection?
    private var candidates: [PeerConnection] = []
    private var stateTimer: Timer?
    private var profile = TrackpadProfile()
    private var lastSentProfile: TrackpadProfile?
    private var profileReadAt = Date.distantPast

    // ---- 時刻つきの動きを均して流す（11/27 本人「本物のトラックパッドのようななめらかさ」）
    private let motion = MotionPlayback()
    private let scroll: MotionPlayback = {
        var c = MotionPlayback.Config()
        c.predict = 0.015
        return MotionPlayback(config: c)
    }()
    private var momentum = ScrollMomentum()
    private var momentumFresh = false
    private var scrollActive = false
    private var pendingEnd: (t: Double, vx: Double, vy: Double)?
    // ---- 2 本指の操作（拡大・回転）も、届いた時刻どおりに均して流す（先へは出さない＝止めた所で行き過ぎない）
    private let gesture: MotionPlayback = {
        var c = MotionPlayback.Config()
        c.predict = 0
        return MotionPlayback(config: c)
    }()
    private var magActive = false
    private var rotActive = false
    private var gestureEnd: [Int: (t: Double, phase: Int)] = [:]
    private var lastFrame = CACurrentMediaTime()
    private var frames: FrameDriver?
    let trace = TraceLog()

    func key(renew: Bool = false) -> Data {
        if !renew, let s = secrets.getString(account: Self.keyAccount), let d = Data(base64Encoded: s), d.count == 32 { return d }
        var d = Data(count: 32)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "乱数を作れません")
        secrets.setString(d.base64EncodedString(), account: Self.keyAccount)
        return d
    }

    /// SE2 が読む QR の中身（合言葉を含む。画面にだけ出す・保存しない）
    var pairingText: String { PairingPayload(name: name, key: key(), addresses: [], port: Int(PeerNet.defaultPort)).encoded() }

    func start(renew: Bool = false) {
        stop()
        let b = BLEListener(psk: key(renew: renew), name: name)
        b.onState = { [weak self] s in Task { @MainActor in self?.bleStatus = s; self?.onChange?() } }
        b.onConnection = { [weak self] pc in Task { @MainActor in self?.adopt(pc) } }
        ble = b
        b.start()
        let r = RelayServer(psk: key(), name: name)
        r.onState = { [weak self] s in Task { @MainActor in self?.relayStatus = s; self?.onChange?() } }
        r.onLink = { [weak self] s in Task { @MainActor in self?.trace.note("relay \(s)") } }
        relay = r
        Task { do { try await r.start() } catch { self.relayStatus = "直接の受け口を開けません：\(error)"; self.onChange?() } }
        status = "SE2 を待っています"
        readProfile()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        frames = FrameDriver { [weak self] in self?.frame() }
        frames?.onAttach = { [weak self] id, n in self?.trace.note("frames attach display=\(id) screens=\(n)") }
        if !exposeStarted {
            exposeStarted = true
            injector.expose.log = { [weak self] s in self?.trace.note(s) }
            injector.expose.start()
        }
        onChange?()
    }

    func stop() {
        stateTimer?.invalidate(); stateTimer = nil
        frames?.stop(); frames = nil
        endScrollNow()
        current?.cancel(); current = nil
        candidates.forEach { $0.cancel() }; candidates = []
        ble?.stop(); ble = nil
        relay?.stop(); relay = nil
        connected = false
        injector.releaseAll()
    }

    private func adopt(_ pc: PeerConnection) {
        candidates.append(pc)
        trace.note("new link kind=\(pc.kind)")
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
                case .failed(let m): self.lost("合言葉が合わないか、切れました（\(m)）")
                case .closed: self.lost("SE2 が離れました（SE2 がつなぎ直します）")
                default: break
                }
            }
        }
        pc.start()
        Task { @MainActor [weak self, weak pc] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, let pc, pc !== self.current, self.candidates.contains(where: { $0 === pc }) else { return }
            self.candidates.removeAll { $0 === pc }
            pc.cancel()
        }
    }

    private func lost(_ why: String) {
        trace.note("lost \(why)")
        connected = false; current = nil; status = why
        endScrollNow()
        injector.releaseAll()
        onChange?()
    }

    private func receive(_ m: PeerMessage, from pc: PeerConnection) {
        if case .command(let c) = m, c == "use" {
            if current !== pc {
                let old = current
                current = pc
                candidates.removeAll { $0 === pc }
                if old != nil { injector.releaseAll() }
                old?.cancel()
            }
            connected = true
            status = pc.kind == "ble" ? "SE2 と Bluetooth でつながっています" : "SE2 とつながっています（\(pc.kind)）"
            pc.send(.command(PeerCaps.command([PeerCaps.timed, PeerCaps.gesture])))
            trace.note("use kind=\(pc.kind)")
            sendProfile(force: true)
            onChange?()
            return
        }
        if case .ping(let id) = m { pc.send(.pong(id: id)); return }
        guard pc === current else { return }
        let now = CACurrentMediaTime()
        switch m {
        case .moveT(let dx, let dy, let t):
            motion.push(dx: dx, dy: dy, t: t, arrival: now)
            trace.move(t: t, arrival: now, dx: dx, dy: dy)
        case .scrollT(let dx, let dy, let t, let phase):
            trace.scroll(t: t, arrival: now, dx: dx, dy: dy, phase: phase)
            switch phase {
            case ScrollPhase.began, ScrollPhase.changed:
                if momentum.active { stopMomentum() }
                scroll.push(dx: dx, dy: dy, t: t, arrival: now)
            case ScrollPhase.ended: pendingEnd = (t, dx, dy)
            case ScrollPhase.cancelled: pendingEnd = (t, 0, 0)
            case ScrollPhase.touched: if momentum.active { stopMomentum() }
            default: break
            }
        case .gestureT(let kind, let value, let t, let phase):
            trace.gesture(kind: kind, t: t, arrival: now, value: value, phase: phase)
            if kind == GestureKind.smartZoom { injector.gesture(kind: kind, value: 0, phase: 0); return }
            switch phase {
            case ScrollPhase.began:
                if momentum.active { stopMomentum() }
                closeGesture(kind)   // 前のが閉じていなければ閉じる
                gestureEnd[kind] = nil
                injector.gesture(kind: kind, value: 0, phase: ScrollPhase.began)
                if kind == GestureKind.magnify { magActive = true } else { rotActive = true }
            case ScrollPhase.changed:
                gesture.push(dx: kind == GestureKind.magnify ? value : 0, dy: kind == GestureKind.rotate ? value : 0, t: t, arrival: now)
            case ScrollPhase.ended, ScrollPhase.cancelled:
                gestureEnd[kind] = (t, phase)
            default: break
            }
        case .button:
            // 押す・放す前に、まだ流していない動きを全部出す（押す・放す位置を指の位置に揃える）
            let f = motion.flush()
            if f.dx != 0 || f.dy != 0 { injector.move(dx: f.dx, dy: f.dy) }
            trace.button(arrival: now, flushed: hypot(f.dx, f.dy), m: m)
            injector.apply(m)
        default:
            injector.apply(m)
        }
    }

    /// 画面の書き換えごと：届いた動きを時刻どおりに流し、慣性を進める
    private func frame() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrame, 0), 0.05)
        lastFrame = now
        let m = motion.pull(now: now)
        if m.dx != 0 || m.dy != 0 { injector.move(dx: m.dx, dy: m.dy) }
        let s = scroll.pull(now: now)
        if s.dx != 0 || s.dy != 0 {
            injector.scrollEvent(dx: s.dx, dy: s.dy, phase: scrollActive ? ScrollPhase.changed : ScrollPhase.began, momentum: 0)
            scrollActive = true
        }
        if let e = pendingEnd, scroll.isDrained, (scroll.playTime.map { $0 >= e.t } ?? true) {
            pendingEnd = nil
            if scrollActive {
                injector.scrollEvent(dx: 0, dy: 0, phase: ScrollPhase.ended, momentum: 0)
                scrollActive = false
                if profile.momentumScroll, e.vx != 0 || e.vy != 0 {
                    momentum.start(vx: e.vx, vy: e.vy)
                    momentumFresh = momentum.active
                }
            }
        }
        let g = gesture.pull(now: now)
        if g.dx != 0, magActive { injector.gesture(kind: GestureKind.magnify, value: g.dx, phase: ScrollPhase.changed) }
        if g.dy != 0, rotActive { injector.gesture(kind: GestureKind.rotate, value: g.dy, phase: ScrollPhase.changed) }
        for (kind, e) in gestureEnd where gesture.isDrained || (gesture.playTime.map { $0 >= e.t } ?? true) {
            gestureEnd[kind] = nil
            closeGesture(kind, phase: e.phase)
        }
        if momentum.active {
            let d = momentum.step(dt: dt)
            injector.scrollEvent(dx: d.dx, dy: d.dy, phase: 0, momentum: momentumFresh ? 1 : 2)
            momentumFresh = false
            if !momentum.active { injector.scrollEvent(dx: 0, dy: 0, phase: 0, momentum: 3) }
        }
        trace.frame(now: now, moved: m.dx != 0 || m.dy != 0, motion: motion, scroll: scroll)
    }

    private func closeGesture(_ kind: Int, phase: Int = ScrollPhase.ended) {
        if kind == GestureKind.magnify, magActive { injector.gesture(kind: kind, value: 0, phase: phase); magActive = false }
        if kind == GestureKind.rotate, rotActive { injector.gesture(kind: kind, value: 0, phase: phase); rotActive = false }
    }

    private func stopMomentum() {
        guard momentum.active else { return }
        momentum.stop()
        injector.scrollEvent(dx: 0, dy: 0, phase: 0, momentum: 3)
    }

    /// 線が切れた・止める時：開いているスクロールと慣性を閉じる
    private func endScrollNow() {
        stopMomentum()
        if scrollActive { injector.scrollEvent(dx: 0, dy: 0, phase: ScrollPhase.ended, momentum: 0); scrollActive = false }
        pendingEnd = nil
        closeGesture(GestureKind.magnify, phase: ScrollPhase.cancelled); closeGesture(GestureKind.rotate, phase: ScrollPhase.cancelled)
        gestureEnd = [:]
        motion.reset(); scroll.reset(); gesture.reset()
    }

    private func tick() {
        if Date().timeIntervalSince(profileReadAt) > 10 { readProfile() }
        sendProfile()
        guard connected, let c = current else { return }
        let b = CGDisplayBounds(CGMainDisplayID())
        let p = injector.location
        c.send(.state(width: Int(b.width), height: Int(b.height), status: "open", x: p.x, y: p.y, scale: 1))
    }

    /// この Mac のトラックパッドの設定を読む（SE2 の指の決まりを Mac と同じにするため・スクロールの向き）
    private func readProfile() {
        profileReadAt = Date()
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", TrackpadProfile.readCommand]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let d = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let prof = TrackpadProfile.parse(String(decoding: d, as: UTF8.self))
            Task { @MainActor in
                self.profile = prof
                self.injector.naturalScroll = prof.naturalScroll
                self.sendProfile()
            }
        }
    }

    private func sendProfile(force: Bool = false) {
        guard connected, let c = current else { return }
        guard force || profile != lastSentProfile else { return }
        lastSentProfile = profile
        c.send(.command(profile.command))
    }
}

/// 画面の書き換えごとに呼ぶ（Mac の画面の 60 回/秒に合わせると、ポインタが 1 枠に 1 回だけ、等しい間で動く）。
/// ★11/27 本人「MacBook を閉じて他のモニターにつないでいる時、SE2 でマウスが動かない」：前は起動した時の主の画面
/// （内蔵の画面）の合図だけを使っていて、蓋を閉じるとその画面が消えて合図が止まり、届いた動きが流されずに溜まっていた
/// （20:54:37 から frame が 0 回・動きは 20:56 まで届いていた）。いまは：
/// ① 画面がつながる・外れる・主が替わるたびに、今の主の画面（無ければポインタの居る画面）へ付け替える
/// ② 見張りの時計（120 回/秒）が、合図が 0.1 秒来なければ自分で呼ぶ（付け替えの間・画面が眠った時も止まらない）
@MainActor
final class FrameDriver: NSObject {
    private let body: () -> Void
    private var link: CADisplayLink?
    private var linkScreen: CGDirectDisplayID?
    private var watchdog: Timer?
    private var lastFire = 0.0
    private var observer: NSObjectProtocol?
    /// 見張りが代わりに呼んだ回数（記録用）
    private(set) var fallbackFires = 0

    init(_ body: @escaping () -> Void) {
        self.body = body
        super.init()
        attach()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.attach() }
        }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if CACurrentMediaTime() - self.lastFire > 0.1 {
                    self.fallbackFires += 1
                    self.lastFire = CACurrentMediaTime() - 0.1 + 1.0 / 120   // 合図が戻るまで 120 回/秒で呼び続ける
                    self.body()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    /// 今の主の画面（無ければポインタの居る画面・それも無ければ最初の画面）の合図へ付け替える
    private func attach() {
        let screens = NSScreen.screens
        let mouse = NSEvent.mouseLocation
        let target = NSScreen.main ?? screens.first { $0.frame.contains(mouse) } ?? screens.first
        let id = target.flatMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber }.map { CGDirectDisplayID($0.uint32Value) }
        if link != nil, id == linkScreen { return }
        link?.invalidate(); link = nil
        linkScreen = id
        if let target {
            let l = target.displayLink(target: self, selector: #selector(fire))
            l.add(to: .main, forMode: .common)
            link = l
        }
        onAttach?(id.map { "\($0)" } ?? "none", screens.count)
    }

    /// 付け替えた時の記録（画面の番号・数）
    var onAttach: ((String, Int) -> Void)?

    @objc private func fire() { lastFire = CACurrentMediaTime(); body() }
    func stop() {
        link?.invalidate(); link = nil; watchdog?.invalidate(); watchdog = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

/// 試しの記録（~/Library/Logs/ControlMac/）。指の動きの量と時刻・届いた時刻だけ（画面の中身・字・住所は書かない）。
/// trace.csv は SE2 の指の動きを後から模擬で流し直すため（30MB で 1 世代だけ回す）。summary.log は 10 秒ごとのまとめ
@MainActor
final class TraceLog {
    private let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ControlMac")
    private var csv: FileHandle?
    private var summary: FileHandle?
    private var n = (moves: 0, scrolls: 0, frames: 0, movedFrames: 0, stallFrames: 0)
    private var lastArrival = 0.0
    private var maxGap = 0.0
    private var lags: [Double] = []
    private var periodStart = CACurrentMediaTime()
    private var lastMovedFrame = false

    init() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        csv = open("trace.csv", header: "kind,t,arrival,dx,dy,phase\n", rotateAt: 30_000_000)
        summary = open("summary.log", header: "", rotateAt: 5_000_000)
    }

    private func open(_ name: String, header: String, rotateAt: Int) -> FileHandle? {
        let url = dir.appendingPathComponent(name)
        let fm = FileManager.default
        if let a = try? fm.attributesOfItem(atPath: url.path), (a[.size] as? Int ?? 0) > rotateAt {
            let old = dir.appendingPathComponent(name + ".1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: Data(header.utf8)) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }

    private func write(_ h: FileHandle?, _ s: String) { h?.write(Data(s.utf8)) }

    func note(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "MM/dd HH:mm:ss"; f.timeZone = TimeZone(identifier: "Asia/Tokyo")
        write(summary, "\(f.string(from: Date())) \(s)\n")
    }

    /// ボタン（押す・放す）と、その前にまとめて出した動きの大きさ（記録用）
    func button(arrival: Double, flushed: Double, m: PeerMessage) {
        guard case let .button(b, down) = m else { return }
        write(csv, String(format: "b,0,%.4f,%.3f,%d,%d\n", arrival, flushed, b, down ? 1 : 0))
    }

    func move(t: Double, arrival: Double, dx: Double, dy: Double) {
        write(csv, String(format: "m,%.4f,%.4f,%.3f,%.3f,0\n", t, arrival, dx, dy))
        n.moves += 1; arrived(t: t, arrival: arrival)
    }

    func scroll(t: Double, arrival: Double, dx: Double, dy: Double, phase: Int) {
        write(csv, String(format: "s,%.4f,%.4f,%.3f,%.3f,%d\n", t, arrival, dx, dy, phase))
        n.scrolls += 1; arrived(t: t, arrival: arrival)
    }

    func gesture(kind: Int, t: Double, arrival: Double, value: Double, phase: Int) {
        write(csv, String(format: "g%d,%.4f,%.4f,%.5f,0,%d\n", kind, t, arrival, value, phase))
    }

    private func arrived(t: Double, arrival: Double) {
        if lastArrival > 0, arrival - lastArrival < 0.5 { maxGap = max(maxGap, arrival - lastArrival) }
        lastArrival = arrival
        lags.append(arrival - t)
    }

    func frame(now: Double, moved: Bool, motion: MotionPlayback, scroll: MotionPlayback) {
        n.frames += 1
        if moved { n.movedFrames += 1 }
        // 動いている最中（前の枠は動いた・まだ流す物がある）なのに、この枠は動かなかった
        if !moved, lastMovedFrame, !motion.isDrained { n.stallFrames += 1 }
        lastMovedFrame = moved
        guard now - periodStart >= 10 else { return }
        if n.moves + n.scrolls > 0, !lags.isEmpty {
            let off = lags.min()!
            let l = lags.map { ($0 - off) * 1000 }.sorted()
            func q(_ f: Double) -> Double { l[min(l.count - 1, Int(Double(l.count) * f))] }
            note(String(format: "10s moves=%d scrolls=%d movedFrames=%d stalls=%d late=%d delay=%.1fms jitter p50=%.1f p90=%.1f p99=%.1f max=%.1f ms maxGap=%.1fms",
                        n.moves, n.scrolls, n.movedFrames, n.stallFrames, motion.lateCount, motion.delay * 1000, q(0.5), q(0.9), q(0.99), l.last!, maxGap * 1000))
        }
        n = (0, 0, 0, 0, 0); lags = []; maxGap = 0; periodStart = now
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let receiver = Receiver()
    private var item: NSStatusItem!
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let bleLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let relayLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let axLine = NSMenuItem(title: "", action: #selector(openAccessibility), keyEquivalent: "")
    private let invertItem = NSMenuItem(title: "スクロールの向きを逆にする", action: #selector(toggleInvert), keyEquivalent: "")
    private var speedItems: [NSMenuItem] = []
    private var qrWindow: NSWindow?
    private let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        bleLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(bleLine)
        relayLine.isEnabled = false
        menu.addItem(relayLine)
        axLine.target = self
        menu.addItem(axLine)
        menu.addItem(.separator())
        let pair = NSMenuItem(title: "SE2 とつなぐ（QR を出す）…", action: #selector(showQR), keyEquivalent: "")
        pair.target = self
        menu.addItem(pair)
        let renew = NSMenuItem(title: "合言葉を作り直す（前の QR を使えなくする）", action: #selector(renewKey), keyEquivalent: "")
        renew.target = self
        menu.addItem(renew)
        menu.addItem(.separator())
        let speed = NSMenuItem(title: "スクロールの速さ", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for g in [0.5, 0.75, 1.0, 1.5, 2.0, 3.0] {
            let it = NSMenuItem(title: String(format: "%g 倍", g), action: #selector(setSpeed(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = g
            sub.addItem(it)
            speedItems.append(it)
        }
        speed.submenu = sub
        menu.addItem(speed)
        invertItem.target = self
        menu.addItem(invertItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Control の受け手を終わる", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        item.menu = menu

        receiver.injector.scrollGain = defaults.object(forKey: "scrollGain.v2") as? Double ?? 1.0   // 11/27 本人「速すぎる」（2 倍の時）→ 既定 1 倍。前の既定が残らないよう名前を替えた
        receiver.injector.invertScroll = defaults.bool(forKey: "invertScroll")
        receiver.onChange = { [weak self] in self?.refresh() }
        // 初回だけ、アクセシビリティの許可を求める画面を出す（許可が無いと、ポインタもクリックも Mac に入らない）
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        receiver.start()
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    private func refresh() {
        let trusted = AXIsProcessTrusted()
        item.button?.image = NSImage(systemSymbolName: receiver.connected ? "hand.point.up.left.fill" : "hand.point.up.left",
                                     accessibilityDescription: "Control")
        statusLine.title = receiver.status
        bleLine.title = receiver.bleStatus.isEmpty ? "Bluetooth：準備中" : receiver.bleStatus
        relayLine.title = receiver.relayStatus.isEmpty ? "直接（網なし）：準備中" : "直接（網なし）：\(receiver.relayStatus)"
        axLine.title = trusted ? "アクセシビリティ：許可あり" : "★アクセシビリティの許可がありません（押すと設定を開きます）"
        axLine.isEnabled = !trusted
        invertItem.state = receiver.injector.invertScroll ? .on : .off
        for it in speedItems { it.state = (it.representedObject as? Double) == receiver.injector.scrollGain ? .on : .off }
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func setSpeed(_ sender: NSMenuItem) {
        guard let g = sender.representedObject as? Double else { return }
        receiver.injector.scrollGain = g
        defaults.set(g, forKey: "scrollGain.v2")
        refresh()
    }

    @objc private func toggleInvert() {
        receiver.injector.invertScroll.toggle()
        defaults.set(receiver.injector.invertScroll, forKey: "invertScroll")
        refresh()
    }

    @objc private func renewKey() {
        receiver.start(renew: true)
        if qrWindow?.isVisible == true { showQR() }
    }

    @objc private func quit() {
        receiver.stop()
        NSApp.terminate(nil)
    }

    /// QR を出す窓（中身は合言葉を含むので、写真や画面の写しに残さない）
    @objc private func showQR() {
        let text = receiver.pairingText
        let f = CIFilter(name: "CIQRCodeGenerator")!
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage else { return }
        let scaled = out.transformed(by: CGAffineTransform(scaleX: 320 / out.extent.width, y: 320 / out.extent.width))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return }
        let image = NSImageView(image: NSImage(cgImage: cg, size: NSSize(width: 320, height: 320)))
        image.frame = NSRect(x: 20, y: 120, width: 320, height: 320)
        let label = NSTextField(wrappingLabelWithString: "SE2 の Control で「トラックパッド役になる」→「画面役の QR を読む」でこの QR を読み、「つなぐ」を押してください（17e の組は外れます。17e に戻す時は 17e の QR を読み直す）。\n網（Wi-Fi の親機）が無くても 17e に画面を出す時は、17e の Control の「接続先」→ この Mac →「近くで直接つなぐ」→「QR を読む」でこの QR を読んでください。\nQR は合言葉を含むので、写真や画面の写しに残さないでください。")
        label.frame = NSRect(x: 20, y: 10, width: 320, height: 100)
        let w = qrWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 450), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Control：SE2 とつなぐ"
        w.isReleasedWhenClosed = false
        w.sharingType = .none   // 画面共有・画面の写しに QR を出さない
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 450))
        v.addSubview(image); v.addSubview(label)
        w.contentView = v
        w.center()
        w.level = .floating
        qrWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}

// 試し：作った「操作」の出来事を AppKit がどう読むか（出さない・画面は動かさない）。ssh で
// `ControlMac.app/Contents/MacOS/ControlMac --selftest` として流す
if CommandLine.arguments.contains("--selftest") {
    let p = CGPoint(x: 100, y: 100)
    var cases: [(String, Int, Double, Int)] = [("smartZoom", GestureKind.smartZoom, 0, 0)]
    for ph in [1, 2, 4, 8] { cases += [("magnify", GestureKind.magnify, 0.05, ph), ("rotate", GestureKind.rotate, 7.5, ph)] }
    for (name, kind, v, ph) in cases {
        guard let cg = Injector.gestureEvent(kind: kind, value: v, phase: ph, at: p), let ns = NSEvent(cgEvent: cg) else { print("\(name): 作れない"); continue }
        var extra = ""
        if ns.type == .magnify { extra = String(format: " magnification=%.3f phase=%lu", ns.magnification, ns.phase.rawValue) }
        if ns.type == .rotate { extra = String(format: " rotation=%.2f phase=%lu", ns.rotation, ns.phase.rawValue) }
        print("\(name) 段階\(ph): NSEvent.type=\(ns.type.rawValue)\(extra)")
    }
    exit(0)
}

// 試し：網を通さずに、Bonjour（端末どうしの Wi-Fi も含む）で自分の直接の受け口を探し、合言葉つきでつないで、
// Mac の画面共有の最初の挨拶（RFB …）が返るかを見る。合言葉は Keychain から読むので、画面側（gui_run）で動かす
if CommandLine.arguments.contains("--relaytest") {
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        defer { sem.signal() }
        guard let s = KeychainSecretStore(service: "net.personalcast.control.mac").getString(account: "pair.screen.psk"),
              let key = Data(base64Encoded: s) else { print("合言葉がありません"); return }
        let t0 = Date()
        guard let ep = await RelayNet.find(name: "Control-Mac", timeout: 5) else { print("見つからない（受け手が動いていない？）"); return }
        print(String(format: "見つけた %@（%.2f 秒）", "\(ep)", Date().timeIntervalSince(t0)))
        for (name, target) in [("画面共有", RelayNet.targetVNC), ("ssh", RelayNet.targetSSH)] {
            let b = RelayBridge(endpoint: ep, psk: key, target: target)
            guard let port = try? await b.start() else { print("\(name): 手元の受け口を開けない"); continue }
            let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let got: String = await withCheckedContinuation { k in
                let once = Once<String>()
                once.set { k.resume(returning: $0) }
                c.stateUpdateHandler = { st in
                    if case .ready = st {
                        c.receive(minimumIncompleteLength: 4, maximumLength: 64) { d, _, _, _ in
                            once.fire(d.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "（空）")
                        }
                    }
                }
                c.start(queue: .global())
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.fire("（時間切れ）") }
            }
            print("\(name): \(got.prefix(20))")
            c.cancel(); b.stop()
        }
    }
    sem.wait()
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#else
print("ControlMac は Mac だけで動きます")
#endif
