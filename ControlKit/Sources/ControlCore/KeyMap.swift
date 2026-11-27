import Foundation

/// 外付けのキーボード（UIKit の UIKey：HID の用途番号・文字・修飾キー）→ X11 のキーの名前（keysym。VNC の RFB で送る値）。
/// 画面役（VNC）がこれをそのまま RoyalVNCKit へ渡す。Command・Option は標準の名前（Super_L・Alt_L）で出し、
/// Apple の画面共有（ARD）向けの付け替えは RoyalVNCKit がする（`VNCKeyCode` の commandForARD など）。
///
/// 文字のキーは、iPhone が知っている配列（JIS・US など）で作った文字（`characters`）を使う。
/// ⌘・⌃・⌥ を押している時は、修飾を外した文字（`charactersIgnoringModifiers`）にする（⌘C の C を送り、⌥ で変わった字を送らない）。
public enum KeyMap {
    public struct Modifiers: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: 1 << 0)
        public static let control = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
        public static let capsLock = Modifiers(rawValue: 1 << 4)
    }

    // MARK: keysym の名前（よく使う物）
    public enum XK {
        public static let BackSpace: UInt32 = 0xff08, Tab: UInt32 = 0xff09, Return: UInt32 = 0xff0d, Escape: UInt32 = 0xff1b
        public static let Delete: UInt32 = 0xffff, Home: UInt32 = 0xff50, Left: UInt32 = 0xff51, Up: UInt32 = 0xff52
        public static let Right: UInt32 = 0xff53, Down: UInt32 = 0xff54, Prior: UInt32 = 0xff55, Next: UInt32 = 0xff56
        public static let End: UInt32 = 0xff57, Insert: UInt32 = 0xff63, Print: UInt32 = 0xff61, Pause: UInt32 = 0xff13
        public static let Scroll_Lock: UInt32 = 0xff14, Caps_Lock: UInt32 = 0xffe5
        public static let F1: UInt32 = 0xffbe
        public static let Shift_L: UInt32 = 0xffe1, Shift_R: UInt32 = 0xffe2, Control_L: UInt32 = 0xffe3, Control_R: UInt32 = 0xffe4
        public static let Alt_L: UInt32 = 0xffe9, Alt_R: UInt32 = 0xffea, Super_L: UInt32 = 0xffeb, Super_R: UInt32 = 0xffec
        /// 日本語：英数・かな（Mac が受けるかは実機で確かめる。計画書 §3-3・§8）
        public static let Eisu_toggle: UInt32 = 0xff30, Kana_Shift: UInt32 = 0xff2e
        public static let space: UInt32 = 0x20
    }

    /// HID の用途番号（UIKeyboardHIDUsage の rawValue）
    public enum HID {
        public static let a = 0x04, z = 0x1D, digit1 = 0x1E, digit0 = 0x27
        public static let returnKey = 0x28, escape = 0x29, backspace = 0x2A, tab = 0x2B, space = 0x2C
        public static let capsLock = 0x39, f1 = 0x3A, f12 = 0x45
        public static let printScreen = 0x46, scrollLock = 0x47, pause = 0x48, insert = 0x49, home = 0x4A, pageUp = 0x4B
        public static let deleteForward = 0x4C, end = 0x4D, pageDown = 0x4E, right = 0x4F, left = 0x50, down = 0x51, up = 0x52
        public static let keypadEnter = 0x58
        public static let f13 = 0x68, f24 = 0x73
        public static let lang1 = 0x90, lang2 = 0x91
        public static let leftControl = 0xE0, leftShift = 0xE1, leftAlt = 0xE2, leftGUI = 0xE3
        public static let rightControl = 0xE4, rightShift = 0xE5, rightAlt = 0xE6, rightGUI = 0xE7
    }

    /// 文字で決まらないキー（修飾・矢印・F キーなど）
    public static func specialKeysym(usage u: Int) -> UInt32? {
        switch u {
        case HID.returnKey, HID.keypadEnter: return XK.Return
        case HID.escape: return XK.Escape
        case HID.backspace: return XK.BackSpace
        case HID.tab: return XK.Tab
        case HID.space: return XK.space
        case HID.capsLock: return XK.Caps_Lock
        case HID.f1...HID.f12: return XK.F1 + UInt32(u - HID.f1)
        case HID.f13...HID.f24: return XK.F1 + 12 + UInt32(u - HID.f13)
        case HID.printScreen: return XK.Print
        case HID.scrollLock: return XK.Scroll_Lock
        case HID.pause: return XK.Pause
        case HID.insert: return XK.Insert
        case HID.home: return XK.Home
        case HID.pageUp: return XK.Prior
        case HID.deleteForward: return XK.Delete
        case HID.end: return XK.End
        case HID.pageDown: return XK.Next
        case HID.right: return XK.Right
        case HID.left: return XK.Left
        case HID.down: return XK.Down
        case HID.up: return XK.Up
        case HID.lang1: return XK.Kana_Shift
        case HID.lang2: return XK.Eisu_toggle
        case HID.leftControl: return XK.Control_L
        case HID.rightControl: return XK.Control_R
        case HID.leftShift: return XK.Shift_L
        case HID.rightShift: return XK.Shift_R
        case HID.leftAlt: return XK.Alt_L
        case HID.rightAlt: return XK.Alt_R
        case HID.leftGUI: return XK.Super_L
        case HID.rightGUI: return XK.Super_R
        default: return nil
        }
    }

    public static func isModifier(usage u: Int) -> Bool { (HID.leftControl...HID.rightGUI).contains(u) }

    /// 1 文字 → keysym（Latin-1 はそのまま・ほかは 0x01000000 ＋符号位置。X11 の決まり）
    public static func keysym(for s: Unicode.Scalar) -> UInt32 {
        let v = s.value
        if (0x20...0x7E).contains(v) || (0xA0...0xFF).contains(v) { return v }
        return 0x0100_0000 | v
    }

    /// 1 つのキーの押下 → keysym。決まらなければ nil（送らない）
    public static func keysym(usage: Int, characters: String, charactersIgnoringModifiers: String, modifiers: Modifiers) -> UInt32? {
        if let k = specialKeysym(usage: usage) { return k }
        let chord = !modifiers.isDisjoint(with: [.control, .option, .command])
        var text = chord ? charactersIgnoringModifiers : characters
        // ⌘・⌃ と一緒の英字は小文字で送る（相手が ⇧ の押し下げを見て大文字・⌘⇧ を作る）
        if chord { text = text.lowercased() }
        if text.unicodeScalars.count == 1, let s = text.unicodeScalars.first, s.value >= 0x20, s.value != 0x7F {
            return keysym(for: s)
        }
        return usKeysym(usage: usage, shift: !chord && modifiers.contains(.shift))
    }

    /// 文字が取れなかった時の予備（US 配列）
    public static func usKeysym(usage u: Int, shift: Bool) -> UInt32? {
        if (HID.a...HID.z).contains(u) {
            let base = UInt32(0x61 + (u - HID.a))
            return shift ? base - 0x20 : base
        }
        let table: [Int: (Character, Character)] = [
            0x1E: ("1", "!"), 0x1F: ("2", "@"), 0x20: ("3", "#"), 0x21: ("4", "$"), 0x22: ("5", "%"),
            0x23: ("6", "^"), 0x24: ("7", "&"), 0x25: ("8", "*"), 0x26: ("9", "("), 0x27: ("0", ")"),
            0x2D: ("-", "_"), 0x2E: ("=", "+"), 0x2F: ("[", "{"), 0x30: ("]", "}"), 0x31: ("\\", "|"),
            0x33: (";", ":"), 0x34: ("'", "\""), 0x35: ("`", "~"), 0x36: (",", "<"), 0x37: (".", ">"), 0x38: ("/", "?"),
        ]
        guard let pair = table[u], let s = (shift ? pair.1 : pair.0).unicodeScalars.first else { return nil }
        return s.value
    }

    /// 画面の帯と 3 本指で送る同時押し（順に押して、逆順に離す）
    public enum Combo {
        public static let missionControl: [UInt32] = [XK.Control_L, XK.Up]
        public static let appExpose: [UInt32] = [XK.Control_L, XK.Down]
        public static let desktopLeft: [UInt32] = [XK.Control_L, XK.Left]
        public static let desktopRight: [UInt32] = [XK.Control_L, XK.Right]
        public static let spotlight: [UInt32] = [XK.Super_L, XK.space]
        public static let appSwitcher: [UInt32] = [XK.Super_L, XK.Tab]
        public static let inputSource: [UInt32] = [XK.Control_L, XK.space]
        public static let hide: [UInt32] = [XK.Super_L, 0x68]           // ⌘H
        public static let quit: [UInt32] = [XK.Super_L, 0x71]           // ⌘Q
        public static let paste: [UInt32] = [XK.Super_L, 0x76]          // ⌘V
        public static let lookUp: [UInt32] = [XK.Control_L, XK.Super_L, 0x64]   // ⌃⌘D（調べる。3 本指で軽く触る）
        public static let showDesktop: [UInt32] = [XK.F1 + 10]          // F11（デスクトップを表示。4 本指で広げる）
    }

    /// 同時押しの押す・離すの順（押すのは前から・離すのは後ろから）
    public static func comboEvents(_ keysyms: [UInt32]) -> [(keysym: UInt32, down: Bool)] {
        keysyms.map { ($0, true) } + keysyms.reversed().map { ($0, false) }
    }
}
