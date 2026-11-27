import Foundation

/// 画面共有（VNC）へ送る入力の 1 つ。RoyalVNCKit に渡す直前の形（画面を持たないので macOS の試験で確かめられる）
public enum RemoteEvent: Equatable, Sendable {
    public enum Wheel: Equatable, Sendable { case up, down, left, right }
    /// ポインタを框の絶対位置へ
    case move(x: UInt16, y: UInt16)
    /// ボタン（PeerMessage と同じ：1＝左・2＝右・3＝中）
    case button(Int, down: Bool, x: UInt16, y: UInt16)
    /// ホイール（steps 回）
    case wheel(Wheel, steps: UInt32, x: UInt16, y: UInt16)
    /// キー（X11 の keysym）
    case key(UInt32, down: Bool)
    /// 貼り付けで送る字（日本語など、キーでは送れない字。ssh の pbcopy ＋ ⌘V で送る）
    case paste(String)
}

/// 指の動きの知らせ（PeerMessage）を、画面共有の入力（RemoteEvent）に直す。
/// VNC のポインタは框の絶対位置なので、位置はここが持ち、トラックパッドからは差分を受ける（計画書 §9）
public final class RemoteInputMapper {
    public struct Settings: Equatable, Sendable {
        /// スクロールの向き：true なら Mac の「自然な」向き（指を下へ→上の方が見える）
        public var naturalScroll = true
        /// ホイール 1 段にあたる指の動き（ポイント）
        /// 11/27 05:2x 本人「二本指によるスクロールが遅い・もう少し大胆に」→ 10 から 6、「まだ遅い」で 3.5・2 と下げたが、本当の原因は画面共有の部品が何段送っても 1 段にしか数えられない作りだった（VNCSession で直した）ので 5 へ戻した（速くなぞった時の上乗せは指の決まりの側）
        public var pointsPerWheelStep: Double = 5
        /// 1 回に送るホイールの段の上限（一度に大きく飛ばない）
        public var maxWheelSteps: UInt32 = 30
        public init() {}
    }

    public var settings: Settings
    public private(set) var width: Int
    public private(set) var height: Int
    public private(set) var x: Double
    public private(set) var y: Double
    /// 押している最中のボタン
    public private(set) var pressed: Set<Int> = []
    /// 押している最中のキー（切れた時・画面を離れた時に離すため）
    public private(set) var heldKeys: Set<UInt32> = []
    private var wheelRemainder = (x: 0.0, y: 0.0)

    public init(width: Int = 1, height: Int = 1, settings: Settings = Settings()) {
        self.settings = settings
        self.width = max(width, 1)
        self.height = max(height, 1)
        self.x = Double(self.width) / 2
        self.y = Double(self.height) / 2
    }

    /// 框の大きさが決まった・変わった（ポインタは中に収める）
    public func resize(width w: Int, height h: Int) {
        let first = width <= 1 && height <= 1   // まだ框が無かった（初めて大きさが分かった）→ 真ん中から
        width = max(w, 1); height = max(h, 1)
        if first { x = Double(width) / 2; y = Double(height) / 2; return }
        x = min(max(x, 0), Double(width - 1))
        y = min(max(y, 0), Double(height - 1))
    }

    /// 指の 1 ポイントが框の何画素か。Retina の Mac は框が大きいので、そのぶん速くする
    public var pixelsPerPoint: Double { max(1, Double(width) / 1440) }

    public var pointer: (x: UInt16, y: UInt16) {
        (UInt16(clamping: Int(x.rounded(.down))), UInt16(clamping: Int(y.rounded(.down))))
    }

    /// ポインタを絶対位置へ（画面を直接触った時）
    public func moveTo(x nx: Double, y ny: Double) -> [RemoteEvent] {
        x = min(max(nx, 0), Double(width - 1))
        y = min(max(ny, 0), Double(height - 1))
        let p = pointer
        return [.move(x: p.x, y: p.y)]
    }

    public func apply(_ m: PeerMessage) -> [RemoteEvent] {
        switch m {
        case .move(let dx, let dy):
            return moveTo(x: x + dx * pixelsPerPoint, y: y + dy * pixelsPerPoint)
        case .button(let b, let down):
            guard (1...3).contains(b) else { return [] }
            if down { pressed.insert(b) } else { pressed.remove(b) }
            let p = pointer
            return [.button(b, down: down, x: p.x, y: p.y)]
        case .scroll(let dx, let dy):
            return wheel(dx: dx, dy: dy)
        case .moveT(let dx, let dy, _):
            return moveTo(x: x + dx * pixelsPerPoint, y: y + dy * pixelsPerPoint)
        case .scrollT(let dx, let dy, _, let phase):
            return phase == ScrollPhase.began || phase == ScrollPhase.changed ? wheel(dx: dx, dy: dy) : []
        case .key(let k, let down):
            if down { heldKeys.insert(k) } else { heldKeys.remove(k) }
            return [.key(k, down: down)]
        case .combo(let keys):
            return KeyMap.comboEvents(keys).map { .key($0.keysym, down: $0.down) }
        case .text(let s):
            return typing(s)
        case .hello, .composing, .zoom, .gestureT, .state, .ping, .pong, .command:
            return []
        }
    }

    /// 押したままのボタン・キーを全部離す（切れる前・画面を離れる時）
    public func releaseAll() -> [RemoteEvent] {
        let p = pointer
        var out: [RemoteEvent] = pressed.sorted().map { .button($0, down: false, x: p.x, y: p.y) }
        out += heldKeys.sorted().map { .key($0, down: false) }
        pressed = []; heldKeys = []
        return out
    }

    // MARK: - スクロール

    private func wheel(dx: Double, dy: Double) -> [RemoteEvent] {
        let step = max(settings.pointsPerWheelStep, 1)
        wheelRemainder.x += dx / step
        wheelRemainder.y += dy / step
        var out: [RemoteEvent] = []
        let p = pointer
        // 縦：指が下へ（dy>0）→ 自然な向きなら上へ回す
        let vy = wheelRemainder.y.rounded(.towardZero)
        if vy != 0 {
            wheelRemainder.y -= vy
            let down = (vy > 0) != settings.naturalScroll
            out.append(.wheel(down ? .down : .up, steps: min(UInt32(abs(vy)), settings.maxWheelSteps), x: p.x, y: p.y))
        }
        let vx = wheelRemainder.x.rounded(.towardZero)
        if vx != 0 {
            wheelRemainder.x -= vx
            let right = (vx > 0) != settings.naturalScroll
            out.append(.wheel(right ? .right : .left, steps: min(UInt32(abs(vx)), settings.maxWheelSteps), x: p.x, y: p.y))
        }
        return out
    }

    // MARK: - 文字

    /// 確定した字を送る。ASCII はキーで打ち、それ以外（日本語など）はまとめて貼り付けにする
    public func typing(_ s: String) -> [RemoteEvent] {
        var out: [RemoteEvent] = []
        var pending = ""
        func flush() { if !pending.isEmpty { out.append(.paste(pending)); pending = "" } }
        for ch in s {
            if let k = Self.typingKeysym(ch) {
                flush()
                out.append(.key(k, down: true)); out.append(.key(k, down: false))
            } else {
                pending.append(ch)
            }
        }
        flush()
        return out
    }

    /// キーで打てる字の keysym（打てなければ nil）
    public static func typingKeysym(_ ch: Character) -> UInt32? {
        if ch == "\n" || ch == "\r\n" || ch == "\r" { return KeyMap.XK.Return }
        if ch == "\t" { return KeyMap.XK.Tab }
        guard ch.unicodeScalars.count == 1, let u = ch.unicodeScalars.first, (0x20...0x7e).contains(u.value) else { return nil }
        return u.value
    }
}
