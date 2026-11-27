import Testing
import Foundation
@testable import ControlCore

/// 2 本指のつまむ（拡大）・回す（回転）・2 回たたく（スマートズーム）を、Mac の受け手へ本物の操作として出す（11/27 本人「ズームができない」）
@Suite struct GestureTests {
    typealias T = TrackpadEngine.Touch
    func engine(gestures: Bool = true) -> TrackpadEngine {
        let e = TrackpadEngine(); e.apply(profile: TrackpadProfile())
        e.settings.timedOutput = gestures; e.settings.gestureOutput = gestures
        return e
    }
    /// 中心 (200,200)・間隔 d・向き a（ラジアン・画面の座標）の 2 本
    func pair(_ d: Double, _ a: Double = 0, cx: Double = 200, cy: Double = 200) -> [T] {
        [T(id: 1, x: cx - cos(a) * d / 2, y: cy - sin(a) * d / 2), T(id: 2, x: cx + cos(a) * d / 2, y: cy + sin(a) * d / 2)]
    }
    func g(_ ms: [PeerMessage], _ kind: Int) -> [(v: Double, p: Int)] {
        ms.compactMap { if case let .gestureT(k, v, _, p) = $0, k == kind { return (v, p) } else { return nil } }
    }
    func clicks(_ ms: [PeerMessage], _ b: Int) -> Int { ms.filter { $0 == .button(button: b, down: true) }.count }

    @Test func pinchOpensMagnifyAndFollowsTheFingers() {
        let e = engine()
        var out = e.update(touches: pair(80), time: 0)
        for i in 1...30 { out += e.update(touches: pair(80 + Double(i) * 4), time: Double(i) / 120) }   // 80 → 200
        out += e.update(touches: [], time: 31.0 / 120)
        let m = g(out, GestureKind.magnify)
        #expect(m.first?.p == ScrollPhase.began)
        #expect(m.last?.p == ScrollPhase.ended)
        // 始めた所（閾値 18pt を越えた所）からの比が、拡大の量の積になる
        let opened = 80.0 + 18   // 遊び（18pt）を越えた所から数える
        let prod = m.filter { $0.p == ScrollPhase.changed }.reduce(1.0) { $0 * (1 + $1.v) }
        #expect(abs(prod - 200 / opened) < 0.01)
        #expect(g(out, GestureKind.rotate).isEmpty)
        #expect(!out.contains { if case .scrollT(_, _, _, let p) = $0 { return p == ScrollPhase.began } else { return false } })
    }

    @Test func pinchInGivesNegativeMagnification() {
        let e = engine()
        var out = e.update(touches: pair(200), time: 0)
        for i in 1...25 { out += e.update(touches: pair(200 - Double(i) * 4), time: Double(i) / 120) }
        let ch = g(out, GestureKind.magnify).filter { $0.p == ScrollPhase.changed }
        #expect(!ch.isEmpty && ch.allSatisfy { $0.v < 0 })
    }

    @Test func turningCounterClockwiseIsPositiveRotation() {
        let e = engine()
        var out = e.update(touches: pair(120, 0), time: 0)
        // 画面で見て左回り（画面の座標は下向きが正なので、角度は減る）に 45 度
        for i in 1...45 { out += e.update(touches: pair(120, -Double(i) * .pi / 180), time: Double(i) / 120) }
        out += e.update(touches: [], time: 0.5)
        let r = g(out, GestureKind.rotate)
        #expect(r.first?.p == ScrollPhase.began)
        #expect(r.last?.p == ScrollPhase.ended)
        let sum = r.map(\.v).reduce(0, +)
        // 12 度までは回さない（Mac と同じ遊び）→ 残りの 33 度
        #expect(abs(sum - 33) < 0.5)
        #expect(g(out, GestureKind.magnify).isEmpty)
    }

    @Test func twoFingerScrollIsNotAGesture() {
        let e = engine()
        var out = e.update(touches: pair(60), time: 0)
        for i in 1...40 { out += e.update(touches: pair(60, 0, cy: 200 + Double(i) * 5), time: Double(i) / 120) }
        out += e.update(touches: [], time: 41.0 / 120)
        #expect(!out.contains { if case .gestureT = $0 { return true } else { return false } })
        #expect(out.contains { if case .scrollT(_, _, _, let p) = $0 { return p == ScrollPhase.began } else { return false } })
    }

    @Test func doubleTwoFingerTapIsSmartZoomWithoutRightClick() {
        let e = engine()
        var out = e.update(touches: pair(60), time: 0)
        out += e.update(touches: [], time: 0.08)
        out += e.tick(time: 0.12)
        out += e.update(touches: pair(60), time: 0.2)
        out += e.update(touches: [], time: 0.27)
        out += e.tick(time: 0.7)
        #expect(g(out, GestureKind.smartZoom).count == 1)
        #expect(clicks(out, 2) == 0)
    }

    @Test func singleTwoFingerTapRightClicksAfterTheWait() {
        let e = engine()
        var out = e.update(touches: pair(60), time: 0)
        out += e.update(touches: [], time: 0.08)
        #expect(clicks(out, 2) == 0)                 // すぐには出さない（2 回目を待つ）
        out += e.tick(time: 0.3)
        #expect(clicks(out, 2) == 0)
        out += e.tick(time: 0.39)
        #expect(clicks(out, 2) == 1)
        #expect(e.tick(time: 0.5).isEmpty)
        // 1 本指で触った時は、待っていた右クリックを先に出す（順番が入れ替わらない）
        var o2 = e.update(touches: pair(60), time: 1.0)
        o2 += e.update(touches: [], time: 1.08)
        o2 += e.update(touches: [T(id: 9, x: 10, y: 10)], time: 1.15)
        #expect(clicks(o2, 2) == 1)
    }

    @Test func screenRoleKeepsImmediateRightClickAndZoomFactor() {
        let e = engine(gestures: false)
        var out = e.update(touches: pair(60), time: 0)
        out += e.update(touches: [], time: 0.08)
        #expect(clicks(out, 2) == 1)
        var z = e.update(touches: pair(80), time: 1)
        for i in 1...20 { z += e.update(touches: pair(80 + Double(i) * 4), time: 1 + Double(i) / 120) }
        #expect(z.contains { if case .zoom = $0 { return true } else { return false } })
        #expect(!z.contains { if case .gestureT = $0 { return true } else { return false } })
    }

    @Test func macSettingsTurnGesturesOff() {
        var p = TrackpadProfile.parse("TrackpadPinch=0\nTrackpadRotate=0\nTrackpadTwoFingerDoubleTapGesture=0\n")
        #expect(!p.pinchZoom && !p.rotate && !p.smartZoom)
        p = TrackpadProfile.parse("TrackpadPinch=1\nTrackpadRotate=1\nTrackpadTwoFingerDoubleTapGesture=1\n")
        #expect(p.pinchZoom && p.rotate && p.smartZoom)
        let e = TrackpadEngine(); var off = TrackpadProfile(); off.pinchZoom = false; off.smartZoom = false
        e.apply(profile: off); e.settings.timedOutput = true; e.settings.gestureOutput = true
        var out = e.update(touches: pair(80), time: 0)
        for i in 1...30 { out += e.update(touches: pair(80 + Double(i) * 4), time: Double(i) / 120) }
        #expect(g(out, GestureKind.magnify).isEmpty)
        out += e.update(touches: [], time: 1)
        // スマートズームが切なら、2 本指のタップはすぐ右クリック
        var t = e.update(touches: pair(60), time: 2)
        t += e.update(touches: [], time: 2.08)
        #expect(clicks(t, 2) == 1)
        // 古い版の覚えた設定（欄が無い）でも読める
        let old = try! JSONDecoder().decode(TrackpadProfile.self, from: Data("{\"tapToClick\":true}".utf8))
        #expect(old.pinchZoom && old.rotate && old.smartZoom)
        #expect(PeerCodec.decode(PeerCodec.encode(.gestureT(kind: 1, value: 0.05, t: 3, phase: 2))) == .gestureT(kind: 1, value: 0.05, t: 3, phase: 2))
    }

    @Test func pressClickOffNeverPressesButTapsStillClick() {
        let e = TrackpadEngine(); e.apply(profile: TrackpadProfile()); e.settings.pressClick = false
        var out: [PeerMessage] = []
        // 揺れ（強い）・当たる面の広がり・押し続け：どれも押し込みにしない
        out += e.update(touches: [T(id: 1, x: 0, y: 0, radius: 12.8)], time: 0)
        out += e.update(touches: [T(id: 1, x: 0, y: 0, radius: 12.8)], time: 0.5)
        out += e.jolt(0.08, time: 0.6)
        out += e.update(touches: [T(id: 1, x: 0, y: 0, radius: 25.7)], time: 0.8)
        out += e.tick(time: 1.5)
        #expect(clicks(out, 1) == 0)
        out += e.update(touches: [], time: 1.6)
        // 軽くたたく＝クリックは効く
        var t = e.update(touches: [T(id: 2, x: 0, y: 0)], time: 3)
        t += e.update(touches: [], time: 3.08)
        t += e.tick(time: 3.8)
        #expect(clicks(t, 1) == 1)
    }

    func moved(_ ms: [PeerMessage]) -> Double { ms.reduce(0) { if case let .move(dx, dy) = $1 { return $0 + abs(dx) + abs(dy) } else { return $0 } } }

    @Test func liftingAfterRestingOrFineAdjustIsNotAClick() {
        let e = TrackpadEngine(); e.apply(profile: TrackpadProfile()); e.settings.pressClick = false
        // 置いたまま 1 秒・動かさずに離す：クリックにしない
        var a = e.update(touches: [T(id: 1, x: 100, y: 100)], time: 0)
        a += e.update(touches: [T(id: 1, x: 100.5, y: 100)], time: 1.0)
        a += e.update(touches: [], time: 1.01)
        #expect(clicks(a, 1) == 0)
        // ゆっくり 5pt だけ合わせて離す：ポインタは動き、クリックにしない
        var b = e.update(touches: [T(id: 2, x: 100, y: 100)], time: 5)
        for i in 1...50 { b += e.update(touches: [T(id: 2, x: 100 + Double(i) * 0.1, y: 100)], time: 5 + Double(i) / 60) }
        b += e.update(touches: [], time: 6)
        #expect(clicks(b, 1) == 0)
        #expect(moved(b) > 5)
        // 速いタップ：クリックで、ポインタは動かさない
        var c = e.update(touches: [T(id: 3, x: 100, y: 100)], time: 10)
        c += e.update(touches: [T(id: 3, x: 101.5, y: 100)], time: 10.05)
        c += e.update(touches: [], time: 10.1)
        c += e.tick(time: 10.8)
        #expect(clicks(c, 1) == 1)
        #expect(moved(c) == 0)
        // 2 本指を長く置いて離す：右クリックにしない
        var d = e.update(touches: pair(60), time: 20)
        d += e.update(touches: [], time: 21)
        d += e.tick(time: 22)
        #expect(clicks(d, 2) == 0)
    }

    /// 3 本指で下へ払う（App Exposé が切）：受け手が開いている Mission Control を閉じる印を出す（11/27 本人「三本指下方向でも戻るように」）
    @Test func threeFingerSwipeDownSendsCloseMark() {
        let e = TrackpadEngine(); e.apply(profile: TrackpadProfile())
        let three: (Double) -> [T] = { y in [T(id: 1, x: 100, y: y), T(id: 2, x: 140, y: y), T(id: 3, x: 180, y: y)] }
        var out = e.update(touches: three(100), time: 0)
        for k in 1...8 { out += e.update(touches: three(100 + Double(k) * 15), time: Double(k) * 0.02) }
        out += e.update(touches: [], time: 0.3)
        #expect(out.contains(.command(TrackpadEngine.swipeDown)))
        // 上へは今までどおり Mission Control
        var up = e.update(touches: three(300), time: 5)
        for k in 1...8 { up += e.update(touches: three(300 - Double(k) * 15), time: 5 + Double(k) * 0.02) }
        up += e.update(touches: [], time: 5.3)
        #expect(up.contains(.combo(keysyms: KeyMap.Combo.missionControl)))
    }

    /// 11/27 本人「クリックだけしたつもりなのにドラッグ扱い」→ ドラッグは「たたいて、置いたまま震えるまで待って、動かす」だけ
    @Test func tapThenHoldStartsDragWithoutMoving() {
        let e = TrackpadEngine(); e.apply(profile: TrackpadProfile()); e.settings.pressClick = false
        e.settings.windowsTaps = true
        var out = e.update(touches: [T(id: 1, x: 100, y: 100)], time: 0)
        out += e.update(touches: [], time: 0.08)
        #expect(clicks(out, 1) == 0)   // 1 回か、ダブル・ドラッグの 1 回目か：決まるまで出さない
        // 2 回目を置いたまま（動かさない）：0.3 秒で震えるだけ（まだ押さない）
        var d = e.update(touches: [T(id: 2, x: 100, y: 100)], time: 0.2)
        d += e.tick(time: 0.35)
        d += e.tick(time: 0.55)
        #expect(clicks(d, 1) == 0)
        #expect(!d.contains(.command(TrackpadEngine.dragStart)))
        // 動かすと掴んで運び、離すと放す
        d += e.update(touches: [T(id: 2, x: 110, y: 100)], time: 0.6)
        #expect(d.contains(.command(TrackpadEngine.dragStart)))
        d += e.update(touches: [T(id: 2, x: 140, y: 100)], time: 0.7)
        #expect(moved(d) > 20)
        d += e.update(touches: [], time: 0.8)
        #expect(d.last == .button(button: 1, down: false))
        #expect(clicks(d, 1) == 1)   // 押したのは掴んだ 1 回だけ（1 回目のたたきはクリックにしない）
        // 2 回目もすぐ離せば、ふつうの 2 回のクリック（ダブルクリック）
        var dc = e.update(touches: [T(id: 3, x: 100, y: 100)], time: 5)
        dc += e.update(touches: [], time: 5.08)
        dc += e.update(touches: [T(id: 4, x: 100, y: 100)], time: 5.2)
        dc += e.tick(time: 5.3)
        dc += e.update(touches: [], time: 5.3)
        #expect(clicks(dc, 1) == 2)
        #expect(!dc.contains(.command(TrackpadEngine.dragStart)))
        // たたいてすぐ置いてなぞる（震えを待たない）：ポインタが動くだけ（ドラッグにしない）
        var mv = e.update(touches: [T(id: 5, x: 100, y: 100)], time: 9)
        mv += e.update(touches: [], time: 9.08)
        mv += e.update(touches: [T(id: 6, x: 100, y: 100)], time: 9.15)
        for k in 1...10 { mv += e.update(touches: [T(id: 6, x: 100 + Double(k) * 6, y: 100)], time: 9.15 + Double(k) * 0.016) }
        mv += e.update(touches: [], time: 9.4)
        #expect(clicks(mv, 1) == 1)
        #expect(!mv.contains(.command(TrackpadEngine.dragStart)))
        #expect(moved(mv) > 20)
        // 震えた後、動かさずに離した：何もしない（クリックにもしない）
        var hl = e.update(touches: [T(id: 7, x: 100, y: 100)], time: 12)
        hl += e.update(touches: [], time: 12.08)
        hl += e.update(touches: [T(id: 8, x: 100, y: 100)], time: 12.2)
        hl += e.tick(time: 12.6)
        hl += e.update(touches: [], time: 12.7)
        #expect(clicks(hl, 1) == 1)
    }
}
