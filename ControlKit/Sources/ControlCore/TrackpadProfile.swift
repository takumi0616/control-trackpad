import Foundation

/// つないだ Mac のトラックパッドの設定（11/27 本人「できれば、接続した mac の設定と全く一緒にしたい」）。
/// 画面役（または 1 台の時の画面）が ssh で相手の Mac の `defaults` を読み、トラックパッド役へ渡す。
/// 読めない時は、本人の Air の 11/27 の値（＝Mac の初期値に近い）で動く。
/// ★4 本指には何も割り当てない（本人「4本指では操作しません」）。Mac 側で 4 本指の設定が入っていても使わない。
public struct TrackpadProfile: Codable, Equatable, Sendable {
    /// タップでクリック（Clicking）
    public var tapToClick = true
    /// 2 回触ってドラッグ（Dragging）
    public var tapDrag = false
    /// 3 本指のドラッグ（TrackpadThreeFingerDrag）。入っている時は 3 本でなぞる＝ドラッグ（左右上下の操作は無くなる）
    public var threeFingerDrag = false
    /// 3 本指の左右＝デスクトップの切り替え（TrackpadThreeFingerHorizSwipeGesture が 0 でない）
    public var threeFingerHorizSwipe = true
    /// 3 本指の上＝Mission Control（TrackpadThreeFingerVertSwipeGesture が 0 でない）
    public var threeFingerVertSwipe = true
    /// 3 本指の下＝アプリの窓を並べる（com.apple.dock showAppExposeGestureEnabled。Mac の初期値は切）
    public var appExposeSwipe = false
    /// 3 本で触る＝調べる（TrackpadThreeFingerTapGesture が 2）
    public var threeFingerTapLookUp = false
    /// 2 本で右クリック（TrackpadRightClick）
    public var secondaryClick = true
    /// 拡大／縮小＝2 本指でつまむ（TrackpadPinch）
    public var pinchZoom = true
    /// 回転＝2 本指で回す（TrackpadRotate）
    public var rotate = true
    /// スマートズーム＝2 本指で 2 回たたく（TrackpadTwoFingerDoubleTapGesture）。入っている時は、2 本指で 1 回たたく右クリックを少し待ってから出す（Mac と同じ）
    public var smartZoom = true
    /// スクロールの慣性（TrackpadMomentumScroll）
    public var momentumScroll = true
    /// スクロールの向き（-g com.apple.swipescrolldirection。無い時はナチュラル）
    public var naturalScroll = true
    /// 軌跡の速さ（-g com.apple.trackpad.scaling。0〜3。Mac の初期値は 1 くらい）
    public var trackingSpeed = 2.5
    /// クリックの強さ（FirstClickThreshold。0＝弱い・1＝中・2＝強い）。押し込みと見る深さを変える
    public var clickThreshold = 1
    /// 強めのクリック（Force Click。ForceSuppressed が 0・-g com.apple.trackpad.forceClick が 1）。深く押す＝調べる
    public var forceClick = true
    /// 静音クリック（ActuationStrength が 0）。震えを弱くする
    public var silentClicking = false

    public init() {}

    enum CodingKeys: String, CodingKey {
        case tapToClick, tapDrag, threeFingerDrag, threeFingerHorizSwipe, threeFingerVertSwipe, appExposeSwipe,
             threeFingerTapLookUp, secondaryClick, pinchZoom, rotate, smartZoom, momentumScroll, naturalScroll, trackingSpeed,
             clickThreshold, forceClick, silentClicking
    }

    /// 無い欄は初期値のまま読む（版の違う 2 台・前に覚えた設定でも読める）
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        let z = TrackpadProfile()
        tapToClick = v(.tapToClick, z.tapToClick)
        tapDrag = v(.tapDrag, z.tapDrag)
        threeFingerDrag = v(.threeFingerDrag, z.threeFingerDrag)
        threeFingerHorizSwipe = v(.threeFingerHorizSwipe, z.threeFingerHorizSwipe)
        threeFingerVertSwipe = v(.threeFingerVertSwipe, z.threeFingerVertSwipe)
        appExposeSwipe = v(.appExposeSwipe, z.appExposeSwipe)
        threeFingerTapLookUp = v(.threeFingerTapLookUp, z.threeFingerTapLookUp)
        secondaryClick = v(.secondaryClick, z.secondaryClick)
        pinchZoom = v(.pinchZoom, z.pinchZoom)
        rotate = v(.rotate, z.rotate)
        smartZoom = v(.smartZoom, z.smartZoom)
        momentumScroll = v(.momentumScroll, z.momentumScroll)
        naturalScroll = v(.naturalScroll, z.naturalScroll)
        trackingSpeed = v(.trackingSpeed, z.trackingSpeed)
        clickThreshold = v(.clickThreshold, z.clickThreshold)
        forceClick = v(.forceClick, z.forceClick)
        silentClicking = v(.silentClicking, z.silentClicking)
    }

    /// ssh で相手の Mac に打つ命令（1 行 1 つ「名前=値」。無い値は空）
    public static let readCommand = """
    for k in Clicking Dragging TrackpadThreeFingerDrag TrackpadThreeFingerHorizSwipeGesture TrackpadThreeFingerVertSwipeGesture TrackpadThreeFingerTapGesture TrackpadRightClick TrackpadPinch TrackpadRotate TrackpadTwoFingerDoubleTapGesture TrackpadMomentumScroll FirstClickThreshold ForceSuppressed ActuationStrength; do printf '%s=' $k; defaults read com.apple.AppleMultitouchTrackpad $k 2>/dev/null || echo; done; printf 'scaling='; defaults read -g com.apple.trackpad.scaling 2>/dev/null || echo; printf 'natural='; defaults read -g com.apple.swipescrolldirection 2>/dev/null || echo; printf 'appexpose='; defaults read com.apple.dock showAppExposeGestureEnabled 2>/dev/null || echo; printf 'forceclick='; defaults read -g com.apple.trackpad.forceClick 2>/dev/null || echo
    """

    /// `readCommand` の出力を読む（読めない行・空の値は初期値のまま）
    public static func parse(_ text: String) -> TrackpadProfile {
        var kv: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { kv[k] = v }
        }
        func int(_ k: String) -> Int? { kv[k].flatMap { Int($0) ?? (Double($0).map { Int($0) }) } }
        var p = TrackpadProfile()
        if let v = int("Clicking") { p.tapToClick = v != 0 }
        if let v = int("Dragging") { p.tapDrag = v != 0 }
        if let v = int("TrackpadThreeFingerDrag") { p.threeFingerDrag = v != 0 }
        if let v = int("TrackpadThreeFingerHorizSwipeGesture") { p.threeFingerHorizSwipe = v != 0 }
        if let v = int("TrackpadThreeFingerVertSwipeGesture") { p.threeFingerVertSwipe = v != 0 }
        if let v = int("TrackpadThreeFingerTapGesture") { p.threeFingerTapLookUp = v == 2 }
        if let v = int("TrackpadRightClick") { p.secondaryClick = v != 0 }
        if let v = int("TrackpadPinch") { p.pinchZoom = v != 0 }
        if let v = int("TrackpadRotate") { p.rotate = v != 0 }
        if let v = int("TrackpadTwoFingerDoubleTapGesture") { p.smartZoom = v != 0 }
        if let v = int("TrackpadMomentumScroll") { p.momentumScroll = v != 0 }
        if let v = int("natural") { p.naturalScroll = v != 0 }
        if let v = int("appexpose") { p.appExposeSwipe = v != 0 }
        if let s = kv["scaling"], let v = Double(s) { p.trackingSpeed = min(max(v, 0), 3) }
        if let v = int("FirstClickThreshold") { p.clickThreshold = min(max(v, 0), 2) }
        if let v = int("ForceSuppressed") { p.forceClick = v == 0 }
        if let v = int("forceclick"), v == 0 { p.forceClick = false }
        if let v = int("ActuationStrength") { p.silentClicking = v == 0 }
        return p
    }

    /// 指 1pt → 相手の画素の基本の速さ（Mac の軌跡の速さ 0〜3 → 1.0〜2.8）
    public var pointerSpeed: Double { 1.0 + 0.6 * trackingSpeed }

    /// 2 台の間で渡す形（`PeerMessage.command` に "trackpad:" ＋ JSON）
    public static let commandPrefix = "trackpad:"
    public var command: String {
        let d = (try? JSONEncoder().encode(self)) ?? Data()
        return Self.commandPrefix + String(decoding: d, as: UTF8.self)
    }
    public static func fromCommand(_ c: String) -> TrackpadProfile? {
        guard c.hasPrefix(commandPrefix) else { return nil }
        return try? JSONDecoder().decode(TrackpadProfile.self, from: Data(c.dropFirst(commandPrefix.count).utf8))
    }
}
