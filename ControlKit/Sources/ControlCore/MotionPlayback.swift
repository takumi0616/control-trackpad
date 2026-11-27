import Foundation

/// 時刻つきの指の動き（送った側の時計）を、受けた側の画面の書き換えごとに均して出す。
///
/// なぜ要るか（11/27 本人「本物のトラックパッドのようななめらかさ」）：Bluetooth は 15〜30 ミリ秒ごとにまとめて届け、
/// ときどき取り直しで遅れる。届いた時にすぐ動かすと、ポインタが跳んでは止まる（模擬で 15% の枠が止まる）。
/// ここでは送った時刻で並べ直し、「遅れのばらつきの 95% が収まるだけ」待ってから、元の速さで流す。
/// 届くのが遅れて手元が足りなくなった時は、直前の速さで最大 `predict` 秒だけ先へ出し、後から来た本物から差し引く（後ろへは戻さない）。
/// 模擬（3 通りの網・40 秒の動き）：止まる枠 15% → 0.45%、ぎくしゃく 1.08 → 0.24。数は docs/03 の 06:3x の記録。
public final class MotionPlayback {
    public struct Config: Equatable, Sendable {
        /// 待つ長さ＝届く遅れのばらつきのこの割合が収まるまで
        /// 11/27 本人「なめらかだが遅れて感じる」→ 0.95 から 0.9 へ（待ちを短く、足りない分は先へ出す予測で埋める）
        public var quantile = 0.9
        public var margin = 0.002
        public var minDelay = 0.004
        public var maxDelay = 0.08
        /// 遅れを測る窓（秒）
        public var window = 2.0
        /// これより間の空いた 2 つは別の動き（前の動きの続きとして線でつながない）
        public var gap = 0.05
        /// 足りない時に先へ出す長さ（秒・0 で出さない）と、その時の速さの割り引き
        public var predict = 0.025
        public var predictScale = 0.7
        public init() {}
    }

    public let config: Config
    /// いまの待ち（秒）・時計の差（受けた時刻 − 送った時刻の小さい方）
    public private(set) var delay = 0.0
    public private(set) var offset = 0.0
    /// いま流している所（送った側の時計）
    public private(set) var playTime: Double?
    /// 遅れて来て、すぐ全部出した数（記録用）
    public private(set) var lateCount = 0

    private struct Segment { var start: Double; var end: Double; var dx: Double; var dy: Double; var done: Double }
    private var segs: [Segment] = []
    private var prevT: Double?
    private var hist: [(arrival: Double, lag: Double)] = []
    private var velocity = (x: 0.0, y: 0.0)
    private var predictedUntil = -Double.infinity
    private var debt = (x: 0.0, y: 0.0)

    public init(config: Config = Config()) { self.config = config }

    /// 最後に届いた動きの終わり（送った側の時計）
    public var lastSampleTime: Double? { prevT }
    /// 流し終えていない動きが無い
    public var isDrained: Bool { segs.isEmpty }

    public func reset() {
        segs = []; prevT = nil; hist = []; playTime = nil
        velocity = (0, 0); predictedUntil = -.infinity; debt = (0, 0)
    }

    /// 1 つ届いた（t＝送った側で指が動いた時刻・arrival＝受けた時刻）
    public func push(dx: Double, dy: Double, t: Double, arrival: Double) {
        let joined = prevT.map { t - $0 < config.gap && t > $0 } ?? false
        let start = joined ? prevT! : t - 1.0 / 120
        if dx == 0 && dy == 0 {
            velocity = (0, 0)   // 「止まった」の印：この先は出さない
        } else if joined, let p = prevT {
            let dt = t - p
            velocity = (velocity.x * 0.5 + dx / dt * 0.5, velocity.y * 0.5 + dy / dt * 0.5)
        } else { velocity = (0, 0) }
        prevT = max(prevT ?? t, t)
        if let pt = playTime, t <= pt { lateCount += 1 }
        segs.append(Segment(start: start, end: t, dx: dx, dy: dy, done: 0))
        hist.append((arrival, arrival - t))
    }

    /// 残りを全部すぐ出す（ボタンを押す・放す直前に呼ぶ）。
    /// 11/27 本人「クリックだけしたつもりなのにドラッグ扱い・勝手にファイルが動く」「ドラッグの精度が低い」：
    /// 前はボタンだけ届いてすぐ出し、動きは均すために最大 80 ミリ秒遅れて流れていた。押した後に押す前の動きが流れて物を引きずり、
    /// 放す時は最後の動きが間に合わず手前で落ちていた。ここで押す前の動きを全部出してから押す（位置は指の位置とぴったり同じ）。
    /// 先に出しすぎた分（予測）はここだけ戻す（押す位置を正しくするため）
    public func flush() -> (dx: Double, dy: Double) {
        var ox = 0.0, oy = 0.0
        for s in segs { ox += s.dx * (1 - s.done); oy += s.dy * (1 - s.done) }
        segs = []
        ox -= debt.x; oy -= debt.y
        debt = (0, 0)
        if let last = prevT {
            playTime = max(playTime ?? last, last)
            predictedUntil = max(predictedUntil, last)
        }
        velocity = (0, 0)   // 押した直後に、押す前の速さで先へ出さない（押したまま物が動く）
        return (ox, oy)
    }

    /// 画面の書き換え 1 回ぶんの動き（now＝受けた側の時計）
    public func pull(now: Double) -> (dx: Double, dy: Double) {
        hist.removeAll { $0.arrival < now - config.window }
        if hist.isEmpty {
            // しばらく何も届いていない：残りを全部出して終える
            var ox = 0.0, oy = 0.0
            for s in segs { ox += s.dx * (1 - s.done); oy += s.dy * (1 - s.done) }
            segs = []; debt = (0, 0); playTime = nil
            return (ox, oy)
        }
        let off = hist.map(\.lag).min()!
        let lates = hist.map { $0.lag - off }.sorted()
        let q = lates[min(lates.count - 1, Int(Double(lates.count) * config.quantile))]
        offset = off
        delay = min(max(q + config.margin, config.minDelay), config.maxDelay)
        var T = now - off - delay
        if let pt = playTime { T = max(T, pt) }
        playTime = T

        var ox = 0.0, oy = 0.0
        var keep: [Segment] = []
        keep.reserveCapacity(segs.count)
        for var s in segs {
            let f = s.end <= T ? 1.0 : max(0, (T - s.start) / max(s.end - s.start, 1e-6))
            if f > s.done { ox += s.dx * (f - s.done); oy += s.dy * (f - s.done); s.done = f }
            if s.done < 1 { keep.append(s) }
        }
        segs = keep

        // 先に出した分を、届いた本物から返す（同じ向きの分だけ。逆向きは返さない＝後ろへ戻さない）
        func repay(_ o: inout Double, _ d: inout Double) {
            guard d != 0, o != 0, (d > 0) == (o > 0) else { return }
            let take = min(abs(d), abs(o)) * (o > 0 ? 1 : -1)
            o -= take; d -= take
        }
        repay(&ox, &debt.x); repay(&oy, &debt.y)

        // 手元が足りない：直前の速さで少しだけ先へ
        if config.predict > 0, let last = prevT, T > last, T - last < config.predict + 1.0 / 30 {
            let a = max(last, predictedUntil), b = min(T, last + config.predict)
            if b > a {
                let px = velocity.x * (b - a) * config.predictScale, py = velocity.y * (b - a) * config.predictScale
                ox += px; oy += py; debt.x += px; debt.y += py
                predictedUntil = b
            }
        }
        // 指が止まった（「止まった」の印か、0.05 秒来ない）のに先に出しすぎた分が残る：戻す（11/27 本人「精度」。
        // 前は捨てていたので、払って止めるたびに予測の分だけ行き過ぎ、見えている所とクリックの所がずれた）
        if let last = prevT, debt.x != 0 || debt.y != 0, segs.isEmpty, velocity == (0, 0) || T - last > 0.05 {
            ox -= debt.x; oy -= debt.y; debt = (0, 0)
        }
        return (ox, oy)
    }
}

/// 指を離した後の慣性のスクロール（受けた側の画面の書き換えごとに進める）。
/// 速さは e^(−t/τ) で落ちる。τ は UIKit の「普通」の減速（1 ミリ秒ごとに 0.998 倍）と同じ 0.5 秒
public struct ScrollMomentum: Equatable, Sendable {
    public var tau = 0.5
    /// これより遅くなったら止める（pt/秒）
    public var stopSpeed = 12.0
    public private(set) var vx = 0.0
    public private(set) var vy = 0.0
    public private(set) var active = false

    public init() {}

    public mutating func start(vx: Double, vy: Double) {
        self.vx = vx; self.vy = vy
        active = (vx * vx + vy * vy).squareRoot() > stopSpeed
    }

    public mutating func stop() { active = false; vx = 0; vy = 0 }

    /// dt 秒ぶんの動き（積分の値なので、書き換えの間隔がぶれても進む量は同じ）
    public mutating func step(dt: Double) -> (dx: Double, dy: Double) {
        guard active, dt > 0 else { return (0, 0) }
        let k = exp(-dt / tau)
        let dx = vx * tau * (1 - k), dy = vy * tau * (1 - k)
        vx *= k; vy *= k
        if (vx * vx + vy * vy).squareRoot() < stopSpeed { active = false }
        return (dx, dy)
    }
}
