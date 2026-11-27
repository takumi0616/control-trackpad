#if os(iOS)
import SwiftUI
import UIKit
import ControlCore

/// アプリ全体の持ち物（接続先・鍵・相手の鍵の覚え・設定）。画面はこれを環境から読む。
@MainActor
public final class ControlModel: ObservableObject {
    public let secrets: SecretStore
    public let hosts: HostStore
    public let keys: KeyStore
    public let knownHosts: KnownHostsStore

    /// 初めての相手の鍵を見せて決めてもらう（画面の確認が答えるまで、ssh の接続は待つ）
    @Published var hostKeyPrompt: HostKeyPrompt?
    private var hostKeyAnswer: CheckedContinuation<Bool, Never>?

    /// 設定の名前（画面の @AppStorage で読む。端末に覚える）
    enum Pref {
        static let termFont = "ctl_term_font"          // 端末の字の大きさ（既定 13）
        /// ポインタの速さの倍率（既定 1.0＝Mac の「軌跡の速さ」のまま）。11/27 から Mac の設定に掛ける倍率にした
        static let padSpeedScale = "ctl_pad_speed_scale"
        static let padAccel = "ctl_pad_accel"          // 加速（既定 1.0）
        static let scrollSpeed = "ctl_scroll_speed"    // スクロールの速さ（既定 1.0）
        /// 指を止めて押し続けても押し込みにする（予備・既定 切。一気に押し込んだ揺れを拾えない時のため）
        static let holdToPress = "ctl_hold_to_press"
        /// 押し込みでクリック（既定 切。11/27 本人「押し込みが過敏」「押し込みでクリックになる機能はやめて」）
        static let pressClick = "ctl_press_click"
        /// 画面役のポインタの大きさ（Mac の比のままを 1 とした倍率。11/27 本人「17e の画面のマウスカーソルがデカくて使いづらい」）
        static let cursorScale = "ctl_cursor_scale"
        /// ダブルクリックの間隔（秒・離してから 2 回目に触るまで。1 回のクリックはこの分遅れて効く）
        static let doubleTapWindow = "ctl_double_tap_window"
        /// 2 台の線を Bluetooth で先に試す（既定 入。切ると Wi-Fi だけ。11/27 本人「Bluetooth を作る」）
        static let preferBluetooth = "ctl_prefer_bluetooth"
        /// Windows のようなタップ（既定 入。Mac の「タップでクリック」「ドラッグ」が切でも、タップ・2 回・たたいてなぞるを効かせる）
        static let windowsTaps = "ctl_windows_taps"
        // スクロールの向き・タップでクリック・3 本指などは、つないだ Mac の設定に合わせる（この iPhone では決めない）

        /// この iPhone だけで決める物（速さの倍率・加速・スクロールの速さ）を指の決まりに入れる
        static func applyLocal(to s: inout TrackpadEngine.Settings, profile: TrackpadProfile) {
            let d = UserDefaults.standard
            s.pointerSpeed = profile.pointerSpeed * (d.object(forKey: padSpeedScale) as? Double ?? 1.0)
            s.acceleration = d.object(forKey: padAccel) as? Double ?? 1.0
            s.scrollSpeed = d.object(forKey: scrollSpeed) as? Double ?? 1.0
            s.pressClick = d.object(forKey: pressClick) as? Bool ?? false
            s.holdToPress = d.bool(forKey: holdToPress)
            s.windowsTaps = d.object(forKey: windowsTaps) as? Bool ?? true
            s.doubleTapWindow = d.object(forKey: doubleTapWindow) as? Double ?? TrackpadEngine.Settings().doubleTapWindow
        }
    }

    public init(secrets: SecretStore? = nil, directory: URL? = nil) {
        let s = secrets ?? KeychainSecretStore(service: Bundle.main.bundleIdentifier ?? "net.personalcast.control")
        self.secrets = s
        self.hosts = HostStore(secrets: s, directory: directory)
        self.keys = KeyStore(secrets: s, directory: directory)
        self.knownHosts = KnownHostsStore(directory: directory)
        if directory == nil, let spec = UserDefaults.standard.string(forKey: "CTL_ADD_HOST") {
            hosts.addFromLaunchArgument(spec)   // 入れる時の起動の引数で接続先を足す（HostStore.addFromLaunchArgument）
        }
    }

    /// ssh の接続から呼ばれる：初めての相手の鍵を見せ、本人が「信頼する」を押すまで待つ
    nonisolated func confirmHostKey(_ p: HostKeyPrompt) async -> Bool {
        await withCheckedContinuation { c in
            Task { @MainActor in
                // 前の問いが残っていれば「信頼しない」で閉じる
                self.hostKeyAnswer?.resume(returning: false)
                self.hostKeyAnswer = c
                self.hostKeyPrompt = p
            }
        }
    }

    func answerHostKey(_ ok: Bool) {
        hostKeyAnswer?.resume(returning: ok)
        hostKeyAnswer = nil
        hostKeyPrompt = nil
    }

    /// 接続先 1 件の ssh の資格（パスワード・鍵は Keychain から）
    func credentials(for h: HostProfile) -> SSHCredentials {
        var c = SSHCredentials(username: h.username)
        if h.authMethod == .key, let id = h.keyID { c.privateKey = keys.privateKey(id: id) }
        c.password = hosts.sshPassword(for: h)
        return c
    }

    func makeConnection(for h: HostProfile, dial: (host: String, port: Int)? = nil) -> SSHConnection {
        let c = SSHConnection(host: h.address, port: h.sshPort, credentials: credentials(for: h), knownHosts: knownHosts,
                              confirmHostKey: { [weak self] p in await self?.confirmHostKey(p) ?? false })
        c.dial = dial
        return c
    }

    /// 鍵の注記の初期値：control-<端末>-<日付>（authorized_keys で端末が分かる）
    static func defaultKeyName() -> String {
        let model = UIDevice.current.name.isEmpty ? "iphone" : deviceShortName()
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd"; f.locale = Locale(identifier: "en_US_POSIX")
        return "control-\(model)-\(f.string(from: Date()))"
    }

    /// 機種の短い名（SE2・17e など。分からなければ iphone）
    /// Mac に登録する時の名前（Mac のメニューに出る）
    static func deviceDisplayName() -> String {
        var sys = utsname(); uname(&sys)
        let id = withUnsafeBytes(of: &sys.machine) { p in String(decoding: p.prefix(while: { $0 != 0 }), as: UTF8.self) }
        switch id {
        case "iPhone12,8": return "iPhone SE（第 2 世代）"
        case "iPhone14,6": return "iPhone SE（第 3 世代）"
        case "iPhone18,5": return "iPhone 17e"
        default: return id.hasPrefix("iPhone") ? "iPhone（\(id)）" : UIDevice.current.model
        }
    }

    static func deviceShortName() -> String {
        var sys = utsname(); uname(&sys)
        let id = withUnsafeBytes(of: &sys.machine) { p in String(decoding: p.prefix(while: { $0 != 0 }), as: UTF8.self) }
        switch id {
        case "iPhone12,8": return "se2"
        case "iPhone18,5": return "17e"
        default: return id.hasPrefix("iPhone") ? id.replacingOccurrences(of: ",", with: "-").lowercased() : "sim"
        }
    }
}
#endif
