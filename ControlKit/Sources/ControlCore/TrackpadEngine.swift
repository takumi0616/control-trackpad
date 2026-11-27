import Foundation

/// トラックパッド役（SE2）・画面共有の画面の指の動き → 画面役への伝言（`PeerMessage`）。計画書 §3-2 の表をここで決める。
/// 画面（UIKit）は、指が増えた・動いた・離れた時に「いま触れている指の全部」と時刻を渡し、時々 `tick` を呼ぶだけ。
/// 計算だけなので、試験で指の動きを作って確かめられる。
///
/// つないだ Mac のトラックパッドの設定（`TrackpadProfile`）に合わせて動く（11/27 本人「接続した mac の設定と全く一緒にしたい」）。
/// SE2・17e は押す力を測れないので、「押し込み」は**指を置いたまま一気に押し込んだ時の本体の揺れ**（加速度計・`jolt`）で決める
/// （11/27 本人「普通に触ってからの押し込みでクリックを判定する。一定の圧力は普通に触っているだけ」）。Mac と同じく、押し込んだ時にボタンが下りて「カチッ」、
/// 力を抜くと上がって軽い「カチッ」。揺れが測れない時（シミュレータ・試験）だけ、指を止めて 0.4 秒で押し込み。強めのクリック（深さ）は測れないので無い。
/// クリック・押し込み・離す・3 本指の操作のたびに `onFeedback` で画面に震えを出させる（本人「実際のマウスパッドのように振動」）。
///
/// | 指 | 動き（Mac の設定が初期値の時） |
/// |---|---|
/// | 1 本でなぞる | ポインタ（Mac の「軌跡の速さ」・速さで加速） |
/// | 1 本で軽く触る | 左クリック（Mac の「タップでクリック」が入の時。2 回触れば相手がダブルクリックと見る） |
/// | 1 本で置いたまま一気に押し込む | 左ボタンが下りる（カチッ）。力を抜くと上がる（＝クリック）。押したまま動かせばドラッグ（指を離すまで押したまま） |
/// | 触って離し、すぐ触ってなぞる | ドラッグ（Mac の「ドラッグ」〈2 回タップでドラッグ〉が入の時だけ） |
/// | 2 本で軽く触る・押し込む | 右クリック（Mac の「副ボタンのクリック」が入の時） |
/// | 2 本でなぞる | スクロール（離すと慣性で少し流れる。Mac の「慣性」が入の時） |
/// | 2 本でつまむ・広げる | 画面の拡大・縮小（この iPhone の中） |
/// | 3 本で左・右 | ⌃→・⌃←（デスクトップの切り替え。指を左へ＝右のデスクトップへ） |
/// | 3 本で上・下 | ⌃↑（Mission Control）・⌃↓（アプリの窓を並べる。Mac で入の時だけ） |
/// | 3 本でなぞる（Mac の「3 本指のドラッグ」が入の時だけ） | ドラッグ。この時は 3 本の左右上下は無い |
/// | 3 本で軽く触る（Mac で「3 本指でタップ」が入の時だけ） | ⌃⌘D（調べる） |
/// | 4 本 | 何もしない（本人「4本指では操作しません」） |
public final class TrackpadEngine {
    public struct Settings: Equatable, Sendable {
        /// 基本の速さ（指の 1pt → 相手の画素）
        public var pointerSpeed: Double = TrackpadProfile().pointerSpeed
        /// 加速の強さ（0＝加速なし）
        public var acceleration: Double = 1.0
        /// スクロールの速さ（指の 1pt → 伝言の 1pt）
        public var scrollSpeed: Double = 1.0
        /// スクロールの加速：なぞる速さ（pt/秒）がこの値ごとに 1 倍ずつ上乗せ（上限 scrollAccelMax 倍の上乗せ）。
        /// ゆっくりは細かく、さっと払うと大きく流れる（Mac のトラックパッドと同じ考え。11/27 本人「もう少し大胆に」）
        public var scrollAccelSpeed: Double = 300
        public var scrollAccelMax: Double = 4
        /// 軽く触ったと見る長さ（ドラッグの構え・3 本指で触る）と、止まっていると見る動き
        public var tapMaxDuration: TimeInterval = 0.25
        public var tapMaxMovement: Double = 8
        /// タップかもしれない間（触って tapMaxDuration 秒まで）に、ポインタを止めておく動き（pt）。越えたら止めていた分ごとすぐ動かす。
        /// 11/27 本人「指が離れた時もクリック扱い」：前は 8pt 動くまでポインタが動かず、細かく合わせて離すとクリックになっていた
        public var tapJitter: Double = 3
        /// 2 本指でたたく（右クリック・スマートズーム）と見る長さ（2 本がそろうまでの間を含む）
        public var twoTapMaxDuration: TimeInterval = 0.4
        /// 1 本指で触って離すのをクリックと見る長さ（少し長めのタップは効かせ〈本人「クリックなどができません」〉、置いていた指を離しただけは外す）
        public var tapClickMaxDuration: TimeInterval = 0.4
        /// たたいてすぐ置いた 2 回目を、動かさずにこの間（秒）置いたままにしたらドラッグを始める（11/27 本人「2 回目叩いても指を離さなかったらドラッグ状態に」）
        public var dragHoldDelay: TimeInterval = 0.3
        /// 離してから次に触るまでの間（この間に触ってなぞればドラッグ）。
        /// 11/27 本人「クリックだけしたつもりなのにドラッグ扱い・勝手にファイルが動く」→ 模擬で決め直す（RecognitionSimTests）
        /// 11/27 23:1x：本人の 2 回の間が 0.4〜0.6 秒ほどあるので 0.3→0.4（模擬の遅い人で、ドラッグに入れないのが 42%→16%）。触った記録で合わせ直す
        public var dragArmInterval: TimeInterval = 0.4
        /// 2 回目に触った所が、1 回目のタップの所からこれ以内（pt）の時だけドラッグを構える（同じ所をもう一度たたく＝ダブル・ドラッグ。
        /// クリックしてから別の所に指を置いて動かすのはドラッグにしない）
        public var dragArmDistance: Double = 30
        /// 構えた 2 回目で、これより動いたらドラッグを始める（pt）。2 回目のたたきが少しずれても、ダブルクリックのまま
        public var dragStartMovement: Double = 8
        /// 「掴める」の震えの後、ここから（pt）動いたら掴んで運ぶ
        public var dragGoMovement: Double = 6
        /// 1 回のクリックか、ダブルクリックの 1 回目かを、SE2 の側で決めてから出す（11/27 本人「ダブルクリックの 1 回目のクリックが
        /// 普通に効いたらダメ」「1 クリックなのかダブルクリックなのかの判断は非常に重要」）。たたいた後 dragArmInterval 秒、
        /// 2 回目が来なければ 1 回のクリック、来てたたけばダブルクリック（2 回をまとめて出す）、置いたまま震えて動かせばドラッグ（クリックは出さない）。
        /// 1 回のクリックはその分だけ遅れて効く。切ると前のとおり、たたいたらすぐクリック
        public var confirmClicks = true
        /// 離してから 2 回目に触るまでが、これ以内ならダブルクリック（秒）。ドラッグの構え（dragArmInterval）より少し長く取る
        /// （模擬で、0.3 秒では人の 2 回目の遅い方の 0.5% が 1 回ずつになった）。1 回のクリックは、離してからこの分だけ遅れて効く
        /// 11/27 23:0x 本人「ダブルクリックの前にクリックが効いてしまう問題がまだ続いています。間隔を広げて」：Air の記録で、本人の 2 回の間は
        /// 0.4〜0.6 秒ほどあり、0.35 秒を越えて 1 回ずつになっていた → 0.6 秒へ（設定の「ダブルクリックの間隔」で変えられる）
        public var doubleTapWindow: TimeInterval = 0.6
        var clickWindow: TimeInterval { max(doubleTapWindow, dragArmInterval) }
        /// 置いた直後の、指の腹が広がってずれる間（秒）。この間のずれは動きに数えない
        public var landSettle: TimeInterval = 0.04
        /// 止まっていた指が急に跳んだ時（離す直前の転がりなど）、次の歩みで続きと確かめるまで出さない（秒・この間に続きが無ければ出す）
        public var jumpConfirm: TimeInterval = 0.025
        /// Windows のタッチパッドと同じタップ（11/27 05:4x 本人「押し込みはきつそう。Windows の反応〈素早く 2 回で選択〉を」）：
        /// つないだ Mac の設定が切でも、軽く触る＝クリック・2 回＝ダブルクリック・たたいてすぐ置いてなぞる＝ドラッグにする
        public var windowsTaps = true
        /// 押し込みでクリック（揺れ・指の当たる面・押し続け）。11/27 15:2x 本人「押し込みが過敏」「押し込みでクリックになる機能はやめて」→
        /// アプリでは既定で切（設定で入れられる）。切の時はタップだけでクリック・ダブルクリック・ドラッグ・右クリックをする
        public var pressClick = true
        /// 押し込みと見る、指を止めて押し続ける長さ
        public var pressDuration: TimeInterval = 0.4
        /// 3 本指の向きを決める距離
        public var swipeDistance: Double = 40
        /// 2 本指でつまむと見る、指の間の距離の変わり（pt）
        public var pinchThreshold: Double = 18
        /// 慣性：離した時にこの速さ（pt/秒）より速ければ流す・流れが弱まる時間（秒）
        public var momentumMinSpeed: Double = 250
        public var momentumDecay: Double = 0.35
        /// 押し込みと見る、本体の一気の揺れ（重力を除いた加速度の大きさ・G）。Mac のクリックの強さ「弱い・中・強い」の順（仮・SE の記録で合わせる）。
        /// 11/27 本人「指を置いて一定の圧力の場合は普通に触っているだけ。圧力が一気に押し込まれたのをクリックと感知して」。
        /// SE2・17e は押す力も、強く押した時の指の当たる面の広がりも測れない（SE の記録：半径は 12.83 と 25.65 の 2 段だけ・強く押しても変わらない）。
        /// そこで、一気に押し込んだ時に本体がわずかに揺れるのを加速度計で拾う
        /// 11/27 05:xx の SE の記録：押し込んだ時 0.010〜0.014G・置いているだけ 0.006〜0.009G・置いた瞬間 0.015〜0.03G（置いた直後は数えない）
        /// 11/27 05:2x：本人「文字選択が何度もされて、クリックが細かく誤解されている」「閾値を高くしてもいい」。
        /// 記録で、意図した押し込みは 0.018〜0.045G・置いているだけでも 0.012G まで出たので、上げた
        public var joltThresholds: [Double] = [0.016, 0.020, 0.026]
        /// 力を抜いたと見る揺れ（押し込みの閾値に対する割合）。SE の記録では力を抜いた時の揺れが見えないので、
        /// 押し込みと同じくらいの揺れが要る（ふつうは指を離した時に上がる）
        public var releaseFraction: Double = 1.0
        /// 押した直後の揺れの戻りを、力を抜いたと数えない間（秒）。記録では押し込みの揺れは 0.15 秒ほど続く
        public var joltRefractory: TimeInterval = 0.3
        /// 指の当たる面の段で押し込みを決める（11/27 05:2x の SE の記録：置いて 0.4〜2 秒後に押すと面が 1 段広がり〈12.8→25.7・25.7→38.5〉、
        /// 力を抜くと 1 段戻る。置いた時の広がりは 0.16 秒までに終わる）。本人「押しても効きにくい」（揺れだけでは手に持つと拾えない）
        public var radiusPress = true
        /// 置いてから、この間の広がりは置いた分として数える（秒）
        public var radiusSettle: TimeInterval = 0.25
        /// 1 段と見る広がり（pt）。SE は 12.83 刻み・誤差 6.41
        public var radiusStep: Double = 6.0
        /// 押し込みの前に指が止まっていたと見る：この速さ（pt/秒）より速く動いてから radiusStill 秒たった。
        /// 押し込んだ瞬間は指の腹が広がって位置も数 pt ずれるので、その瞬間の動きでは決めない（11/27 05:3x の記録で押し込みを捨てていた原因）
        public var radiusMoveSpeed: Double = 60
        public var radiusStill: TimeInterval = 0.08
        /// 押す・上げるの後、次に押す・上げるまで空ける間（秒）。1 回の押し込みの揺れが続く間に、上げる→すぐ押すが続いて
        /// ダブルクリック・トリプルクリック（文字が選ばれる）になっていたのを防ぐ
        public var joltRearm: TimeInterval = 0.3
        /// 押した後、揺れが閾値のこの割合より下がるまで、次を数えない
        public var joltQuietFraction: Double = 0.6
        /// 押し込んで止めたままこの間（秒）たったら上げる＝クリックが終わる。動かせばドラッグ（指を離すまで押したまま）。
        /// iPhone は力を抜いたのを測れないので、押したままの時間で決める（0 で使わない）
        public var pressAutoRelease: TimeInterval = 0.45
        /// 触った直後・指の本数が変わった直後は数えない（置いた時の揺れ・秒）
        public var joltGuard: TimeInterval = 0.15
        /// 指が動いてからこの間は数えない（なぞる時の揺れ・秒）
        public var joltStill: TimeInterval = 0.06
        /// 揺れで押し込みを拾える端末でも、指を止めて押し続けた時に押し込みにする（予備。初めは切）
        public var holdToPress = false
        /// 時刻つきで出す（moveT・scrollT）。慣性は出さず、離した時の速さを渡す（受けた側＝Mac の受け手が出す）
        public var timedOutput = false
        /// 加速を決める速さを均す時間（秒）。1 歩ごとの速さは指の位置の丸めと時刻のぶれで揺れ、倍率が跳ねてポインタがぶれる
        public var speedSmoothing = 0.025
        /// 離した時の速さを測る窓（秒）。この間に動いていなければ慣性を出さない（Mac と同じく、止めてから離すと止まる）
        public var flickWindow = 0.06
        /// 2 本指の操作を Mac の本物の操作（拡大・回転・スマートズーム）で出す（gestureT）。切の時は画面役向けの zoom(factor:)
        public var gestureOutput = false
        /// 回すと見る角度（度）。Mac と同じく、少し回すまでは回転にしない（つまむ・なぞるの時に絵が傾かない）
        public var rotateThreshold: Double = 12
        /// つまんだ量 → 拡大の量（1 ＝ 指の間隔の比のまま）
        public var magnifyGain: Double = 1.0
        /// スマートズームの 2 回目を待つ間（秒）。この間は 2 本指の 1 回たたく右クリックを出さずに待つ
        public var smartZoomWindow: TimeInterval = 0.3
        /// 指が止まってから「止まった」の印を送るまで（秒）
        public var stopMarkDelay = 0.02
        /// つないだ Mac の設定
        public var profile = TrackpadProfile()
        public init() {}
    }

    /// 震えの種類（画面が UIKit の震えに直す）
    /// click＝タップでクリック・press＝押し込んでボタンが下りた・release＝力を抜いて上がった・forceClick＝強めのクリック・gesture＝3 本指の操作
    public enum Feedback: Hashable, Sendable { case click, press, release, forceClick, gesture }

    public struct Touch: Equatable, Sendable {
        public var id: Int
        public var x: Double
        public var y: Double
        /// 指の当たる面の半径（pt・UITouch.majorRadius）。0＝測れない（シミュレータ・試験）
        public var radius: Double
        public init(id: Int, x: Double, y: Double, radius: Double = 0) { self.id = id; self.x = x; self.y = y; self.radius = radius }
    }

    public var settings: Settings
    /// クリック・押し込み・離す・3 本指の操作の時に呼ぶ（画面はここで震えを出す）
    public var onFeedback: ((Feedback) -> Void)?

    private enum Mode { case idle, one, onePressed, dragging, two, twoPressed, twoScroll, twoPinch, three, threeDrag, multiDone, lifting }

    private var mode: Mode = .idle
    private var startTime: TimeInterval = 0
    private var startCentroid = (x: 0.0, y: 0.0)
    private var lastCentroid = (x: 0.0, y: 0.0)
    private var lastTime: TimeInterval = 0
    private var maxMoved = 0.0
    private var maxFingers = 0
    private var startSpread = 0.0
    private var lastSpread = 0.0
    /// 2 本指の操作（gestureT）：始めの角度・最後の角度・拡大／回転を始めているか・拡大の基準の間隔
    private var startAngle = 0.0
    private var lastAngle = 0.0
    private var magOpen = false
    private var rotOpen = false
    private var magSpread = 0.0
    /// 2 本指で 1 回たたいた時刻（スマートズームの 2 回目を待っている間の右クリック）
    private var pendingSecondary: TimeInterval?
    /// 最後に軽く触って離した時刻（ドラッグの構え）
    private var lastTapEnd: TimeInterval = -1
    private var armedForDrag = false
    /// 前のタップに触った所（ドラッグを構えるかの距離に使う）
    private var lastTapPos: (x: Double, y: Double) = (0, 0)
    /// 構えた 2 回目を置いたまま止めて「掴める」の震えを出した（離してもクリックにしない）
    private var holdNotified = false
    private var dragAllowed = false
    /// 震えを出した時の指の所（ここから動いたらドラッグ。押す所はこの時のポインタ）
    private var holdRef: (x: Double, y: Double)?
    /// 止めていた分を出す時の起点（ドラッグを始めた時は震えの時の所）
    private var heldFrom: (x: Double, y: Double)?
    /// 2 本でなぞっている時の速さ（pt/秒・なめらかにした値）と、離した後の慣性
    private var scrollVelocity = (x: 0.0, y: 0.0)
    private var momentum: (vx: Double, vy: Double, t: TimeInterval)?
    /// 時刻つきのスクロールを始めている・最近のスクロールの歩み（離した時の速さを測る）
    private var scrollOpen = false
    private var scrollHist: [(t: TimeInterval, dx: Double, dy: Double)] = []
    /// 加速に使う均した速さ（pt/秒）
    private var smoothSpeed = 0.0
    /// 時刻つきで最後に動きを出した時刻と、「止まった」の印を送り済みか。
    /// 指が止まると iPhone は何も知らせないので、受けた側は「遅れているだけ」と見て先へ出してしまう（止めた所を数 pt 行き過ぎる）。
    /// 止まって 0.02 秒たったら、動きの無い歩みを 1 つ送って「ここで止まった」と知らせる
    private var lastMotionTime: TimeInterval = -1
    private var stopSent = true
    private var speedFresh = true
    /// この端末で揺れ（加速度計）を測っている（一度でも `jolt` が来た）
    public private(set) var pressSensing = false
    /// 揺れで押し込んでいる・押した時刻・押した時までに動いた距離・押し込みを放した後の指（タップにしない）
    private var joltPressed = false
    private var pressTime: TimeInterval = 0
    private var pressMoved = 0.0
    /// 指の本数が変わった時刻・指が最後に動いた時刻
    private var fingersChanged: TimeInterval = 0
    private var lastMoveTime: TimeInterval = -1
    private var afterClick = false
    /// 1 本指の始めの動きをまだ出していない（タップかもしれない間に止めていた）
    private var heldBack = false
    /// 置いて落ち着いた所（landSettle 秒の後の最初の歩み）。タップの揺れ・止めていた分はここから測る
    private var settleRef: (x: Double, y: Double)?
    /// 落ち着いた所から揺れの幅を越えた歩みが続いた数（2 つ続けば、わざと動かしたと見る。1 つだけの跳び＝転がりは数えない）
    private var offCount = 0
    private var confirmedMove = false
    /// 落ち着いた所からのいちばん大きいずれ（と、最後の歩みの前の値）。タップか動かしたかは、置いた時のずれと離す直前の転がりを除いて決める
    private var maxSettled = 0.0
    private var settleCand: (x: Double, y: Double)?
    /// 続けて止まっていた歩みの数（止まっていた指の急な跳びを見分ける。歩みのまばらな時は跳びと見ない）
    private var stillRun = 0
    private var lastStep = 0.0
    private var prevMaxSettled = 0.0
    /// 止まっていた指の急な跳び（次の歩みで確かめるまで出さない動き・加速を掛けた後）
    private var pendingJump: (mx: Double, my: Double, t: TimeInterval)?
    /// 指ごとの当たる面：落ち着いた大きさ・置いた時刻・押し込んだ時の大きさ。当たる面で押しているか
    private var radiusBase: [Int: Double] = [:]
    private var radiusStart: [Int: TimeInterval] = [:]
    private var pressRadius: [Int: Double] = [:]
    private var radiusPressed = false
    private var lastFastMoveTime: TimeInterval = -10
    /// 最後に揺れで押した・上げた時刻と、揺れが下がるのを待っているか
    private var lastJoltEvent: TimeInterval = -10
    private var joltQuietNeeded = false

    public init(settings: Settings = Settings()) { self.settings = settings }

    /// Mac の設定を入れる（速さ・スクロールの向きは画面の側でも使う）
    public func apply(profile: TrackpadProfile) {
        settings.profile = profile
        settings.pointerSpeed = profile.pointerSpeed
    }

    /// いま触れている指の全部（0 本＝全部離れた）
    public func update(touches: [Touch], time: TimeInterval) -> [PeerMessage] {
        settlePending(updateCore(touches: touches, time: time))
    }

    private func updateCore(touches: [Touch], time: TimeInterval) -> [PeerMessage] {
        let n = touches.count
        let c = Self.centroid(touches)
        var out: [PeerMessage] = []

        if n == 0 {
            pendingJump = nil   // 離す直前の跳び（転がり）は出さない
            out += finishGesture(time: time)
            mode = .idle
            return out
        }

        if mode == .idle {
            momentum = nil   // 触ったら慣性を止める（Mac と同じ）
            if settings.timedOutput { out.append(.scrollT(dx: 0, dy: 0, t: time, phase: ScrollPhase.touched)) }
            if n != 2 { out += flushSecondary() }   // 2 本指以外で触った：待っていた右クリックを先に出す（順番を保つ）
            begin(n: n, c: c, touches: touches, time: time)
            return out
        }

        // 指が増えた：より多い本数の動きとして始め直す（1 本でなぞっていた所に 2 本目が来たらスクロールへ）
        if n > maxFingers {
            out += release()
            out += closeScroll(time: time, flick: false)
            out += closeGestures(time: time, phase: ScrollPhase.ended)
            // 指がそろう途中（まだ止まっている）なら、触り始めの時刻は最初の指のまま
            let keepStart = maxMoved <= settings.tapMaxMovement && (mode == .one || mode == .two || mode == .three)
            let st = startTime
            begin(n: n, c: c, touches: touches, time: time)
            if keepStart { startTime = st }
            return out
        }

        // 指が減った（離す途中）：残りの指の動きでは何もしない（離し終えた時に決める）。押し込み・ドラッグは離し終えるまで押したまま
        if n < maxFingers {
            if mode == .two || mode == .three { mode = .lifting }
            out += closeGestures(time: time, phase: ScrollPhase.ended)
            lastCentroid = c
            lastTime = time
            return out
        }

        let dx = c.x - lastCentroid.x, dy = c.y - lastCentroid.y
        let dt = max(time - lastTime, 0.001)
        let wasStillFor = time - lastMoveTime
        let step = Self.dist(c, lastCentroid)
        // 落ち着いた所＝置いてから landSettle 秒の間の最後の歩み（その間に歩みが無ければ置いた所）
        if settleRef == nil {
            if time - startTime < settings.landSettle { settleCand = c }
            else { settleRef = settleCand ?? startCentroid }
        }
        if !confirmedMove, let r = settleRef {
            offCount = Self.dist(c, r) > settings.tapJitter ? offCount + 1 : 0
            if offCount >= 2 { confirmedMove = true }
        }
        prevMaxSettled = maxSettled
        maxSettled = max(maxSettled, Self.dist(c, settleRef ?? startCentroid))
        maxMoved = max(maxMoved, Self.dist(c, startCentroid))
        if step > 0.5 { lastMoveTime = time }
        let stillBefore = stillRun
        stillRun = step > 0.5 ? 0 : stillRun + 1
        lastStep = step
        let fastBefore = lastFastMoveTime
        if Self.dist(c, lastCentroid) / dt > settings.radiusMoveSpeed { lastFastMoveTime = time }
        let p = settings.profile
        let pressed = radiusPress(touches, time: time, fastBefore: fastBefore)
        if !pressed.isEmpty {
            // 押す・上げる瞬間の指の腹のずれでポインタを動かさない（Mac のトラックパッドも押してもポインタは動かない）
            lastCentroid = c; lastTime = time
            return out + pressed
        }

        switch mode {
        case .one, .dragging, .onePressed:
            // 11/27 本人「クリックだけしたつもりなのにドラッグ扱い・勝手にファイルが動く」「完璧な精度に」：
            // 前は「たたいてすぐ置いてなぞる」でもドラッグにしていた。模擬（RecognitionSimTests）で、クリックしてすぐ動かすのと
            // 指の動きが同じで、どの値でも 4 回に 1 回は取り違えた。いまは「たたいて、置いたまま震えるまで待って、動かす」だけがドラッグ
            // （本人 11/27「2 回目叩いても指を離さなかったらドラッグ状態に」）。待たずに動かせば、いつもふつうのポインタの動き
            if mode == .one, armedForDrag {
                // Mac の「ドラッグ」（タップでドラッグ）を本人が入にしている時だけは、Mac と同じく待たずになぞればドラッグ
                let macStyle = settings.profile.tapDrag && dragAllowed && !holdNotified && maxMoved > settings.dragStartMovement
                if macStyle || (holdNotified && holdRef.map { Self.dist(c, $0) > settings.dragGoMovement } == true) {
                    let r = holdRef ?? settleRef ?? startCentroid
                    pendingClick = nil   // ドラッグの 1 回目のたたきはクリックにしない（掴むだけ）
                    mode = .dragging
                    armedForDrag = false
                    heldFrom = r
                    out.append(.command(Self.dragStart))
                    out.append(.button(button: 1, down: true))
                } else if !holdNotified, maxMoved > settings.dragStartMovement {
                    armedForDrag = false   // 震えを待たずに動かした：ふつうのポインタの動き
                    out = takePending() + out   // 1 回目は 1 回のクリック（動きより先に、たたいた所で）
                }
            }
            // タップかもしれない間だけポインタを止める（たたいた時にずれない）。ドラッグを構えている時は、ダブルタップと分けるため 8pt まで止める
            let holding = mode == .one && !afterClick && (armedForDrag
                ? maxMoved <= settings.dragStartMovement
                : time - startTime < settings.tapMaxDuration && maxMoved <= settings.tapMaxMovement && !confirmedMove)
            if !holding {
                var mdx = dx, mdy = dy
                var fromRest = false
                if heldBack {
                    // 止めていた分も出す（置いた時の指の腹のずれは除く）
                    let r = heldFrom ?? settleRef ?? startCentroid
                    mdx = c.x - r.x; mdy = c.y - r.y; heldBack = false
                }
                else if wasStillFor >= 0.03, stillBefore >= 3, pendingJump == nil, step > 0.5 { fromRest = true }
                let (mx, my) = accelerate(dx: mdx, dy: mdy, dt: dt)
                if let p = pendingJump { out.append(moveMessage(p.mx, p.my, p.t)); pendingJump = nil }   // 続きが来た：跳びも本物
                if fromRest {
                    // 止まっていた指の急な跳び：次の歩みで続きと確かめるまで出さない（離す直前の転がりなら捨てる）
                    pendingJump = (mx, my, time)
                } else if mx != 0 || my != 0 { out.append(moveMessage(mx, my, time)) }
            }
        case .two, .twoScroll, .twoPinch:
            let spread = Self.spread(touches)
            if mode == .two {
                let spreadChange = abs(spread - startSpread)
                let moved = Self.dist(c, startCentroid)
                // 回す：指の動いた弧の長さ（角度 × 半径）で見る。なぞる時は 2 本が同じ向きに動くので角度は変わらない
                // 回転は角度（遊び 12 度）で決める。指の間が狭いと弧が短いので、弧の長さだけでは回しにくい
                let turn = abs(Self.angleDiff(Self.angle(touches), startAngle))
                let arc = settings.gestureOutput && p.rotate ? turn * startSpread / 2 : 0
                let rotating = arc > settings.tapMaxMovement && turn * 180 / .pi > settings.rotateThreshold
                if (spreadChange > settings.pinchThreshold || rotating) && max(spreadChange, arc) > moved { mode = .twoPinch }   // lastSpread は始めの間隔のまま（最初の 1 歩から拡大を出す）
                else if moved > settings.tapMaxMovement { mode = .twoScroll; scrollVelocity = (0, 0) }
            }
            if mode == .twoScroll {
                let sp = (dx * dx + dy * dy).squareRoot() / dt
                let gain = settings.scrollSpeed * (1 + min(sp / max(settings.scrollAccelSpeed, 1), settings.scrollAccelMax))
                let sx = dx * gain, sy = dy * gain
                if sx != 0 || sy != 0 {
                    if settings.timedOutput {
                        out.append(.scrollT(dx: sx, dy: sy, t: time, phase: scrollOpen ? ScrollPhase.changed : ScrollPhase.began))
                        scrollOpen = true
                        lastMotionTime = time; stopSent = false
                        scrollHist.append((time, sx, sy))
                        scrollHist.removeAll { $0.t < time - 0.2 }
                    } else {
                        out.append(.scroll(dx: sx, dy: sy))
                    }
                }
                let k = 0.5   // 速さはなめらかに（最後の数歩の平均に近い）
                scrollVelocity = (scrollVelocity.x * (1 - k) + sx / dt * k, scrollVelocity.y * (1 - k) + sy / dt * k)
            } else if mode == .twoPinch, settings.gestureOutput {
                out += gestureStep(touches: touches, spread: spread, time: time)
            } else if mode == .twoPinch, lastSpread > 1, spread > 1 {
                let f = spread / lastSpread
                if abs(f - 1) > 0.01 { out.append(.zoom(factor: f)); lastSpread = spread }
            }
        case .three:
            if p.threeFingerDrag {
                // Mac の「3 本指のドラッグ」：押したまま動かす
                if maxMoved > settings.tapMaxMovement {
                    mode = .threeDrag
                    out.append(.button(button: 1, down: true))
                    feedback(.press)
                    let (mx, my) = accelerate(dx: dx, dy: dy, dt: dt)
                    if mx != 0 || my != 0 { out.append(moveMessage(mx, my, time)) }
                }
            } else {
                let tx = c.x - startCentroid.x, ty = c.y - startCentroid.y
                if max(abs(tx), abs(ty)) >= settings.swipeDistance {
                    if let combo = swipeCombo(dx: tx, dy: ty) {
                        out.append(.combo(keysyms: combo))
                        feedback(.gesture)
                    } else if abs(ty) >= abs(tx), ty > 0, settings.profile.threeFingerVertSwipe {
                        out.append(.command(Self.swipeDown))   // 開いている Mission Control を閉じる（受け手が今の状態を見て決める）
                        feedback(.gesture)
                    }
                    mode = .multiDone
                }
            }
        case .threeDrag:
            let (mx, my) = accelerate(dx: dx, dy: dy, dt: dt)
            if mx != 0 || my != 0 { out.append(moveMessage(mx, my, time)) }
        case .twoPressed, .idle, .multiDone, .lifting:
            break
        }
        lastCentroid = c
        lastTime = time
        return out
    }

    /// 時間だけで決まる動き（押し込み・スクロールの慣性）。画面は 0.03〜0.1 秒ごとに呼ぶ
    /// ドラッグの始まりの印（受け手はこの次のボタンを 1 回目のクリックとして数える。前のタップと合わせてダブルクリックにしない＝窓の題の所で拡大しない）
    public static let dragStart = "dragstart"
    /// 「次のクリックは 1 回目」の印（受け手は数え直さない。ダブルクリックかどうかは SE2 が決める）
    public static let newClick = "newclick"
    /// 3 本指で下へ払った（Mac の設定で App Exposé が切の時）。受け手が Mission Control を開いていれば閉じる（11/27 本人
    /// 「三本指上でウィンドウがいっぱい出る…そこから戻るのは三本指下方向でも戻るように」）。開いていなければ何もしない
    public static let swipeDown = "swipedown"

    /// 決めるのを待っている 1 回目のたたき（離した時刻）と、続けてたたいた数
    private var pendingClick: TimeInterval?
    /// 1 回のクリックを決めるのを待っている（試験・記録用）
    public var hasPendingClick: Bool { pendingClick != nil }
    private var tapChain = 0

    private func takePending() -> [PeerMessage] {
        guard pendingClick != nil else { return [] }
        pendingClick = nil
        return [.command(Self.newClick)] + Self.click(button: 1)
    }

    /// 指の動きのあと：1 回目のたたきが、ダブルクリック・ドラッグになりうる間（2 回目を構えて置いている間）でなくなったら、先に 1 回のクリックとして出す
    private func settlePending(_ out: [PeerMessage]) -> [PeerMessage] {
        guard pendingClick != nil, mode != .idle, !(mode == .one && armedForDrag) else { return out }
        return takePending() + out
    }

    public func tick(time: TimeInterval) -> [PeerMessage] {
        // 2 回目が来ないまま待ちが過ぎた：1 回のクリック
        if let t = pendingClick, mode == .idle, time - t > settings.clickWindow { return takePending() }
        return settlePending(tickCore(time: time))
    }

    private func tickCore(time: TimeInterval) -> [PeerMessage] {
        // 止まっていた指の跳びに続きが来ないまま、指は置いたまま：本物の小さな動きとして出す
        if let p = pendingJump, time - p.t >= settings.jumpConfirm, mode == .one || mode == .dragging || mode == .onePressed {
            pendingJump = nil
            return [moveMessage(p.mx, p.my, p.t)]
        }
        // たたいた直後に置いた 2 回目を、動かさずに置いたまま：ドラッグを始める（ボタンを下ろしたまま・離すと上がる）
        // （前はここでボタンを下ろしていた。止めたまま離した時に、ダブルクリックにならず、置いた指を休めただけでも押していた）
        // いまは「掴める」の震えだけ出し、動かした時に押す（ボタンは動かすまで下ろさない＝止めて離せば何も起きない）
        if mode == .one, armedForDrag, dragAllowed, !holdNotified, maxMoved <= settings.dragStartMovement, time - startTime >= settings.dragHoldDelay {
            holdNotified = true
            holdRef = lastCentroid
            feedback(.press)
        }
        // スマートズームの 2 回目が来なかった：待っていた右クリックを出す（2 回目の 2 本指を置いている間は待つ）
        if let t0 = pendingSecondary, time - t0 > settings.smartZoomWindow,
           !((mode == .two || mode == .lifting) && maxFingers == 2 && startTime - t0 <= settings.smartZoomWindow) {
            pendingSecondary = nil
            feedback(.click)
            return Self.click(button: 2)
        }
        if settings.timedOutput, !stopSent, lastMotionTime >= 0, time - lastMotionTime >= settings.stopMarkDelay {
            stopSent = true
            switch mode {
            case .twoScroll where scrollOpen: return [.scrollT(dx: 0, dy: 0, t: time, phase: ScrollPhase.changed)]
            case .one, .dragging, .onePressed, .threeDrag: return [.moveT(dx: 0, dy: 0, t: time)]
            default: break
            }
        }
        if mode == .idle, let m = momentum {
            let dt = max(time - m.t, 0)
            let decay = exp(-dt / settings.momentumDecay)
            let vx = m.vx * decay, vy = m.vy * decay
            if (vx * vx + vy * vy).squareRoot() < 40 { momentum = nil; return [] }
            momentum = (vx, vy, time)
            return [.scroll(dx: vx * dt, dy: vy * dt)]
        }
        // 揺れで押して、動かさずに止めたまま少したった＝クリックが終わった（動かしていればドラッグのまま）
        if joltPressed, settings.pressAutoRelease > 0, mode == .onePressed || mode == .twoPressed,
           time - pressTime >= settings.pressAutoRelease, maxMoved - pressMoved <= settings.tapMaxMovement {
            lastJoltEvent = time
            return joltRelease()
        }
        // 指を止めて押し続ける＝押し込み は、当たる面が測れない端末（と予備の設定）だけ。Mac のトラックパッドは置いただけでは押さない
        guard settings.pressClick, settings.holdToPress || !pressSensing, !afterClick else { return [] }
        guard mode == .one || (mode == .two && settings.profile.secondaryClick), maxMoved <= settings.tapMaxMovement,
              time - startTime >= settings.pressDuration else { return [] }
        let b = mode == .one ? 1 : 2
        mode = mode == .one ? .onePressed : .twoPressed
        armedForDrag = false
        feedback(.press)
        return [.button(button: b, down: true)]
    }

    /// 全部の指が画面から消えた（電話が来た・アプリが裏へ回った時など）。押したままのボタンは放す
    public func cancel() -> [PeerMessage] {
        var out = release()
        if scrollOpen { out.append(.scrollT(dx: 0, dy: 0, t: lastTime, phase: ScrollPhase.cancelled)); scrollOpen = false; scrollHist = [] }
        out += closeGestures(time: lastTime, phase: ScrollPhase.cancelled)
        pendingSecondary = nil
        pendingClick = nil; tapChain = 0
        mode = .idle
        maxFingers = 0
        armedForDrag = false
        lastTapEnd = -1
        momentum = nil
        joltPressed = false
        radiusPressed = false
        pressRadius = [:]
        afterClick = false
        return out
    }

    // MARK: - 中

    private func feedback(_ f: Feedback) { onFeedback?(f) }

    /// 押したままのボタンを放す（震えも出す）
    private func release() -> [PeerMessage] {
        switch mode {
        case .dragging, .onePressed, .threeDrag: feedback(.release); return [.button(button: 1, down: false)]
        case .twoPressed: feedback(.release); return [.button(button: 2, down: false)]
        default: return []
        }
    }

    private func begin(n: Int, c: (x: Double, y: Double), touches: [Touch], time: TimeInterval) {
        speedFresh = true
        // 構え＝2 回目がダブルクリックかドラッグになりうる（ドラッグはさらに dragArmInterval 以内の時だけ）
        armedForDrag = (settings.profile.tapDrag || settings.windowsTaps) && n == 1 && maxFingers <= 1 && lastTapEnd >= 0
            && time - lastTapEnd <= (settings.confirmClicks ? settings.clickWindow : settings.dragArmInterval)
            && (settings.confirmClicks || Self.dist(c, lastTapPos) <= settings.dragArmDistance)
        // ドラッグは 2 回目が早く（dragArmInterval 以内）、同じ所（dragArmDistance 以内）の時だけ。ダブルクリックは指の所を問わない
        // （たたく間ポインタは止まっているので、2 回目の指が少しずれてもクリックの所は同じ）
        dragAllowed = armedForDrag && time - lastTapEnd <= settings.dragArmInterval && Self.dist(c, lastTapPos) <= settings.dragArmDistance
        holdNotified = false; holdRef = nil; heldFrom = nil
        // 4 本以上は何もしない（離すまで multiDone）
        mode = n == 1 ? .one : n == 2 ? .two : n == 3 ? .three : .multiDone
        startTime = time
        startCentroid = c
        lastCentroid = c
        lastTime = time
        maxMoved = 0
        maxFingers = n
        startSpread = Self.spread(touches)
        lastSpread = startSpread
        startAngle = Self.angle(touches)
        lastAngle = startAngle
        magOpen = false; rotOpen = false
        magSpread = startSpread
        joltPressed = false
        afterClick = false
        heldBack = true
        settleRef = nil; offCount = 0; confirmedMove = false; pendingJump = nil; maxSettled = 0; prevMaxSettled = 0
        settleCand = nil; stillRun = 0; lastStep = 0
        fingersChanged = time
        radiusBase = [:]; radiusStart = [:]; pressRadius = [:]; radiusPressed = false
        lastFastMoveTime = -10
        for t in touches where t.radius > 0 { radiusBase[t.id] = t.radius; radiusStart[t.id] = time }
        // 当たる面を測れる端末は、押し込みを測れる（指を止めて待つだけでは押さない）
        if settings.radiusPress, touches.contains(where: { $0.radius > 0 }) { pressSensing = true }
        joltQuietNeeded = false
        lastJoltEvent = -10   // 離して置き直した時は、すぐ押してよい（置いた直後の揺れは joltGuard で除く）
    }

    /// 本体の揺れ（重力を除いた加速度の大きさ・G）。画面は加速度計の値を 100 回/秒で渡す。
    /// 指を置いて止まっている時に一気に揺れた＝押し込み（ボタンが下りる・カチッ）。押している時にもう一度揺れた＝力を抜いた（上がる・軽いカチッ）。
    /// 押したまま動かした（ドラッグ）時は、指を離すまで押したまま
    public func jolt(_ g: Double, time: TimeInterval) -> [PeerMessage] {
        pressSensing = true
        guard settings.pressClick else { return [] }
        guard mode != .idle else { return [] }
        let p = settings.profile
        var th = settings.joltThresholds[min(max(p.clickThreshold, 0), settings.joltThresholds.count - 1)]
        // 1 回の押し込みの揺れが収まるまで（下がって、間を空けるまで）次を数えない
        if joltQuietNeeded {
            if g < th * settings.joltQuietFraction { joltQuietNeeded = false }
            return []
        }
        guard time - lastJoltEvent >= settings.joltRearm else { return [] }
        if !joltPressed {
            guard !radiusPressed, g >= th, time - fingersChanged >= settings.joltGuard, time - lastMoveTime >= settings.joltStill else { return [] }
            switch mode {
            case .one:
                joltPressed = true; pressTime = time; pressMoved = maxMoved
                joltQuietNeeded = true; lastJoltEvent = time
                mode = .onePressed; armedForDrag = false
                feedback(.press)
                return [.button(button: 1, down: true)]
            case .two where p.secondaryClick:
                joltPressed = true; pressTime = time; pressMoved = maxMoved
                joltQuietNeeded = true; lastJoltEvent = time
                mode = .twoPressed
                feedback(.press)
                return [.button(button: 2, down: true)]
            default:
                return []
            }
        }
        guard g >= th * settings.releaseFraction, time - pressTime >= settings.joltRefractory,
              time - lastMoveTime >= settings.joltStill else { return [] }
        // 押したまま動かした（ドラッグ）時は、指を離すまで押したまま
        guard maxMoved - pressMoved <= settings.tapMaxMovement else { return [] }
        joltQuietNeeded = true; lastJoltEvent = time
        return joltRelease()
    }

    /// 指の当たる面の段：置いて落ち着いた後に 1 段広がった＝押し込み（ボタンが下りる）、押した時より 1 段戻った＝力を抜いた（上がる）。
    /// 動かしている途中の広がりは押し込みにせず、落ち着いた大きさを直す。押したまま動かした（ドラッグ）時は指を離すまで押したまま
    private func radiusPress(_ touches: [Touch], time: TimeInterval, fastBefore: TimeInterval) -> [PeerMessage] {
        guard settings.radiusPress, settings.pressClick else { return [] }
        let still = time - fastBefore >= settings.radiusStill
        var rose: [Int: Double] = [:]
        var allFell = !pressRadius.isEmpty
        for t in touches where t.radius > 0 {
            guard let start = radiusStart[t.id], let base = radiusBase[t.id] else {
                radiusBase[t.id] = t.radius; radiusStart[t.id] = time; continue
            }
            if time - start < settings.radiusSettle { radiusBase[t.id] = max(base, t.radius); continue }
            if t.radius >= base + settings.radiusStep { rose[t.id] = t.radius }
            if let pr = pressRadius[t.id], t.radius > pr - settings.radiusStep { allFell = false }
        }
        if radiusPressed {
            guard allFell, maxMoved - pressMoved <= settings.tapMaxMovement else { return [] }
            for t in touches where t.radius > 0 { radiusBase[t.id] = t.radius }
            joltQuietNeeded = true; lastJoltEvent = time
            return joltRelease()
        }
        guard !rose.isEmpty, !joltPressed else { return [] }
        guard still else {
            for (id, r) in rose { radiusBase[id] = r }   // なぞりながら面が変わった：押し込みにしない
            return []
        }
        switch mode {
        case .one:
            mode = .onePressed; armedForDrag = false
        case .two where settings.profile.secondaryClick:
            mode = .twoPressed
        default:
            return []
        }
        radiusPressed = true; pressRadius = rose; pressTime = time; pressMoved = maxMoved
        joltQuietNeeded = true; lastJoltEvent = time
        feedback(.press)
        return [.button(button: mode == .onePressed ? 1 : 2, down: true)]
    }

    /// 揺れで押したボタンを上げる（クリックが終わる。その後の指の動きはポインタを動かすだけ）
    private func joltRelease() -> [PeerMessage] {
        joltPressed = false
        radiusPressed = false
        pressRadius = [:]
        if mode == .onePressed {
            mode = .one
            afterClick = true
            feedback(.release)
            return [.button(button: 1, down: false)]
        }
        if mode == .twoPressed {
            mode = .multiDone
            feedback(.release)
            return [.button(button: 2, down: false)]
        }
        return []
    }

    private func finishGesture(time: TimeInterval) -> [PeerMessage] {
        defer { maxFingers = 0 }
        // 動かしたか：置いた時の指の腹のずれ（landSettle の間）と、離す直前の 1 歩だけの転がりは数えない
        let settled = (!confirmedMove && offCount <= 1 && lastStep <= settings.tapMaxMovement) ? prevMaxSettled : maxSettled
        let still = min(maxMoved, settled) <= (armedForDrag ? settings.dragStartMovement : settings.tapMaxMovement)
        let p = settings.profile
        switch (mode, maxFingers) {
        case (.dragging, _), (.onePressed, _), (.twoPressed, _), (.threeDrag, _):
            lastTapEnd = -1
            return release()
        case (.one, _):
            // 短く触って、ほぼ動かさずに離した＝クリック（Mac の「タップでクリック」が入の時）。
            // 長く置いていた・ポインタを細かく合わせていた指を離しただけでは、クリックにしない（Mac と同じ）
            if still && time - startTime <= settings.tapClickMaxDuration && (p.tapToClick || settings.windowsTaps) && !afterClick {
                // （震えた後でも、置いてから tapClickMaxDuration 秒以内に動かさずに離した＝ダブルクリックの 2 回目を少し長く置いただけ）
                // クリックになったたたきは、少し長めでも次のダブルクリック・ドラッグの 1 回目にする（模擬で、0.25 秒を越えたたたきの後のダブルが 1% 落ちた）
                lastTapEnd = time
                lastTapPos = startCentroid
                feedback(.click)
                guard settings.confirmClicks else { return Self.click(button: 1) }
                if pendingClick != nil, armedForDrag {
                    // 2 回目のたたき：ダブルクリック（2 回をまとめて出す。受け手は 2 回目を 2 と数える）
                    tapChain = 2
                    return takePending() + Self.click(button: 1)
                }
                if armedForDrag, tapChain >= 2 {
                    // ダブルクリックのすぐ後の 3 回目（トリプルクリック）：待たずに出す
                    tapChain += 1
                    lastTapEnd = -1
                    return Self.click(button: 1)
                }
                let before = takePending()   // 念のため（ふつうは無い）
                tapChain = 1
                pendingClick = time   // 1 回か、ダブルの 1 回目か：決まるまで出さない
                return before
            }
            lastTapEnd = -1
            // 構えた 2 回目を置いたまま震えて、動かさずに離した：1 回目は 1 回のクリック（たたいてから指を休めただけ）
            return takePending()
        case (.two, 2), (.lifting, 2):
            lastTapEnd = -1
            guard still, time - startTime <= settings.twoTapMaxDuration,
                  p.secondaryClick || (settings.gestureOutput && p.smartZoom), p.tapToClick || settings.windowsTaps else {
                return flushSecondary()
            }
            // スマートズーム（Mac の設定が入の時）：2 本指で 2 回たたく。1 回目の右クリックは 2 回目を待ってから出す（Mac と同じ）
            if settings.gestureOutput, p.smartZoom {
                if let t0 = pendingSecondary, startTime - t0 <= settings.smartZoomWindow {
                    pendingSecondary = nil
                    feedback(.gesture)
                    return [.gestureT(kind: GestureKind.smartZoom, value: 0, t: time, phase: ScrollPhase.ended)]
                }
                if p.secondaryClick { pendingSecondary = time; return [] }
                pendingSecondary = time   // 右クリックは切：2 回目だけを待つ
                return []
            }
            let pending = flushSecondary()
            guard p.secondaryClick else { return pending }
            feedback(.click)
            return pending + Self.click(button: 2)
        case (.twoPinch, _):
            lastTapEnd = -1
            return flushSecondary() + closeGestures(time: time, phase: ScrollPhase.ended)
        case (.twoScroll, _):
            lastTapEnd = -1
            if settings.timedOutput { return closeScroll(time: time, flick: p.momentumScroll) }
            let v = scrollVelocity
            if p.momentumScroll, (v.x * v.x + v.y * v.y).squareRoot() >= settings.momentumMinSpeed { momentum = (v.x, v.y, time) }
            return []
        case (.three, 3), (.lifting, 3):
            lastTapEnd = -1
            guard still, p.threeFingerTapLookUp, time - startTime <= settings.pressDuration else { return [] }
            feedback(.gesture)
            return [.combo(keysyms: KeyMap.Combo.lookUp)]
        default:
            lastTapEnd = -1
            return []
        }
    }

    /// 待っていた右クリックを今すぐ出す（2 回目がたたく以外だった時）
    private func flushSecondary() -> [PeerMessage] {
        guard pendingSecondary != nil else { return [] }
        pendingSecondary = nil
        guard settings.profile.secondaryClick else { return [] }
        feedback(.click)
        return Self.click(button: 2)
    }

    /// つまむ・回すの 1 歩。拡大と回転は別々に、それぞれ少し動いてから始める（Mac と同じく同時にもできる）
    private func gestureStep(touches: [Touch], spread: Double, time: TimeInterval) -> [PeerMessage] {
        var out: [PeerMessage] = []
        let p = settings.profile
        if p.pinchZoom, spread > 1, startSpread > 1 {
            if !magOpen, abs(spread - startSpread) > settings.pinchThreshold {
                // 遊びを越えた分は、始めた歩みですぐ出す（跳ばず・取りこぼさず）
                magOpen = true; magSpread = startSpread + (spread > startSpread ? 1 : -1) * settings.pinchThreshold
                out.append(.gestureT(kind: GestureKind.magnify, value: 0, t: time, phase: ScrollPhase.began))
            }
            if magOpen, magSpread > 1 {
                let m = (spread / magSpread - 1) * settings.magnifyGain
                if m != 0 { out.append(.gestureT(kind: GestureKind.magnify, value: m, t: time, phase: ScrollPhase.changed)) }
                magSpread = spread
            }
        }
        if p.rotate {
            let a = Self.angle(touches)
            let da = Self.angleDiff(a, startAngle)
            if !rotOpen, abs(da) * 180 / .pi > settings.rotateThreshold {
                rotOpen = true; lastAngle = startAngle + (da > 0 ? 1 : -1) * settings.rotateThreshold * .pi / 180
                out.append(.gestureT(kind: GestureKind.rotate, value: 0, t: time, phase: ScrollPhase.began))
            }
            if rotOpen {
                // 画面の座標は下向きが正なので、見た目の左回りは角度が減る。Mac の回転は左回りが正
                let d = -Self.angleDiff(a, lastAngle) * 180 / .pi
                if d != 0 { out.append(.gestureT(kind: GestureKind.rotate, value: d, t: time, phase: ScrollPhase.changed)) }
                lastAngle = a
            }
        }
        return out
    }

    /// 開いている拡大・回転を閉じる
    private func closeGestures(time: TimeInterval, phase: Int) -> [PeerMessage] {
        var out: [PeerMessage] = []
        if magOpen { out.append(.gestureT(kind: GestureKind.magnify, value: 0, t: time, phase: phase)); magOpen = false }
        if rotOpen { out.append(.gestureT(kind: GestureKind.rotate, value: 0, t: time, phase: phase)); rotOpen = false }
        return out
    }

    /// ポインタの動き（時刻つきで出す相手には moveT）
    private func moveMessage(_ dx: Double, _ dy: Double, _ t: TimeInterval) -> PeerMessage {
        lastMotionTime = t; stopSent = false
        return settings.timedOutput ? .moveT(dx: dx, dy: dy, t: t) : .move(dx: dx, dy: dy)
    }

    /// 時刻つきのスクロールを閉じる。flick なら、離す前の `flickWindow` 秒の動きから速さを測って渡す（受けた側が慣性を出す）
    private func closeScroll(time: TimeInterval, flick: Bool) -> [PeerMessage] {
        guard scrollOpen else { return [] }
        scrollOpen = false
        defer { scrollHist = [] }
        guard flick, let first = scrollHist.first else {
            return [.scrollT(dx: 0, dy: 0, t: time, phase: ScrollPhase.ended)]
        }
        let w = settings.flickWindow
        let recent = scrollHist.filter { $0.t > time - w }
        let span = min(w, time - first.t + 1.0 / 120)
        guard !recent.isEmpty, span > 0 else { return [.scrollT(dx: 0, dy: 0, t: time, phase: ScrollPhase.ended)] }
        let vx = recent.reduce(0) { $0 + $1.dx } / span, vy = recent.reduce(0) { $0 + $1.dy } / span
        let fast = (vx * vx + vy * vy).squareRoot() >= settings.momentumMinSpeed
        return [.scrollT(dx: fast ? vx : 0, dy: fast ? vy : 0, t: time, phase: ScrollPhase.ended)]
    }

    /// 速さで伸ばす。均した速さ v（pt/秒）で 1 ＋ 加速 × min(v/600, 3) 倍
    func accelerate(dx: Double, dy: Double, dt: Double) -> (Double, Double) {
        let raw = (dx * dx + dy * dy).squareRoot() / dt
        let a = settings.speedSmoothing > 0 ? 1 - exp(-dt / settings.speedSmoothing) : 1
        if speedFresh { smoothSpeed = raw; speedFresh = false } else { smoothSpeed += (raw - smoothSpeed) * a }
        let v = smoothSpeed
        let gain = settings.pointerSpeed * (1 + settings.acceleration * min(v / 600, 3))
        return (dx * gain, dy * gain)
    }

    static func click(button: Int) -> [PeerMessage] {
        [.button(button: button, down: true), .button(button: button, down: false)]
    }

    /// 3 本指の向き → 同時押し（Mac と同じ：指を左へ＝右のデスクトップへ）。Mac の設定で切ってある向きは nil
    func swipeCombo(dx: Double, dy: Double) -> [UInt32]? {
        let p = settings.profile
        if abs(dy) >= abs(dx) {
            if dy < 0 { return p.threeFingerVertSwipe ? KeyMap.Combo.missionControl : nil }
            return p.threeFingerVertSwipe && p.appExposeSwipe ? KeyMap.Combo.appExpose : nil
        }
        guard p.threeFingerHorizSwipe else { return nil }
        return dx < 0 ? KeyMap.Combo.desktopRight : KeyMap.Combo.desktopLeft
    }

    static func centroid(_ t: [Touch]) -> (x: Double, y: Double) {
        guard !t.isEmpty else { return (0, 0) }
        return (t.map(\.x).reduce(0, +) / Double(t.count), t.map(\.y).reduce(0, +) / Double(t.count))
    }

    static func spread(_ t: [Touch]) -> Double {
        guard t.count >= 2 else { return 0 }
        return dist((t[0].x, t[0].y), (t[1].x, t[1].y))
    }

    /// 2 本の指を結ぶ線の向き（ラジアン）
    static func angle(_ t: [Touch]) -> Double {
        guard t.count >= 2 else { return 0 }
        let (a, b) = t[0].id < t[1].id ? (t[0], t[1]) : (t[1], t[0])
        return atan2(b.y - a.y, b.x - a.x)
    }

    /// 角度の差（−π〜π）
    static func angleDiff(_ a: Double, _ b: Double) -> Double {
        var d = a - b
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        return d
    }

    static func dist(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double)) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }
}
