import Testing
import Foundation
@testable import ControlCore

/// キーの表（計画書 §3-3）
@Suite struct KeyMapTests {
    typealias M = KeyMap.Modifiers

    @Test func specialKeys() {
        #expect(KeyMap.keysym(usage: 0x28, characters: "\r", charactersIgnoringModifiers: "\r", modifiers: []) == 0xff0d)
        #expect(KeyMap.keysym(usage: 0x29, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", modifiers: []) == 0xff1b)
        #expect(KeyMap.keysym(usage: 0x2A, characters: "\u{8}", charactersIgnoringModifiers: "\u{8}", modifiers: []) == 0xff08)
        #expect(KeyMap.keysym(usage: 0x52, characters: "", charactersIgnoringModifiers: "", modifiers: []) == 0xff52)
        #expect(KeyMap.keysym(usage: 0x3A, characters: "", charactersIgnoringModifiers: "", modifiers: []) == 0xffbe)   // F1
        #expect(KeyMap.keysym(usage: 0x45, characters: "", charactersIgnoringModifiers: "", modifiers: []) == 0xffc9)   // F12
        #expect(KeyMap.keysym(usage: 0xE3, characters: "", charactersIgnoringModifiers: "", modifiers: [.command]) == 0xffeb)  // ⌘
        #expect(KeyMap.keysym(usage: 0xE2, characters: "", charactersIgnoringModifiers: "", modifiers: [.option]) == 0xffe9)   // ⌥
        #expect(KeyMap.keysym(usage: 0x91, characters: "", charactersIgnoringModifiers: "", modifiers: []) == 0xff30)   // 英数
        #expect(KeyMap.keysym(usage: 0x90, characters: "", charactersIgnoringModifiers: "", modifiers: []) == 0xff2e)   // かな
        #expect(KeyMap.isModifier(usage: 0xE7) && !KeyMap.isModifier(usage: 0x04))
    }

    @Test func charactersFollowLayout() {
        // JIS で ⇧2 は "（iPhone が配列を知っていて characters に入る）
        #expect(KeyMap.keysym(usage: 0x1F, characters: "\"", charactersIgnoringModifiers: "2", modifiers: [.shift]) == 0x22)
        #expect(KeyMap.keysym(usage: 0x04, characters: "A", charactersIgnoringModifiers: "a", modifiers: [.shift]) == 0x41)
        // ¥（JIS）は Latin-1 のまま
        #expect(KeyMap.keysym(usage: 0x89, characters: "¥", charactersIgnoringModifiers: "¥", modifiers: []) == 0xA5)
        // Latin-1 の外は 0x01000000 ＋符号位置
        #expect(KeyMap.keysym(for: "€".unicodeScalars.first!) == 0x0100_20AC)
    }

    @Test func chordsUseUnmodifiedLowercase() {
        // ⌘C：⌥ や ⇧ で変わった字ではなく、素の c
        #expect(KeyMap.keysym(usage: 0x06, characters: "ç", charactersIgnoringModifiers: "c", modifiers: [.command, .option]) == 0x63)
        #expect(KeyMap.keysym(usage: 0x1D, characters: "Z", charactersIgnoringModifiers: "Z", modifiers: [.command, .shift]) == 0x7a)
        // ⌃ との組み合わせで制御文字になっても、素の字
        #expect(KeyMap.keysym(usage: 0x06, characters: "\u{3}", charactersIgnoringModifiers: "c", modifiers: [.control]) == 0x63)
    }

    @Test func fallbackUSTable() {
        #expect(KeyMap.keysym(usage: 0x1E, characters: "", charactersIgnoringModifiers: "", modifiers: []) == 0x31)
        #expect(KeyMap.keysym(usage: 0x1E, characters: "", charactersIgnoringModifiers: "", modifiers: [.shift]) == 0x21)
        #expect(KeyMap.keysym(usage: 0x04, characters: "", charactersIgnoringModifiers: "", modifiers: [.shift]) == 0x41)
        #expect(KeyMap.keysym(usage: 0x99, characters: "", charactersIgnoringModifiers: "", modifiers: []) == nil)
    }

    @Test func comboOrder() {
        let ev = KeyMap.comboEvents(KeyMap.Combo.missionControl)
        #expect(ev.map(\.keysym) == [0xffe3, 0xff52, 0xff52, 0xffe3])
        #expect(ev.map(\.down) == [true, true, false, false])
    }
}

/// 指の動きの表（計画書 §3-2）
@Suite struct TrackpadTests {
    typealias T = TrackpadEngine.Touch
    func one(_ x: Double, _ y: Double) -> [T] { [T(id: 1, x: x, y: y)] }
    func two(_ x: Double, _ y: Double, gap: Double = 60) -> [T] { [T(id: 1, x: x, y: y), T(id: 2, x: x + gap, y: y)] }
    func three(_ x: Double, _ y: Double) -> [T] { [T(id: 1, x: x, y: y), T(id: 2, x: x + 40, y: y), T(id: 3, x: x + 80, y: y)] }
    func four(_ x: Double, _ y: Double, r: Double = 40) -> [T] {
        [T(id: 1, x: x - r, y: y), T(id: 2, x: x + r, y: y), T(id: 3, x: x, y: y - r), T(id: 4, x: x, y: y + r)]
    }
    func engine(_ edit: (inout TrackpadProfile) -> Void = { _ in }) -> TrackpadEngine {
        var p = TrackpadProfile(); edit(&p)
        let e = TrackpadEngine(); e.apply(profile: p); return e
    }

    /// Mac の設定のまま（Windows のようなタップを切った）指の決まり
    func macOnly(_ edit: (inout TrackpadProfile) -> Void = { _ in }) -> TrackpadEngine {
        let e = engine(edit); e.settings.windowsTaps = false; return e
    }

    func run(_ e: TrackpadEngine, _ steps: [([T], Double)]) -> [PeerMessage] {
        // ドラッグの始まりの印（受け手がダブルクリックに数えないための知らせ）は、ここでは見ない
        // 1 回のクリックは、2 回目が来ないと決まってから出る：最後に指が離れていれば、待ちが過ぎた時刻の時計を足す
        var out = steps.flatMap { e.update(touches: $0.0, time: $0.1) }
        if let last = steps.last, last.0.isEmpty, e.hasPendingClick { out += e.tick(time: last.1 + max(e.settings.dragArmInterval, e.settings.doubleTapWindow) + 0.01) }
        return out.filter { $0 != .command(TrackpadEngine.dragStart) && $0 != .command(TrackpadEngine.newClick) }
    }

    @Test func tapIsLeftClickWithFeedback() {
        let e = engine()
        var fb: [TrackpadEngine.Feedback] = []
        e.onFeedback = { fb.append($0) }
        let out = run(e, [(one(100, 100), 0), (one(101, 100), 0.05), ([], 0.1)])
        #expect(out == [.button(button: 1, down: true), .button(button: 1, down: false)])
        #expect(fb == [.click])
    }

    @Test func tapToClickOffMeansNoClick() {
        let out = run(macOnly { $0.tapToClick = false }, [(one(100, 100), 0), ([], 0.1)])
        #expect(out.isEmpty)
    }

    @Test func slideMovesPointerWithAcceleration() {
        let e = engine()
        let slow = run(e, [(one(0, 0), 0), (one(10, 0), 0.1), (one(20, 0), 0.2), ([], 0.3)])
        let moves: [Double] = slow.compactMap { if case let .move(dx, _) = $0 { return dx } else { return nil } }
        #expect(!moves.isEmpty)
        #expect(!slow.contains(.button(button: 1, down: true)))
        let fast = run(engine(), [(one(0, 0), 0), (one(10, 0), 0.005), (one(20, 0), 0.01), ([], 0.3)])
        let fastMoves: [Double] = fast.compactMap { if case let .move(dx, _) = $0 { return dx } else { return nil } }
        #expect(fastMoves.reduce(0.0, +) > moves.reduce(0.0, +))
    }

    @Test func macTrackingSpeedChangesPointerSpeed() {
        var slowP = TrackpadProfile(); slowP.trackingSpeed = 0.5
        var fastP = TrackpadProfile(); fastP.trackingSpeed = 3
        #expect(fastP.pointerSpeed > slowP.pointerSpeed)
    }

    @Test func tapThenSlideDragsOnlyWhenMacDraggingIsOn() {
        let on = engine { $0.tapDrag = true }
        _ = run(on, [(one(50, 50), 0), ([], 0.08)])
        let out = run(on, [(one(50, 50), 0.2), (one(70, 50), 0.3), (one(90, 50), 0.4), ([], 0.5)])
        #expect(out.first == .button(button: 1, down: true))
        #expect(out.last == .button(button: 1, down: false))
        // Mac の「ドラッグ」が切（本人の Air の値）で、Windows のようなタップも切：ただポインタが動くだけ
        let off = macOnly()
        _ = run(off, [(one(50, 50), 0), ([], 0.08)])
        let out2 = run(off, [(one(50, 50), 0.2), (one(70, 50), 0.3), ([], 0.5)])
        #expect(!out2.contains(.button(button: 1, down: true)))
    }

    @Test func tapTwiceIsTwoClicks() {
        let out = run(engine(), [(one(50, 50), 0), ([], 0.08), (one(50, 50), 0.2), ([], 0.28)])
        #expect(out == TrackpadEngine.click(button: 1) + TrackpadEngine.click(button: 1))
    }

    @Test func slowTapStillClicks() {
        // 普通のトラックパッドのように少し長めに触って離しても、押し込みの前ならクリック（11/27 本人「クリックなどができません」）
        let e = engine()
        _ = e.update(touches: one(10, 10), time: 0)
        #expect(e.tick(time: 0.3).isEmpty)
        #expect(e.update(touches: [], time: 0.38).isEmpty)   // 2 回目が来るかを待つ
        #expect(e.tick(time: 1.1) == [.command(TrackpadEngine.newClick)] + TrackpadEngine.click(button: 1))
    }

    @Test func pressHoldsLeftButtonAndDrags() {
        let e = engine()
        var fb: [TrackpadEngine.Feedback] = []
        e.onFeedback = { fb.append($0) }
        _ = e.update(touches: one(10, 10), time: 0)
        #expect(e.tick(time: 0.2).isEmpty)
        #expect(e.tick(time: 0.45) == [.button(button: 1, down: true)])
        #expect(e.tick(time: 0.9).isEmpty)
        let moved = run(e, [(one(30, 10), 1.0), (one(50, 10), 1.1)])
        #expect(!moved.isEmpty && moved.allSatisfy { if case .move = $0 { return true } else { return false } })
        #expect(e.update(touches: [], time: 1.2) == [.button(button: 1, down: false)])
        #expect(fb == [.press, .release])
    }

    @Test func movingFingerDoesNotPress() {
        let e = engine()
        _ = run(e, [(one(0, 0), 0), (one(30, 0), 0.1)])
        #expect(e.tick(time: 0.6).isEmpty)
        #expect(!e.update(touches: [], time: 0.7).contains(.button(button: 1, down: true)))
    }

    @Test func twoFingerTapIsRightClick() {
        let out = run(engine(), [(one(100, 100), 0), (two(100, 100), 0.02), (one(160, 100), 0.1), ([], 0.12)])
        #expect(out == TrackpadEngine.click(button: 2))
        let off = run(engine { $0.secondaryClick = false }, [(two(100, 100), 0), ([], 0.1)])
        #expect(off.isEmpty)
    }

    @Test func twoFingerSlowTapAndPressAreRightButton() {
        #expect(run(engine(), [(two(100, 100), 0), ([], 0.35)]) == TrackpadEngine.click(button: 2))
        let e = engine()
        _ = e.update(touches: two(100, 100), time: 0)
        #expect(e.tick(time: 0.45) == [.button(button: 2, down: true)])
        #expect(e.update(touches: one(100, 100), time: 0.6).isEmpty)
        #expect(e.update(touches: [], time: 0.62) == [.button(button: 2, down: false)])
    }

    @Test func twoFingerSlideScrollsWithMomentum() {
        let e = engine()
        let out = run(e, [(two(100, 100), 0), (two(100, 130), 0.05), (two(100, 160), 0.1), (two(100, 190), 0.15), ([], 0.16)])
        let dys = out.compactMap { if case let .scroll(_, dy) = $0 { return dy } else { return nil } }
        #expect(dys.reduce(0, +) > 0)
        #expect(!out.contains(.button(button: 2, down: true)))
        // 離した後も少し流れる（慣性）。触ると止まる
        let after = e.tick(time: 0.2)
        #expect(after.contains { if case let .scroll(_, dy) = $0 { return dy > 0 } else { return false } })
        _ = e.update(touches: one(0, 0), time: 0.25)
        _ = e.update(touches: [], time: 0.3)
        #expect(e.tick(time: 0.35).isEmpty || !e.tick(time: 0.35).contains { if case .scroll = $0 { return true } else { return false } })
        // Mac の慣性が切：流れない
        let off = engine { $0.momentumScroll = false }
        _ = run(off, [(two(100, 100), 0), (two(100, 130), 0.05), (two(100, 160), 0.1), ([], 0.11)])
        #expect(off.tick(time: 0.15).isEmpty)
    }

    @Test func pinchZooms() {
        let out = run(engine(), [(two(100, 100, gap: 60), 0), (two(80, 100, gap: 100), 0.1), (two(60, 100, gap: 140), 0.2), ([], 0.3)])
        let fs = out.compactMap { if case let .zoom(f) = $0 { return f } else { return nil } }
        #expect(!fs.isEmpty)
        #expect(fs.reduce(1, *) > 2)
        #expect(!out.contains { if case .scroll = $0 { return true } else { return false } })
    }

    @Test func threeFingerSwipesFollowMacSettings() {
        // 本人の Air：3 本の左右＝デスクトップ・上＝Mission Control・下は切（アプリの窓を並べるは初期値で切）
        let up = run(engine(), [(three(100, 200), 0), (three(100, 150), 0.1), (three(100, 100), 0.2), ([], 0.3)])
        #expect(up == [.combo(keysyms: KeyMap.Combo.missionControl)])
        let left = run(engine(), [(three(200, 100), 0), (three(140, 100), 0.1), ([], 0.2)])
        #expect(left == [.combo(keysyms: KeyMap.Combo.desktopRight)])
        let right = run(engine(), [(three(100, 100), 0), (three(160, 100), 0.1), ([], 0.2)])
        #expect(right == [.combo(keysyms: KeyMap.Combo.desktopLeft)])
        let down = run(engine(), [(three(100, 100), 0), (three(100, 160), 0.1), ([], 0.2)])
        #expect(down == [.command(TrackpadEngine.swipeDown)])   // 開いている Mission Control を閉じる印（受け手が今の状態を見て決める）
        let downOn = run(engine { $0.appExposeSwipe = true }, [(three(100, 100), 0), (three(100, 160), 0.1), ([], 0.2)])
        #expect(downOn == [.combo(keysyms: KeyMap.Combo.appExpose)])
        // 3 本で触る：Mac で切（本人の Air）なら何もしない・入なら調べる
        #expect(run(engine(), [(three(100, 100), 0), ([], 0.15)]).isEmpty)
        #expect(run(engine { $0.threeFingerTapLookUp = true }, [(three(100, 100), 0), ([], 0.15)]) == [.combo(keysyms: KeyMap.Combo.lookUp)])
    }

    @Test func threeFingerDragWhenMacHasItOn() {
        let out = run(engine { $0.threeFingerDrag = true },
                      [(three(100, 100), 0), (three(130, 100), 0.1), (three(160, 110), 0.2), (one(160, 110), 0.25), ([], 0.3)])
        #expect(out.first == .button(button: 1, down: true))
        #expect(out.last == .button(button: 1, down: false))
        #expect(!out.contains { if case .combo = $0 { return true } else { return false } })
    }

    @Test func fourFingersDoNothing() {
        // 本人「4本指では操作しません」
        #expect(run(engine(), [(four(200, 200), 0), (four(150, 200), 0.1), ([], 0.2)]).isEmpty)
        #expect(run(engine(), [(four(200, 200, r: 40), 0), (four(200, 200, r: 70), 0.1), ([], 0.2)]).isEmpty)
        #expect(run(engine(), [(four(200, 200), 0), ([], 0.1)]).isEmpty)
    }

    @Test func cancelReleasesHeldButtons() {
        let e = engine()
        _ = run(e, [(one(50, 50), 0)])
        _ = e.tick(time: 0.5)
        #expect(e.cancel() == [.button(button: 1, down: false)])
        #expect(e.cancel().isEmpty)
        let e2 = engine()
        _ = e2.update(touches: two(100, 100), time: 0)
        _ = e2.tick(time: 0.5)
        #expect(e2.cancel() == [.button(button: 2, down: false)])
    }

    // MARK: 置いたまま一気に押し込む＝本体の揺れ（11/27 本人「圧力が一気に押し込まれたのをクリックと感知して」）

    /// 置いて落ち着いた 1 本（揺れを測っている端末）
    func rested(_ e: TrackpadEngine) {
        _ = e.update(touches: one(10, 10), time: 0)
        _ = e.jolt(0.001, time: 0.05)
    }

    @Test func joltPressClicksLikeTrackpad() {
        let e = engine()
        var fb: [TrackpadEngine.Feedback] = []
        e.onFeedback = { fb.append($0) }
        rested(e)
        #expect(e.jolt(0.005, time: 0.3).isEmpty)                        // 普通に置いているだけ
        #expect(e.jolt(0.05, time: 0.5) == [.button(button: 1, down: true)])
        #expect(e.jolt(0.04, time: 0.55).isEmpty)                        // 押し込みの揺れが続く間は数えない
        #expect(e.jolt(0.005, time: 0.6).isEmpty)
        #expect(e.tick(time: 0.9).isEmpty)
        #expect(e.tick(time: 0.97) == [.button(button: 1, down: false)]) // 止めたまま少したった＝クリックが終わる
        #expect(e.update(touches: [], time: 1.0).isEmpty)                // 押し込みでクリックした後は、タップを重ねない
        #expect(fb == [.press, .release])
    }

    @Test func joltRingingDoesNotDoubleClick() {
        // SE の記録（11/27 05:1x）：1 回の押し込みの揺れが 0.2 秒ほど続き、上げる→すぐ押すが起きてダブルクリック（文字が選ばれる）になっていた
        let e = engine()
        rested(e)
        var out: [PeerMessage] = []
        let seq: [(Double, Double)] = [(0.0292, 0.50), (0.0430, 0.55), (0.0449, 0.60), (0.0347, 0.65), (0.0069, 0.70), (0.0213, 0.76),
                                       (0.0348, 0.82), (0.0219, 0.87), (0.0100, 0.93), (0.0062, 0.99), (0.0300, 1.05)]
        for (g, t) in seq { out += e.jolt(g, time: t) }
        out += e.tick(time: 1.2)
        out += e.update(touches: [], time: 1.3)
        let downs = out.filter { $0 == .button(button: 1, down: true) }.count
        let ups = out.filter { $0 == .button(button: 1, down: false) }.count
        #expect(downs == 1 && ups == 1)
    }

    @Test func restingFingerDoesNotPressWhenSensing() {
        // Mac のトラックパッドは置いただけでは押さない：揺れを測れる端末では、止めて待っても押し込みにしない
        let e = macOnly { $0.tapToClick = false }
        rested(e)
        #expect(e.tick(time: 0.6).isEmpty)
        #expect(e.update(touches: [], time: 0.7).isEmpty)
    }

    @Test func joltRightAfterTouchOrWhileMovingIsIgnored() {
        let e = engine()
        _ = e.update(touches: one(10, 10), time: 0)
        #expect(e.jolt(0.1, time: 0.05).isEmpty)                         // 置いた時の揺れ
        _ = e.update(touches: one(40, 10), time: 0.3)
        #expect(e.jolt(0.1, time: 0.32).isEmpty)                         // なぞっている時の揺れ
        #expect(e.jolt(0.1, time: 0.5) == [.button(button: 1, down: true)])
    }

    @Test func joltPressThenMoveDragsUntilLift() {
        let e = engine()
        rested(e)
        #expect(e.jolt(0.05, time: 0.4) == [.button(button: 1, down: true)])
        let moved = run(e, [(one(40, 10), 0.5), (one(70, 10), 0.6)])
        #expect(!moved.isEmpty && moved.allSatisfy { if case .move = $0 { return true } else { return false } })
        #expect(e.jolt(0.005, time: 0.8).isEmpty)
        #expect(e.jolt(0.05, time: 0.9).isEmpty)                         // ドラッグ中に力が抜けても押したまま
        #expect(e.tick(time: 0.95).isEmpty)                              // 動かしたので、時間では上げない
        #expect(e.update(touches: [], time: 1.0) == [.button(button: 1, down: false)])
    }

    @Test func clickPressureFollowsMac() {
        // クリックの強さ「強い」：0.024G では押さない・0.03G で押す（「弱い」なら 0.017G で押す）
        let e = engine { $0.clickThreshold = 2 }
        rested(e)
        #expect(e.jolt(0.024, time: 0.3).isEmpty)
        #expect(e.jolt(0.03, time: 0.4) == [.button(button: 1, down: true)])
        let w = engine { $0.clickThreshold = 0 }
        rested(w)
        #expect(w.jolt(0.017, time: 0.3) == [.button(button: 1, down: true)])
    }

    @Test func restingNoiseFromSEDoesNotPress() {
        // SE の記録の、置いているだけの揺れ（0.006〜0.012G）では押さない
        let e = engine()
        rested(e)
        var t = 0.3
        for g in [0.0069, 0.0062, 0.0074, 0.0079, 0.0090, 0.0105, 0.0119, 0.0110, 0.0098] { #expect(e.jolt(g, time: t).isEmpty); t += 0.05 }
    }

    func r1(_ r: Double, x: Double = 10) -> [T] { [T(id: 1, x: x, y: 10, radius: r)] }

    @Test func radiusStepPressAndRelease() {
        // SE の記録（11/27 05:2x）：置いて 12.83 → 0.68 秒後に 38.48（押し込み）→ 2 秒後に 25.65（力を抜いた）
        let e = engine()
        var fb: [TrackpadEngine.Feedback] = []
        e.onFeedback = { fb.append($0) }
        _ = e.update(touches: r1(12.83), time: 0)
        #expect(e.update(touches: r1(25.65), time: 0.1).isEmpty)          // 置いた時の広がり（0.25 秒まで）
        #expect(e.update(touches: r1(38.48), time: 0.68) == [.button(button: 1, down: true)])
        #expect(e.tick(time: 1.5).isEmpty)                                 // 当たる面で押した時は、時間では上げない
        #expect(e.update(touches: r1(25.65), time: 2.7) == [.button(button: 1, down: false)])
        #expect(e.update(touches: [], time: 3.0).isEmpty)                  // 押し込みでクリックした後は、タップを重ねない
        #expect(fb == [.press, .release])
    }

    @Test func windowsTapsWorkEvenWhenMacTapSettingsAreOff() {
        // Mac の「タップでクリック」「ドラッグ」が切でも：2 回たたく＝ダブルクリック・たたいて置いたまま震えるのを待ってなぞる＝ドラッグ
        let e = engine { $0.tapToClick = false; $0.tapDrag = false }
        var out = run(e, [(one(10, 10), 0), ([], 0.08), (one(10, 10), 0.2), ([], 0.28)])
        #expect(out == TrackpadEngine.click(button: 1) + TrackpadEngine.click(button: 1))
        out = run(e, [(one(10, 10), 1.0), ([], 1.08), (one(10, 10), 1.2)])
        out += e.tick(time: 1.55)
        out += run(e, [(one(40, 10), 1.6), (one(70, 10), 1.7)])
        #expect(out.first == .button(button: 1, down: true))   // ドラッグの 1 回目のたたきはクリックにしない（掴むだけ）
        #expect(out.filter { $0 == .button(button: 1, down: true) }.count == 1)
        #expect(e.update(touches: [], time: 1.8) == [.button(button: 1, down: false)])
        // 切れば Mac の設定のまま（どちらも切＝タップは何もしない）
        let off = engine { $0.tapToClick = false; $0.tapDrag = false }
        off.settings.windowsTaps = false
        #expect(run(off, [(one(10, 10), 0), ([], 0.08)]).isEmpty)
    }

    @Test func radiusPressWithFingerShiftStillPresses() {
        // 押し込むと指の腹が広がって位置も 4pt ずれる。それでも押し込み（ポインタは動かさない）
        let e = engine()
        _ = e.update(touches: r1(12.83), time: 0)
        _ = e.update(touches: r1(12.83, x: 10.3), time: 0.3)              // 置いているだけの小さな揺れ
        #expect(e.update(touches: r1(25.65, x: 14), time: 0.66) == [.button(button: 1, down: true)])
    }

    @Test func radiusLandingAndRestingDoNotPress() {
        // 置いた時の 12.83→25.65（0.1 秒）と、そのまま置いているだけでは押さない
        let e = macOnly { $0.tapToClick = false }
        _ = e.update(touches: r1(12.83), time: 0)
        #expect(e.update(touches: r1(25.65), time: 0.09).isEmpty)
        #expect(e.update(touches: r1(25.65), time: 1.0).isEmpty)
        #expect(e.tick(time: 1.5).isEmpty)
        #expect(e.update(touches: [], time: 2.0).isEmpty)
    }

    @Test func radiusChangeWhileMovingIsNotAPress() {
        let e = engine()
        _ = e.update(touches: r1(12.83), time: 0)
        _ = e.update(touches: r1(12.83, x: 40), time: 0.4)
        let out = e.update(touches: r1(25.65, x: 70), time: 0.45)          // なぞりながら面が広がった
        #expect(!out.contains(.button(button: 1, down: true)))
        #expect(e.update(touches: r1(25.65, x: 70), time: 0.8).isEmpty)    // 止めても、広がったままでは押さない
        #expect(e.update(touches: r1(38.48, x: 70), time: 1.0) == [.button(button: 1, down: true)])   // さらに 1 段＝押し込み
    }

    @Test func radiusPressThenMoveDragsUntilLift() {
        let e = engine()
        _ = e.update(touches: r1(12.83), time: 0)
        #expect(e.update(touches: r1(25.65), time: 0.5) == [.button(button: 1, down: true)])
        _ = e.update(touches: r1(25.65, x: 40), time: 0.6)
        _ = e.update(touches: r1(12.83, x: 70), time: 0.7)                 // 動かした後に力が抜けても押したまま
        #expect(e.update(touches: [], time: 0.8) == [.button(button: 1, down: false)])
    }

    @Test func twoFingerRadiusPressIsRightButton() {
        let e = engine()
        _ = e.update(touches: [T(id: 1, x: 10, y: 10, radius: 12.83), T(id: 2, x: 70, y: 10, radius: 12.83)], time: 0)
        #expect(e.update(touches: [T(id: 1, x: 10, y: 10, radius: 25.65), T(id: 2, x: 70, y: 10, radius: 12.83)], time: 0.5) == [.button(button: 2, down: true)])
        #expect(e.update(touches: [T(id: 1, x: 10, y: 10, radius: 12.83), T(id: 2, x: 70, y: 10, radius: 12.83)], time: 0.9) == [.button(button: 2, down: false)])
    }

    @Test func twoFingerJoltIsRightButton() {
        let e = engine()
        _ = e.update(touches: two(10, 10), time: 0)
        #expect(e.jolt(0.05, time: 0.3) == [.button(button: 2, down: true)])
        #expect(e.jolt(0.005, time: 0.4).isEmpty)
        #expect(e.jolt(0.05, time: 0.65) == [.button(button: 2, down: false)])   // 揺れが収まってからの、もう一度の揺れ＝力を抜いた
        #expect(e.update(touches: [], time: 0.7).isEmpty)
    }

}

@Suite struct TrackpadProfileTests {
    @Test func parsesMacDefaults() {
        // 本人の Air で TrackpadProfile.readCommand を打った出力（11/27）
        let air = """
        Clicking=1
        Dragging=0
        TrackpadThreeFingerDrag=0
        TrackpadThreeFingerHorizSwipeGesture=2
        TrackpadThreeFingerVertSwipeGesture=2
        TrackpadThreeFingerTapGesture=0
        TrackpadRightClick=1
        TrackpadMomentumScroll=1
        scaling=2.5
        natural=
        appexpose=
        """
        let p = TrackpadProfile.parse(air)
        #expect(p == TrackpadProfile())
        let q = TrackpadProfile.parse("Clicking=0\nTrackpadThreeFingerDrag=1\nTrackpadThreeFingerTapGesture=2\nnatural=0\nscaling=0.6875\nappexpose=1\n")
        #expect(!q.tapToClick && q.threeFingerDrag && q.threeFingerTapLookUp && !q.naturalScroll && q.appExposeSwipe)
        #expect(abs(q.trackingSpeed - 0.6875) < 1e-9)
        #expect(TrackpadProfile.fromCommand(q.command) == q)
        #expect(TrackpadProfile.fromCommand("use") == nil)
        // クリックの強さ・強めのクリック・静音クリック（本人の Air は 中・入・切）
        let c = TrackpadProfile.parse("FirstClickThreshold=1\nForceSuppressed=0\nActuationStrength=\nforceclick=1\n")
        #expect(c.clickThreshold == 1 && c.forceClick && !c.silentClicking)
        let d = TrackpadProfile.parse("FirstClickThreshold=2\nForceSuppressed=1\nActuationStrength=0\n")
        #expect(d.clickThreshold == 2 && !d.forceClick && d.silentClicking)
        // 前の版の形（新しい欄が無い）でも読める
        let old = #"trackpad:{"tapToClick":false,"tapDrag":false,"threeFingerDrag":false,"threeFingerHorizSwipe":true,"threeFingerVertSwipe":true,"appExposeSwipe":false,"threeFingerTapLookUp":false,"secondaryClick":true,"momentumScroll":true,"naturalScroll":true,"trackingSpeed":1}"#
        let o = TrackpadProfile.fromCommand(old)
        #expect(o != nil && o?.tapToClick == false && o?.clickThreshold == 1)
    }
}
