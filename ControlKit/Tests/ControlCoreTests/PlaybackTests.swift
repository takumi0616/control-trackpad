import Testing
import Foundation
@testable import ControlCore

/// 時刻つきの動きを均して流す（MotionPlayback）と、受けた側の慣性（ScrollMomentum）と、指の決まりの時刻つきの出し方。
/// 11/27 本人「本物のトラックパッドのような使用感・高級感・なめらかさ」。Bluetooth の届き方を模して、止まる枠とぶれを数で見る
@Suite struct PlaybackTests {
    /// 決まった乱数（試すたびに同じ）
    struct RNG { var s: UInt64; mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) } }

    /// 指の歩み（120 回/秒）と、Bluetooth で届く時刻（15 ミリ秒ごとにまとめて・ときどき取り直しで遅れる・順番は保つ）
    func network(_ ts: [Double], ci: Double = 0.015, retx: Double = 0.06, seed: UInt64 = 7) -> [Double] {
        var r = RNG(s: seed)
        let phase = r.next() * ci
        var last = 0.0
        return ts.map { t in
            var a = ((t + 0.002 - phase) / ci).rounded(.up) * ci + phase + 0.012 + r.next() * 0.002
            if r.next() < retx { a += ci * Double(1 + Int(r.next() * 3)) }
            last = max(last, a)
            return last + 500   // 受けた側の時計は送った側とずれている
        }
    }

    /// 等しい速さ（300pt/秒・右へ）で 2 秒なぞる。60 回/秒の書き換えで、動かない枠と 1 枠の動きのぶれを数える
    func frameStats(playback: Bool) -> (stall: Double, cv: Double, total: Double, backward: Int) {
        // 最後は指の決まりと同じく、止まって 0.02 秒後に「止まった」の印（動き 0）を送る
        let ts = (1...240).map { Double($0) / 120 } + [2.0 + 0.02]
        let arr = network(ts)
        let pb = MotionPlayback()
        var k = 0
        var outs: [Double] = []
        var frame = 500.0
        while frame < 503.0 {
            var o = 0.0
            while k < ts.count && arr[k] <= frame {
                let d = k < 240 ? 2.5 : 0
                if playback { pb.push(dx: d, dy: 0, t: ts[k], arrival: arr[k]) } else { o += d }
                k += 1
            }
            if playback { o = pb.pull(now: frame).dx }
            outs.append(o)
            frame += 1.0 / 60
        }
        // 動いている間（最初に動いた枠から、最後に動いた枠まで）を見る
        guard let a = outs.firstIndex(where: { $0 > 0 }), let b = outs.lastIndex(where: { $0 > 0 }) else { return (1, 9, 0, 0) }
        let mid = Array(outs[(a + 3)...(b - 3)])
        let stall = Double(mid.filter { $0 < 0.05 }.count) / Double(mid.count)
        let mean = mid.reduce(0, +) / Double(mid.count)
        let sd = (mid.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(mid.count)).squareRoot()
        return (stall, sd / mean, outs.reduce(0, +), outs.filter { $0 < 0 }.count)
    }

    @Test func playbackRemovesStallsAndJitter() {
        let naive = frameStats(playback: false)
        let play = frameStats(playback: true)
        // いま（届いた時にすぐ）は止まる枠が多く、1 枠の動きが大きく揺れる
        #expect(naive.stall > 0.1)
        #expect(naive.cv > 0.5)
        // 均して流すと、止まる枠はほぼ無く、1 枠の動きのぶれは 1/3 以下
        #expect(play.stall < 0.02)
        #expect(play.cv < naive.cv / 3)
        #expect(play.backward == 0)
        // 動いた量は変わらない（先に出した分を本物から返すので、合計は同じ）
        #expect(abs(play.total - 600) < 1.0)
    }

    @Test func lateSampleIsPlayedAtOnce() {
        let pb = MotionPlayback()
        for i in 1...20 { pb.push(dx: 1, dy: 0, t: Double(i) / 120, arrival: 100 + Double(i) / 120 + 0.02) }
        pb.push(dx: 0, dy: 0, t: 20.0 / 120 + 0.02, arrival: 100 + 20.0 / 120 + 0.04)   // 止まった
        var sum = 0.0
        var now = 100.0
        while now < 100.5 { sum += pb.pull(now: now).dx; now += 1.0 / 60 }
        // 流し終えた後に、ずっと前の時刻の歩みが遅れて届いた：次の枠ですぐ出す
        pb.push(dx: 5, dy: 0, t: 0.05, arrival: now)
        sum += pb.pull(now: now + 1.0 / 60).dx
        #expect(abs(sum - 25) < 0.01)
        #expect(pb.lateCount >= 1)
    }

    @Test func separateMovesAreNotStretched() {
        // 0.5 秒あけた 2 つの動き：2 つ目の始めを 1 つ目の終わりからの線にしない（ゆっくり滲み出さない）
        let pb = MotionPlayback()
        pb.push(dx: 10, dy: 0, t: 1.0, arrival: 10.02)
        pb.push(dx: 10, dy: 0, t: 1.5, arrival: 10.52)
        var outs: [(Double, Double)] = []
        var now = 10.0
        while now < 10.8 { outs.append((now, pb.pull(now: now).dx)); now += 1.0 / 60 }
        let second = outs.filter { $0.0 > 10.3 && $0.1 > 0 }
        #expect(second.count <= 3)
        #expect(abs(outs.map(\.1).reduce(0, +) - 20) < 0.01)
    }

    @Test func momentumTravelsVTauAndStops() {
        var m = ScrollMomentum()
        m.start(vx: 0, vy: 1000)
        var y = 0.0, n = 0
        while m.active && n < 600 { y += m.step(dt: 1.0 / 60).dy; n += 1 }
        // 進む量は v × τ（1000 × 0.5 = 500pt）から、止める速さぶんを引いた所
        #expect(y > 480 && y < 500)
        #expect(!m.active)
        // 書き換えの間隔がぶれても、進む量は同じ
        var m2 = ScrollMomentum(); m2.start(vx: 0, vy: 1000)
        var y2 = 0.0
        for i in 0..<400 where m2.active { y2 += m2.step(dt: i % 2 == 0 ? 0.01 : 0.023).dy }
        #expect(abs(y2 - y) < 3)
        // 遅い時は始めない
        var slow = ScrollMomentum(); slow.start(vx: 0, vy: 5)
        #expect(!slow.active)
    }

    // MARK: - 指の決まりの時刻つきの出し方

    typealias T = TrackpadEngine.Touch
    func two(_ x: Double, _ y: Double) -> [T] { [T(id: 1, x: x, y: y), T(id: 2, x: x + 60, y: y)] }
    func timedEngine() -> TrackpadEngine {
        let e = TrackpadEngine(); e.apply(profile: TrackpadProfile()); e.settings.timedOutput = true; return e
    }
    func phases(_ ms: [PeerMessage]) -> [Int] { ms.compactMap { if case let .scrollT(_, _, _, p) = $0 { return p } else { return nil } } }

    @Test func timedScrollHasPhasesAndFlickVelocity() {
        let e = timedEngine()
        var out: [PeerMessage] = []
        out += e.update(touches: two(100, 100), time: 0)
        var y = 100.0
        for i in 1...12 { y += 10; out += e.update(touches: two(100, y), time: Double(i) / 120) }
        out += e.update(touches: [], time: 12.0 / 120 + 0.005)
        let ph = phases(out)
        #expect(ph.first == ScrollPhase.touched)
        #expect(ph.contains(ScrollPhase.began) && ph.contains(ScrollPhase.changed))
        #expect(ph.last == ScrollPhase.ended)
        // 離した時の速さ（指 1200pt/秒 × 速さの上乗せ）が渡る。慣性は自分では出さない
        if case let .scrollT(_, vy, _, _) = out.last! { #expect(vy > 1000) }
        #expect(e.tick(time: 0.2).isEmpty)
        #expect(!out.contains { if case .scroll = $0 { return true } else { return false } })
    }

    @Test func timedScrollStoppedBeforeLiftHasNoFlick() {
        let e = timedEngine()
        var out: [PeerMessage] = []
        out += e.update(touches: two(100, 100), time: 0)
        var y = 100.0
        for i in 1...12 { y += 10; out += e.update(touches: two(100, y), time: Double(i) / 120) }
        // 止めてから 0.2 秒おいて離した：慣性なし（Mac と同じ）
        out += e.update(touches: [], time: 12.0 / 120 + 0.2)
        if case let .scrollT(vx, vy, _, p) = out.last! { #expect(p == ScrollPhase.ended && vx == 0 && vy == 0) } else { Issue.record("終わりが無い") }
    }

    @Test func timedMovesCarrySampleTime() {
        let e = timedEngine()
        _ = e.update(touches: [T(id: 1, x: 0, y: 0)], time: 1.0)
        let out = e.update(touches: [T(id: 1, x: 20, y: 0)], time: 1.0 + 1.0 / 120)
        #expect(out.contains { if case let .moveT(dx, _, t) = $0 { return dx > 0 && abs(t - (1.0 + 1.0 / 120)) < 1e-9 } else { return false } })
    }

    @Test func speedSmoothingKeepsGainSteadyUnderTimestampNoise() {
        // 同じ速さ（600pt/秒）でも、時刻のぶれ（±2 ミリ秒）で 1 歩ごとの速さは揺れる。均した倍率は揺れにくい
        func gains(smoothing: Double) -> [Double] {
            let e = TrackpadEngine(); e.apply(profile: TrackpadProfile()); e.settings.speedSmoothing = smoothing
            var r = RNG(s: 3)
            var out: [Double] = []
            _ = e.update(touches: [T(id: 1, x: 0, y: 0)], time: 0)
            var x = 0.0, t = 0.0
            for i in 1...120 {
                x += 5; t = Double(i) / 120 + (r.next() - 0.5) * 0.004
                for m in e.update(touches: [T(id: 1, x: x, y: 0)], time: t) { if case let .move(dx, _) = m, i > 10 { out.append(dx / 5) } }
            }
            return out
        }
        func cv(_ a: [Double]) -> Double { let m = a.reduce(0, +) / Double(a.count); return (a.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(a.count)).squareRoot() / m }
        #expect(cv(gains(smoothing: 0.025)) < cv(gains(smoothing: 0)) / 2)
    }

    @Test func stopMarkIsSentOnceAfterFingerStops() {
        let e = timedEngine()
        _ = e.update(touches: [T(id: 1, x: 0, y: 0)], time: 1.0)
        _ = e.update(touches: [T(id: 1, x: 20, y: 0)], time: 1.01)
        #expect(e.tick(time: 1.02).isEmpty)
        #expect(e.tick(time: 1.035) == [.moveT(dx: 0, dy: 0, t: 1.035)])
        #expect(e.tick(time: 1.06).isEmpty)
        // 時刻つきでない相手（17e）には送らない
        let old = TrackpadEngine(); old.apply(profile: TrackpadProfile())
        _ = old.update(touches: [T(id: 1, x: 0, y: 0)], time: 1.0)
        _ = old.update(touches: [T(id: 1, x: 20, y: 0)], time: 1.01)
        #expect(old.tick(time: 1.05).isEmpty)
    }

    @Test func capsRoundTrip() {
        #expect(PeerCaps.parse(PeerCaps.command([PeerCaps.timed])) == [PeerCaps.timed])
        #expect(PeerCaps.parse("trackpad:{}") == nil)
        let m = PeerMessage.scrollT(dx: 1, dy: 2, t: 3, phase: 4)
        #expect(PeerCodec.decode(PeerCodec.encode(m)) == m)
    }
}
