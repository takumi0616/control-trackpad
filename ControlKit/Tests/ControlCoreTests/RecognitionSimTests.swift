import Testing
import Foundation
@testable import ControlCore

/// 指の決まりの模擬（11/27 本人「クリックだけしたつもりなのにドラッグ扱いになり、勝手にファイルが動く」「ドラッグの精度が低い」
/// 「無限のシミュレーションを行ってどんな場合でも完璧に動くことを目的としてチューニングして」）。
///
/// 1 回ごとに「人」（触る長さ・指の揺れ・置いた時のずれ・離す時の転がり・たたく間）を乱数で作り、「したいこと」を 1 つ指で行う。
/// 指 → SE2 の指の決まり（TrackpadEngine・本物）→ Bluetooth の届き方（15/30 ミリ秒ごとにまとめて・ときどき取り直し）
/// → Mac の受け手（MotionPlayback と、ボタンの前に流していない動きを出す所・本物と同じ手順）→ ポインタとボタン、と流し、
/// したいことと合っているかを数える。
/// 環境変数 CTL_SIM_TRIALS で回数（既定 600／種類）、CTL_SIM_SWEEP=1 で決まりの値を総当たりして表を出す。
@Suite struct RecognitionSimTests {
    typealias T = TrackpadEngine.Touch

    // MARK: - 乱数

    struct RNG {
        var s: UInt64
        mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
        mutating func uniform(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
        mutating func normal() -> Double { let u = max(next(), 1e-12), v = next(); return (-2 * log(u)).squareRoot() * cos(2 * .pi * v) }
        mutating func logn(_ median: Double, _ sigma: Double) -> Double { median * exp(sigma * normal()) }
        mutating func chance(_ p: Double) -> Bool { next() < p }
    }

    // MARK: - 人と、したいこと

    struct Person {
        var noise: Double, land: Double, roll: Double
        var tapMedian: Double, gapMedian: Double
        var hz: Double
        init(_ r: inout RNG) {
            noise = r.uniform(0.15, 0.6)
            land = min(abs(r.normal()) * 1.8, 6)
            roll = min(abs(r.normal()) * 1.5, 6)
            tapMedian = r.uniform(0.07, 0.12)
            gapMedian = r.uniform(0.08, 0.3)   // 11/27 の Air の記録で、本人の 2 回の間は 0.4〜0.6 秒ほどの事があった（遅い人まで入れる）
            hz = r.chance(0.5) ? 120 : 60
        }
    }

    enum Intent: String, CaseIterable {
        /// clickRestMove＝クリックして、すぐ指を置いて休めてから動かす。ドラッグの指（たたいて置いたまま待って動かす）と形が同じなので、
        /// 0 にはできない。数は出し、総当たりでは軽く数える（試験では上限だけ見る）
        case click, doubleClick, twoSingles, clickThenMove, fastClickThenMove, moveThenClick, holdDrag, slowDrag, swipes, restLift, clickRestMove
        var wantsDrag: Bool { self == .holdDrag || self == .slowDrag }
        var clicks: Int { switch self { case .click, .clickThenMove, .fastClickThenMove, .moveThenClick, .clickRestMove: 1; case .doubleClick, .twoSingles: 2; default: 0 } }
    }

    /// 指 1 本の触り方の部品：置いて、待って、なぞって、止めて、離す
    struct Finger {
        var samples: [(Double, [T])] = []
        var id = 0
        mutating func touch(_ r: inout RNG, _ p: Person, at t0: Double, from p0: (Double, Double),
                            wait: Double, move v: (Double, Double) = (0, 0), moveDur: Double = 0, settle: Double = 0) -> Double {
            id += 1
            let ang = r.uniform(0, 2 * .pi), rang = r.uniform(0, 2 * .pi)
            let total = wait + moveDur + settle
            let dt = 1 / p.hz
            var t = 0.0
            var last = (p0.0, p0.1)
            while t <= total {
                var x = p0.0, y = p0.1
                // 置いた時に指の腹が広がってずれる（最初の 40 ミリ秒）
                let k = min(t / 0.04, 1)
                x += cos(ang) * p.land * k; y += sin(ang) * p.land * k
                if t > wait, moveDur > 0 {
                    let u = min((t - wait) / moveDur, 1)
                    let s = 10 * pow(u, 3) - 15 * pow(u, 4) + 6 * pow(u, 5)   // 人の手の動き（最小躍度）
                    x += v.0 * s; y += v.1 * s
                }
                x += r.normal() * p.noise; y += r.normal() * p.noise
                last = (x, y)
                samples.append((t0 + t + r.uniform(0, 0.001), [T(id: id, x: x, y: y)]))
                t += dt
            }
            // 離す直前に指が転がる（最後の 1 つ）
            samples.append((t0 + t, [T(id: id, x: last.0 + cos(rang) * p.roll, y: last.1 + sin(rang) * p.roll)]))
            samples.append((t0 + t + 0.004, []))
            return t0 + t + 0.004
        }
    }

    /// したいことを指の並びにする
    static func make(_ intent: Intent, _ r: inout RNG, _ p: Person, holdDelay: Double) -> [(Double, [T])] {
        var f = Finger()
        let start = (r.uniform(80, 240), r.uniform(150, 450))
        func tapDur() -> Double { min(max(r.logn(p.tapMedian, 0.35), 0.03), 0.3) }
        func stroke() -> (Double, Double) { let a = r.uniform(0, 2 * .pi), d = r.uniform(40, 220); return (cos(a) * d, sin(a) * d) }
        func near(_ q: (Double, Double), _ s: Double) -> (Double, Double) { (q.0 + r.normal() * s, q.1 + r.normal() * s) }
        var t = 1.0
        switch intent {
        case .click:
            _ = f.touch(&r, p, at: t, from: start, wait: tapDur())
        case .doubleClick:
            t = f.touch(&r, p, at: t, from: start, wait: tapDur())
            _ = f.touch(&r, p, at: t + max(r.logn(p.gapMedian, 0.35), 0.03), from: near(start, 6), wait: tapDur())
        case .clickThenMove, .fastClickThenMove:
            t = f.touch(&r, p, at: t, from: start, wait: tapDur())
            // クリックしてから動かし始めるまで（速い人は 0.1 秒台）。指は同じ辺りに置くことが多い
            let gap = intent == .fastClickThenMove ? r.uniform(0.06, 0.22) : max(r.logn(0.35, 0.5), 0.06)
            _ = f.touch(&r, p, at: t + gap, from: near(start, r.chance(0.5) ? 10 : 35), wait: r.uniform(0, 0.08), move: stroke(), moveDur: r.uniform(0.15, 0.5), settle: r.uniform(0.02, 0.2))
        case .moveThenClick:
            t = f.touch(&r, p, at: t, from: start, wait: r.uniform(0, 0.05), move: stroke(), moveDur: r.uniform(0.15, 0.5), settle: r.uniform(0.03, 0.25))
            _ = f.touch(&r, p, at: t + r.uniform(0.08, 0.6), from: near(start, 40), wait: tapDur())
        case .holdDrag, .slowDrag:
            // たたいて、置いたまま震え（holdDelay 秒）を感じてから動かす（感じてから動くまで 0.08〜0.8 秒）。slowDrag はゆっくり長く待つ人
            t = f.touch(&r, p, at: t, from: start, wait: tapDur())
            let react = intent == .holdDrag ? min(max(r.logn(0.2, 0.45), 0.08), 0.8) : r.uniform(0.6, 1.5)
            let hold = holdDelay + react
            _ = f.touch(&r, p, at: t + max(r.logn(p.gapMedian * 1.1, 0.35), 0.03), from: near(start, 6), wait: hold,
                        move: stroke(), moveDur: r.uniform(0.2, 0.7), settle: r.uniform(0.05, 0.25))
        case .swipes:
            // 遠くへ運ぶ：払って離してまた払う（クリックもドラッグもしない）
            for _ in 0..<Int(r.uniform(2, 5)) {
                t = f.touch(&r, p, at: t, from: near(start, 20), wait: r.uniform(0, 0.03), move: stroke(), moveDur: r.uniform(0.1, 0.35), settle: r.uniform(0, 0.05))
                t += max(r.logn(0.15, 0.5), 0.04)
            }
        case .twoSingles:
            // 1 回のクリックを 2 回（同じ所・間をあける）：ダブルクリックにしてはいけない
            t = f.touch(&r, p, at: t, from: start, wait: tapDur())
            _ = f.touch(&r, p, at: t + r.uniform(0.8, 1.6), from: near(start, 6), wait: tapDur())   // ダブルの間隔（0.6 秒）より長くあける
        case .clickRestMove:
            t = f.touch(&r, p, at: t, from: start, wait: tapDur())
            _ = f.touch(&r, p, at: t + max(r.logn(0.35, 0.5), 0.06), from: near(start, r.chance(0.5) ? 10 : 35), wait: r.uniform(0.3, 1.0),
                        move: stroke(), moveDur: r.uniform(0.15, 0.5), settle: r.uniform(0.02, 0.2))
        case .restLift:
            // ポインタを合わせて、指を置いたまま休めて離す（クリックしない）
            _ = f.touch(&r, p, at: t, from: start, wait: r.uniform(0.0, 0.05), move: (r.uniform(-15, 15), r.uniform(-15, 15)), moveDur: 0.2, settle: r.uniform(0.4, 1.5))
        }
        return f.samples
    }

    // MARK: - 流す

    struct Outcome {
        var downs = 0, ups = 0, maxCount = 0
        var movedWhilePressed = 0.0
        var dragStarts = 0
        var downErr = 0.0, upErr = 0.0, clickShift = 0.0
    }

    /// SE2 → Bluetooth → Mac の受け手（flushBeforeButton＝ボタンの前に流していない動きを出す）
    static func run(_ samples: [(Double, [T])], engine e: TrackpadEngine, r: inout RNG, flushBeforeButton: Bool) -> Outcome {
        // 1. SE2：触りの知らせと、画面の書き換え（60 回/秒）ごとの時計
        var events: [(Double, Bool, [T])] = samples.map { ($0.0, true, $0.1) }
        let end = (samples.last?.0 ?? 0) + 0.8
        var tk = r.uniform(0, 1.0 / 60)
        while tk < end { events.append((tk, false, [])); tk += 1.0 / 60 }
        events.sort { $0.0 < $1.0 }
        var sent: [(Double, PeerMessage)] = []
        for ev in events {
            let ms = ev.1 ? e.update(touches: ev.2, time: ev.0) : e.tick(time: ev.0)
            for m in ms { sent.append((ev.0, m)) }
        }
        // 2. Bluetooth：まとめて届く・ときどき取り直しで遅れる・順番は保つ（受けた側の時計は 500 秒ずれている）
        let ci = r.chance(0.5) ? 0.015 : 0.030, retx = r.uniform(0.02, 0.1), phase = r.uniform(0, ci)
        var last = 0.0
        let arrivals: [Double] = sent.map { s in
            var a = ((s.0 + 0.002 - phase) / ci).rounded(.up) * ci + phase + 0.012 + r.uniform(0, 0.002)
            if r.chance(retx) { a += ci * Double(1 + Int(r.uniform(0, 3))) }
            last = max(last, a)
            return last + 500
        }
        // 理想の位置（送った順で、ボタンより前の動きを全部足した所）
        var ideal = (0.0, 0.0)
        var idealAt: [(Double, Double)] = []
        var touchStartIdeal: [(Double, Double)] = []
        for s in sent {
            idealAt.append(ideal)
            switch s.1 {
            case let .moveT(dx, dy, _), let .move(dx, dy): ideal.0 += dx; ideal.1 += dy
            default: break
            }
        }
        _ = touchStartIdeal
        // 3. Mac の受け手（main.swift と同じ手順）
        let motion = MotionPlayback()
        var pos = (0.0, 0.0)
        var pressed = false
        var lastClick: (time: Double, pos: (Double, Double), count: Int)?
        var o = Outcome()
        var firstDownPreTouch: (Double, Double)?
        var frame = 500 + r.uniform(0, 1.0 / 60)
        var i = 0
        func move(_ dx: Double, _ dy: Double) {
            if pressed { o.movedWhilePressed += (dx * dx + dy * dy).squareRoot() }
            pos.0 += dx; pos.1 += dy
        }
        while i < sent.count || frame < arrivals.last.map({ $0 + 0.5 }) ?? 500 {
            if i < sent.count && arrivals[i] <= frame {
                let now = arrivals[i]
                switch sent[i].1 {
                case let .moveT(dx, dy, t): motion.push(dx: dx, dy: dy, t: t, arrival: now)
                case let .move(dx, dy): move(dx, dy)
                case .command(let c) where c == TrackpadEngine.dragStart: o.dragStarts += 1; lastClick = nil
                case .command(let c) where c == TrackpadEngine.newClick: lastClick = nil
                case let .button(b, down) where b == 1:
                    if flushBeforeButton { let f = motion.flush(); move(f.dx, f.dy) }
                    let err = hypot(pos.0 - idealAt[i].0, pos.1 - idealAt[i].1)
                    if down {
                        o.downs += 1
                        o.downErr = max(o.downErr, err)
                        if firstDownPreTouch == nil { firstDownPreTouch = pos }
                        var count = 1
                        if let l = lastClick, now - l.time < 0.5, hypot(pos.0 - l.pos.0, pos.1 - l.pos.1) < 8 { count = min(l.count + 1, 3) }
                        lastClick = (now, pos, count)
                        o.maxCount = max(o.maxCount, count)
                        pressed = true
                    } else if pressed {
                        o.ups += 1
                        o.upErr = max(o.upErr, err)
                        pressed = false
                    }
                default: break
                }
                i += 1
            } else {
                let m = motion.pull(now: frame)
                if m.dx != 0 || m.dy != 0 { move(m.dx, m.dy) }
                frame += 1.0 / 60
            }
        }
        if ProcessInfo.processInfo.environment["CTL_SIM_DEBUG"] == "1", o.downErr > 20, !Self.printed.value {
            Self.printed.value = true
            var lines: [String] = []
            for (k, s) in sent.enumerated() {
                lines.append(String(format: "%.4f → %.4f  ideal=(%.1f,%.1f)  %@", s.0, arrivals[k] - 500, idealAt[k].0, idealAt[k].1, "\(s.1)"))
            }
            print("★ずれの例 downErr=\(o.downErr)\n" + lines.joined(separator: "\n"))
        }
        if let f = firstDownPreTouch { o.clickShift = hypot(f.0, f.1) }   // 1 回目のクリックの所と、触る前のポインタ（原点）の差
        return o
    }

    static func engine(_ cfg: (TrackpadEngine.Settings) -> TrackpadEngine.Settings = { $0 }) -> TrackpadEngine {
        let e = TrackpadEngine()
        var prof = TrackpadProfile(); prof.tapDrag = false   // 本人の Air の値（Mac の「ドラッグ」は切・Windows のようなタップで効かせる）
        e.apply(profile: prof)
        e.settings.pressClick = false
        e.settings.timedOutput = true
        e.settings.gestureOutput = true
        e.settings.windowsTaps = true
        e.settings = cfg(e.settings)
        return e
    }

    // MARK: - 数える

    struct Tally: CustomStringConvertible {
        var n = 0, wrongDrag = 0, missedDrag = 0, wrongClicks = 0, notDouble = 0
        var downErr: [Double] = [], upErr: [Double] = [], shift: [Double] = []
        var errors: Int { wrongDrag + missedDrag + wrongClicks + notDouble }
        var why: [String: Int] = [:]
        static func p(_ a: [Double], _ q: Double) -> Double { a.isEmpty ? 0 : a.sorted()[min(a.count - 1, Int(Double(a.count) * q))] }
        var description: String {
            String(format: "n=%d 勝手なドラッグ=%d ドラッグ失敗=%d クリック数違い=%d ダブルにならない=%d | 押す位置のずれ p99=%.2f 最大=%.2f | 放す位置のずれ p99=%.2f 最大=%.2f | クリックの所のずれ p99=%.1f",
                   n, wrongDrag, missedDrag, wrongClicks, notDouble, Self.p(downErr, 0.99), downErr.max() ?? 0, Self.p(upErr, 0.99), upErr.max() ?? 0, Self.p(shift, 0.99)) + (why.isEmpty ? "" : " | 内訳 \(why.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
        }
    }

    static func simulate(_ intent: Intent, trials: Int, seed: UInt64, flush: Bool = true,
                         cfg: @escaping (TrackpadEngine.Settings) -> TrackpadEngine.Settings = { $0 }) -> Tally {
        var r = RNG(s: seed &+ UInt64(Intent.allCases.firstIndex(of: intent)!) &* 7919)
        var t = Tally()
        for _ in 0..<trials {
            let p = Person(&r)
            let e = engine(cfg)
            let samples = make(intent, &r, p, holdDelay: e.settings.dragHoldDelay)
            let o = run(samples, engine: e, r: &r, flushBeforeButton: flush)
            t.n += 1
            let dragged = o.dragStarts > 0 || o.movedWhilePressed > 2
            if intent.wantsDrag {
                // 掴んで運ぶ 1 回だけ押す（1 回目のたたきはクリックにしない）
                if !(o.downs == 1 && o.ups == 1 && o.dragStarts == 1 && o.movedWhilePressed > 20) {
                    t.missedDrag += 1
                    t.why[String(format: "downs=%d drag=%d moved=%.0f", o.downs, o.dragStarts, o.movedWhilePressed), default: 0] += 1
                }
                else { t.downErr.append(o.downErr); t.upErr.append(o.upErr) }
            } else {
                if dragged { t.wrongDrag += 1 }
                if o.downs != intent.clicks { t.wrongClicks += 1; t.why["downs=\(o.downs) count=\(o.maxCount)", default: 0] += 1 }
                if intent == .doubleClick, o.downs == 2, o.maxCount < 2 { t.notDouble += 1 }
                if intent != .doubleClick, o.maxCount >= 2 { t.notDouble += 1; t.why["1 回のつもりがダブル", default: 0] += 1 }
                if intent.clicks > 0 { t.downErr.append(o.downErr) }
                if intent == .click || intent == .doubleClick { t.shift.append(o.clickShift) }
            }
        }
        return t
    }

    final class Flag: @unchecked Sendable { var value = false }
    static let printed = Flag()

    static var trials: Int { Int(ProcessInfo.processInfo.environment["CTL_SIM_TRIALS"] ?? "") ?? 600 }

    // MARK: - 試験

    /// いまの決まりで、どの「したいこと」も取り違えない（数は記録に出す）
    @Test func everyIntentIsRecognized() {
        var lines: [String] = []
        for intent in Intent.allCases {
            let t = Self.simulate(intent, trials: Self.trials, seed: 11)
            lines.append("\(intent.rawValue): \(t)")
            if intent == .clickRestMove {
                // ドラッグの指と同じ形：ここは上限だけ（クリックから 0.3 秒以上あけて置けば起きない）
                #expect(Double(t.wrongDrag) <= Double(t.n) * 0.45, "\(intent.rawValue): \(t)")
                continue
            }
            // 勝手なドラッグ（クリックのつもりで物が動く）は 1 回も許さない
            #expect(t.wrongDrag == 0, "\(intent.rawValue): \(t)")
            #expect(Double(t.wrongClicks) <= Double(t.n) * 0.002, "\(intent.rawValue): \(t)")   // ダブルの 2 回目を 0.3 秒より長く置いた時だけ（震えて、クリックにしない）
            #expect(Double(t.notDouble) <= Double(t.n) * 0.01, "\(intent.rawValue): \(t)")   // 2 回の間が Mac のダブルクリックの間（0.5 秒）を越えた時だけ
            #expect(Double(t.missedDrag) <= Double(t.n) * 0.2, "\(intent.rawValue): \(t)")   // 1 回目と 2 回目の間が 0.4 秒を越えた時だけ（ふつうのポインタの動きになる・遅い人で多い）
            // 押す・放す位置は指の位置とぴったり（受け手の均しで 0.5pt 以上ずれない）
            #expect(Tally.p(t.downErr, 1) < 0.5, "\(intent.rawValue): \(t)")
            #expect(Tally.p(t.upErr, 1) < 0.5, "\(intent.rawValue): \(t)")
        }
        print("模擬（\(Self.trials) 回／種類）\n" + lines.joined(separator: "\n"))
    }

    /// 受け手がボタンの前に動きを出さないと（前の作り）、押す・放す位置がずれ、押した後に押す前の動きで物が動く
    @Test func flushingBeforeButtonsFixesDropPosition() {
        let old = Self.simulate(.holdDrag, trials: 300, seed: 5, flush: false)
        let new = Self.simulate(.holdDrag, trials: 300, seed: 5, flush: true)
        #expect(Tally.p(old.upErr, 0.9) > 3)
        #expect(Tally.p(new.upErr, 1) < 0.5)
    }

    /// 決まりの値の総当たり（CTL_SIM_SWEEP=1 の時だけ）。勝手なドラッグを 10 倍重く数えて、いちばん取り違えの少ない組を出す
    @Test func sweep() {
        guard ProcessInfo.processInfo.environment["CTL_SIM_SWEEP"] == "1" else { return }
        var rows: [(Double, String)] = []
        for arm in [0.3, 0.35, 0.4, 0.45, 0.5] {
            for dist in [30.0] {
                for mv in [6.0] {
                    for hold in [0.3] {
                        var wrong = 0, missed = 0, clicks = 0, dbl = 0, amb = 0
                        for intent in Intent.allCases {
                            let t = Self.simulate(intent, trials: Self.trials, seed: 23) { s in
                                var s = s; s.dragArmInterval = arm; s.dragArmDistance = dist; s.dragGoMovement = mv; s.dragHoldDelay = hold; return s
                            }
                            if intent == .clickRestMove { amb += t.wrongDrag; continue }
                            wrong += t.wrongDrag; missed += t.missedDrag; clicks += t.wrongClicks; dbl += t.notDouble
                        }
                        // 遅い震え（hold が長い）はドラッグまでの待ちが伸びる＝使いにくい：0.05 秒ごとに少し足す
                        let score = Double(wrong * 10 + missed * 3 + clicks * 3 + dbl * 3 + amb) + (hold - 0.2) * 200
                        rows.append((score, String(format: "arm=%.2f dist=%@ go=%.0f hold=%.2f → 勝手なドラッグ=%d ドラッグ失敗=%d クリック数違い=%d ダブル失敗=%d 休めてから動かしたらドラッグ=%d 点=%.0f",
                                                   arm, dist.isFinite ? String(format: "%.0f", dist) : "∞", mv, hold, wrong, missed, clicks, dbl, amb, score)))
                    }
                }
            }
        }
        print("総当たり（\(Self.trials) 回／種類・点の小さい順）\n" + rows.sorted { $0.0 < $1.0 }.prefix(25).map(\.1).joined(separator: "\n"))
    }
}
