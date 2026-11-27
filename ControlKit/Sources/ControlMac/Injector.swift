#if os(macOS)
import AppKit
import CoreGraphics
import ControlCore

/// SE2 から届いた指とキーの知らせ（PeerMessage）を、この Mac の本物の入力（CGEvent）にする。
/// 送るには「アクセシビリティ」の許可が要る（無いと黙って捨てられる）。
final class Injector {
    private let src = CGEventSource(stateID: .hidSystemState)
    /// 押している最中のボタン（1 左・2 右・3 中）
    private var pressed: Set<Int> = []
    /// 押している最中のキー（keysym）と、いまの修飾キーの状態
    private var heldKeys: Set<UInt32> = []
    private var flags: CGEventFlags = []
    /// ダブルクリック・トリプルクリックの数え（Mac は「押した回数」を事象に書かないと、続けて押しても 1 回ずつに見える）
    private var lastClick: (button: Int, time: TimeInterval, pos: CGPoint, count: Int)?
    private var scrollRemainder = (x: 0.0, y: 0.0)
    /// Mission Control・App Exposé が開いているか（3 本指で下へ払った時に閉じるため）
    let expose = ExposeWatch()

    /// Mac の「ナチュラルなスクロール」（Mac の設定から読む）
    var naturalScroll = true
    /// 向きを本人が逆にした（作った物と Mac の扱いが合わなかった時の逃げ道）
    var invertScroll = false
    /// 指の 1pt → 画面の何 pt 動かすか（スクロール）
    var scrollGain = 1.0

    var location: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }

    /// 画面の外へ出ないように収める（いちばん近い画面の中へ）
    private func clamp(_ p: CGPoint) -> CGPoint {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        var best = p, bestD = Double.infinity
        for i in 0..<Int(n) {
            let b = CGDisplayBounds(ids[i])
            if b.contains(p) { return p }
            let q = CGPoint(x: min(max(p.x, b.minX), b.maxX - 1), y: min(max(p.y, b.minY), b.maxY - 1))
            let d = hypot(q.x - p.x, q.y - p.y)
            if d < bestD { bestD = d; best = q }
        }
        return best
    }

    func apply(_ m: PeerMessage) {
        switch m {
        case .move(let dx, let dy): move(dx: dx, dy: dy)
        case .button(let b, let down):
            if down, !expose.watching { expose.fallback = .none }   // クリックで閉じた（覚えで代わりにしている時だけ）
            button(b, down: down)
        case .scroll(let dx, let dy): scroll(dx: dx, dy: dy)
        case .key(let k, let down): key(k, down: down)
        case .combo(let keys): combo(keys)
        case .text(let s): type(s)
        case .command(let c) where c == TrackpadEngine.dragStart || c == TrackpadEngine.newClick:
            lastClick = nil   // 次の押す＝1 回目（ダブルクリックにしない）
        case .command(let c) where c == TrackpadEngine.swipeDown:
            // 3 本指で下へ：開いている Mission Control・App Exposé を閉じる（開いた時と同じ組を押す＝Mac が閉じる動きで戻す）。何も開いていなければ何もしない
            let st = expose.state
            switch st {
            case .missionControl: press(KeyMap.Combo.missionControl); expose.fallback = .none
            case .appExpose: press(KeyMap.Combo.appExpose); expose.fallback = .none
            default: break
            }
            expose.log?("swipe down state=\(st.rawValue) watching=\(expose.watching)")
        case .command(let c) where c == "center":
            let b = CGDisplayBounds(CGMainDisplayID())
            moveTo(CGPoint(x: b.midX, y: b.midY))
        default: break
        }
    }

    private func press(_ keys: [UInt32]) { for e in KeyMap.comboEvents(keys) { key(e.keysym, down: e.down) } }

    /// 3 本指で上・下（App Exposé が入）：Mac と同じく、別の方が開いていれば、それを閉じる（上で Mission Control を開いたまま下へ払う、など）
    private func combo(_ keys: [UInt32]) {
        let st = expose.state
        if keys == KeyMap.Combo.appExpose, st == .missionControl {
            press(KeyMap.Combo.missionControl); expose.fallback = .none
        } else if keys == KeyMap.Combo.missionControl, st == .appExpose {
            press(KeyMap.Combo.appExpose); expose.fallback = .none
        } else {
            press(keys)
            if keys == KeyMap.Combo.missionControl { expose.fallback = st == .missionControl ? .none : .missionControl }
            else if keys == KeyMap.Combo.appExpose { expose.fallback = st == .appExpose ? .none : .appExpose }
        }
    }

    // MARK: - ポインタ

    func move(dx: Double, dy: Double) {
        let p = location
        moveTo(CGPoint(x: p.x + dx, y: p.y + dy), dx: dx, dy: dy)
    }

    private func moveTo(_ target: CGPoint, dx: Double = 0, dy: Double = 0) {
        let p = clamp(target)
        let type: CGEventType, btn: CGMouseButton
        if pressed.contains(1) { type = .leftMouseDragged; btn = .left }
        else if pressed.contains(2) { type = .rightMouseDragged; btn = .right }
        else if pressed.contains(3) { type = .otherMouseDragged; btn = .center }
        else { type = .mouseMoved; btn = .left }
        let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: btn)
        e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        e?.flags = flags
        post(e)
    }

    func button(_ b: Int, down: Bool) {
        guard (1...3).contains(b) else { return }
        let p = location
        let (dt, ut, mb): (CGEventType, CGEventType, CGMouseButton) =
            b == 2 ? (.rightMouseDown, .rightMouseUp, .right) : (b == 3 ? (.otherMouseDown, .otherMouseUp, .center) : (.leftMouseDown, .leftMouseUp, .left))
        let count: Int
        if down {
            let now = ProcessInfo.processInfo.systemUptime
            if let l = lastClick, l.button == b, now - l.time < NSEvent.doubleClickInterval, hypot(p.x - l.pos.x, p.y - l.pos.y) < 8 {
                count = min(l.count + 1, 3)
            } else { count = 1 }
            lastClick = (b, now, p, count)
            pressed.insert(b)
        } else {
            guard pressed.remove(b) != nil else { return }
            count = lastClick?.count ?? 1
        }
        let e = CGEvent(mouseEventSource: src, mouseType: down ? dt : ut, mouseCursorPosition: p, mouseButton: mb)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        e?.flags = flags
        post(e)
    }

    // MARK: - スクロール

    /// 指の動いた向き（dx, dy・pt）を、画素の単位のなめらかなスクロールにする。
    /// Mac の正の値は「上・左が見える向き」。ナチュラルなら指と同じ向きに中身が動く＝指が下へ（dy>0）で正
    func scroll(dx: Double, dy: Double) {
        let sign = (naturalScroll != invertScroll) ? 1.0 : -1.0
        scrollRemainder.x += dx * scrollGain * sign
        scrollRemainder.y += dy * scrollGain * sign
        let ix = scrollRemainder.x.rounded(.towardZero), iy = scrollRemainder.y.rounded(.towardZero)
        guard ix != 0 || iy != 0 else { return }
        scrollRemainder.x -= ix; scrollRemainder.y -= iy
        let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                        wheel1: Int32(clamping: Int(iy)), wheel2: Int32(clamping: Int(ix)), wheel3: 0)
        e?.flags = flags
        post(e)
    }

    /// 段（phase）つきのなめらかなスクロール。本物のトラックパッドと同じく「始め・続き・終わり」と「慣性の始め・続き・終わり」を付ける。
    /// Safari などは、この段を見て端の伸び縮み（ゴムのような戻り）や慣性の扱いを本物と同じにする
    func scrollEvent(dx: Double, dy: Double, phase: Int, momentum: Int) {
        let sign = (naturalScroll != invertScroll) ? 1.0 : -1.0
        scrollRemainder.x += dx * scrollGain * sign
        scrollRemainder.y += dy * scrollGain * sign
        let ix = scrollRemainder.x.rounded(.towardZero), iy = scrollRemainder.y.rounded(.towardZero)
        let edge = phase == ScrollPhase.began || phase == ScrollPhase.ended || phase == ScrollPhase.cancelled || momentum == 1 || momentum == 3
        guard ix != 0 || iy != 0 || edge else { return }
        scrollRemainder.x -= ix; scrollRemainder.y -= iy
        if phase == ScrollPhase.ended || momentum == 3 { scrollRemainder = (0, 0) }
        let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                        wheel1: Int32(clamping: Int(iy)), wheel2: Int32(clamping: Int(ix)), wheel3: 0)
        e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        e?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
        e?.flags = flags
        post(e)
    }

    // MARK: - 2 本指の操作（拡大・回転・スマートズーム）

    /// Mac のトラックパッドが出すのと同じ「操作」の出来事を作る（公開の API は無いので、出来事の種類 29＝NSEventTypeGesture に
    /// HID の種類〈110 番の欄：8＝拡大・5＝回転・22＝スマートズーム〉・段階〈132 番〉・量〈113 番＝拡大・114 番＝回転〉を入れる。
    /// Mac Mouse Fix などが使っている形。AppKit はこれを NSEvent の magnify・rotate・smartMagnify として各アプリへ渡す）
    static func gestureEvent(kind: Int, value: Double, phase: Int, at p: CGPoint, flags: CGEventFlags = []) -> CGEvent? {
        guard let e = CGEvent(source: nil), let type = CGEventType(rawValue: 29) else { return nil }
        e.type = type
        e.location = p
        e.flags = flags
        func f(_ n: UInt32) -> CGEventField { CGEventField(rawValue: n)! }
        switch kind {
        case GestureKind.magnify:
            e.setIntegerValueField(f(110), value: 8)
            e.setIntegerValueField(f(132), value: Int64(phase))
            e.setDoubleValueField(f(113), value: value)
        case GestureKind.rotate:
            e.setIntegerValueField(f(110), value: 5)
            e.setIntegerValueField(f(132), value: Int64(phase))
            e.setDoubleValueField(f(114), value: value)
        case GestureKind.smartZoom:
            e.setIntegerValueField(f(110), value: 22)
        default: return nil
        }
        return e
    }

    func gesture(kind: Int, value: Double, phase: Int) {
        post(Self.gestureEvent(kind: kind, value: value, phase: phase, at: location, flags: flags))
    }

    // MARK: - キー

    func key(_ ks: UInt32, down: Bool) {
        if down { heldKeys.insert(ks) } else { heldKeys.remove(ks) }
        if let (code, flag) = MacKeys.modifier[ks] {
            if down { flags.insert(flag) } else { flags.remove(flag) }
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.type = .flagsChanged
            e?.flags = flags
            post(e)
            return
        }
        if let code = MacKeys.special[ks] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            var f = flags
            if MacKeys.arrowLike.contains(code) { f.insert(.maskSecondaryFn); if (123...126).contains(code) { f.insert(.maskNumericPad) } }
            e?.flags = f
            post(e)
            return
        }
        guard (0x20...0x7e).contains(ks), let u = Unicode.Scalar(ks) else { return }
        let ch = Character(u)
        let lower = Character(String(ch).lowercased())
        let code = MacKeys.ansi[lower] ?? MacKeys.ansi[ch] ?? 0
        let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
        let commandLike: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
        if flags.intersection(commandLike).isEmpty {
            // 修飾なし（または Shift だけ）：字そのものを持たせる（Mac のキー配列が US でも JIS でも同じ字になる）
            var utf16 = Array(String(ch).utf16)
            e?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
        }
        e?.flags = flags
        post(e)
    }

    /// 確定した字（日本語など）。ASCII はキーで、それ以外は貼り付け（⌘V）で入れる。貼り付けの前の中身は 0.6 秒後に戻す
    func type(_ s: String) {
        var pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            paste(pending); pending = ""
        }
        for ch in s {
            if let k = RemoteInputMapper.typingKeysym(ch) {
                flush()
                key(k, down: true); key(k, down: false)
            } else { pending.append(ch) }
        }
        flush()
    }

    private func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let v = MacKeys.ansi["v"]!
        let saveFlags = flags
        flags = .maskCommand
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: down)
            e?.flags = .maskCommand
            post(e)
        }
        flags = saveFlags
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard let saved else { return }
            pb.clearContents()
            pb.setString(saved, forType: .string)
        }
    }

    /// 押したままのボタン・キーを全部離す（線が切れた時）
    func releaseAll() {
        for b in pressed.sorted() { button(b, down: false) }
        for k in heldKeys.sorted() { key(k, down: false) }
        pressed = []; heldKeys = []; flags = []
        scrollRemainder = (0, 0)
    }
}

/// X11 の keysym → Mac のキーの番号（kVK_*）
enum MacKeys {
    static let modifier: [UInt32: (CGKeyCode, CGEventFlags)] = [
        KeyMap.XK.Shift_L: (56, .maskShift), KeyMap.XK.Shift_R: (60, .maskShift),
        KeyMap.XK.Control_L: (59, .maskControl), KeyMap.XK.Control_R: (62, .maskControl),
        KeyMap.XK.Alt_L: (58, .maskAlternate), KeyMap.XK.Alt_R: (61, .maskAlternate),
        KeyMap.XK.Super_L: (55, .maskCommand), KeyMap.XK.Super_R: (54, .maskCommand),
    ]
    static let special: [UInt32: CGKeyCode] = {
        var m: [UInt32: CGKeyCode] = [
            KeyMap.XK.BackSpace: 51, KeyMap.XK.Tab: 48, KeyMap.XK.Return: 36, KeyMap.XK.Escape: 53,
            KeyMap.XK.Delete: 117, KeyMap.XK.Home: 115, KeyMap.XK.End: 119, KeyMap.XK.Prior: 116, KeyMap.XK.Next: 121,
            KeyMap.XK.Left: 123, KeyMap.XK.Right: 124, KeyMap.XK.Down: 125, KeyMap.XK.Up: 126,
            KeyMap.XK.Caps_Lock: 57, KeyMap.XK.Eisu_toggle: 102, KeyMap.XK.Kana_Shift: 104,
            0xff8d: 76,   // テンキーの Enter
            KeyMap.XK.space: 49,
        ]
        let f: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (i, c) in f.enumerated() { m[KeyMap.XK.F1 + UInt32(i)] = c }
        return m
    }()
    /// 実物のキーボードでは fn の印が付くキー（矢印・Home など）
    static let arrowLike: Set<CGKeyCode> = [115, 116, 117, 119, 121, 123, 124, 125, 126]
    /// 字 → US（ANSI）の位置のキーの番号。英字と数字の位置は JIS でも同じ
    static let ansi: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
        "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
        "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
        "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]
}
#endif
