import Testing
import Foundation
@testable import ControlCore

/// 指の動きの知らせ → 画面共有の入力（計画書 §9：位置は画面役が持ち、差分を受ける）
@Suite struct RemoteInputTests {
    @Test func moveIsClampedAndScaled() {
        let m = RemoteInputMapper(width: 2880, height: 1800)   // Retina の框 → 1 ポイント 2 画素
        #expect(m.pixelsPerPoint == 2)
        #expect(m.pointer.x == 1440 && m.pointer.y == 900)
        #expect(m.apply(.move(dx: 10, dy: -5)) == [.move(x: 1460, y: 890)])
        // 端で止まる
        #expect(m.apply(.move(dx: 99999, dy: 99999)) == [.move(x: 2879, y: 1799)])
        #expect(m.apply(.move(dx: -99999, dy: -99999)) == [.move(x: 0, y: 0)])
        // 小さい框は等倍
        let s = RemoteInputMapper(width: 800, height: 600)
        #expect(s.pixelsPerPoint == 1)
    }

    @Test func resizeKeepsPointerInside() {
        let m = RemoteInputMapper(width: 2000, height: 1000)
        _ = m.moveTo(x: 1900, y: 900)
        m.resize(width: 1000, height: 500)
        #expect(m.pointer.x == 999 && m.pointer.y == 499)
        // 框がまだ無い所から初めて大きさが分かった時は、真ん中に置く
        let n = RemoteInputMapper()
        n.resize(width: 1440, height: 900)
        #expect(n.pointer.x == 720 && n.pointer.y == 450)
    }

    @Test func buttonsUsePointerAndRelease() {
        let m = RemoteInputMapper(width: 100, height: 100)
        #expect(m.apply(.button(button: 1, down: true)) == [.button(1, down: true, x: 50, y: 50)])
        _ = m.apply(.key(keysym: KeyMap.XK.Shift_L, down: true))
        #expect(m.apply(.button(button: 7, down: true)) == [])   // 知らないボタンは無視
        #expect(m.releaseAll() == [.button(1, down: false, x: 50, y: 50), .key(KeyMap.XK.Shift_L, down: false)])
        #expect(m.releaseAll() == [])
    }

    @Test func naturalScroll() {
        var st = RemoteInputMapper.Settings(); st.pointsPerWheelStep = 10
        let m = RemoteInputMapper(width: 100, height: 100, settings: st)
        // 指を下へ 25 → 自然な向きは上へ 2 段（残り 0.5 段は持ち越し）
        #expect(m.apply(.scroll(dx: 0, dy: 25)) == [.wheel(.up, steps: 2, x: 50, y: 50)])
        #expect(m.apply(.scroll(dx: 0, dy: 5)) == [.wheel(.up, steps: 1, x: 50, y: 50)])
        #expect(m.apply(.scroll(dx: 0, dy: 3)) == [])
        // 従来の向き
        st.naturalScroll = false
        let t = RemoteInputMapper(width: 100, height: 100, settings: st)
        #expect(t.apply(.scroll(dx: 0, dy: 20)) == [.wheel(.down, steps: 2, x: 50, y: 50)])
        #expect(t.apply(.scroll(dx: 30, dy: 0)) == [.wheel(.right, steps: 3, x: 50, y: 50)])
        // 一度に大きく飛ばない
        #expect(t.apply(.scroll(dx: 0, dy: 10_000)) == [.wheel(.down, steps: 30, x: 50, y: 50)])
    }

    @Test func comboPressesThenReleasesInReverse() {
        let m = RemoteInputMapper()
        #expect(m.apply(.combo(keysyms: KeyMap.Combo.spotlight)) == [
            .key(KeyMap.XK.Super_L, down: true), .key(KeyMap.XK.space, down: true),
            .key(KeyMap.XK.space, down: false), .key(KeyMap.XK.Super_L, down: false),
        ])
    }

    @Test func textTypesAsciiAndPastesJapanese() {
        let m = RemoteInputMapper()
        #expect(m.apply(.text("a\n")) == [.key(0x61, down: true), .key(0x61, down: false),
                                          .key(KeyMap.XK.Return, down: true), .key(KeyMap.XK.Return, down: false)])
        // 日本語はまとめて貼り付け・前後の ASCII はキー
        #expect(m.apply(.text("x日本語y")) == [
            .key(0x78, down: true), .key(0x78, down: false),
            .paste("日本語"),
            .key(0x79, down: true), .key(0x79, down: false),
        ])
        #expect(RemoteInputMapper.typingKeysym("é") == nil)   // Latin-1 でも ASCII の外は貼り付け
        #expect(m.apply(.composing("にほ")) == [])           // 変換の途中は送らない
    }
}
