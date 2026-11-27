#if os(macOS)
import AppKit
import ApplicationServices

/// いま Mission Control・App Exposé が開いているか（11/27 本人「三本指上でウィンドウがいっぱい出る…そこから戻るのは三本指下方向でも
/// 戻るように。今は三本指上方向を再度行わないと戻らない」）。
///
/// Dock のアクセシビリティの知らせ（AXExposeShowAllWindows＝Mission Control・AXExposeShowFrontWindows＝App Exposé・
/// AXExposeShowDesktop＝デスクトップを表示・AXExposeExit＝閉じた）を聞く。本物のキーボードの F3 や、窓をクリックして閉じた時も分かる。
/// 知らせを聞けない時（アクセシビリティの許可が無い・Dock が答えない）は、受け手が自分で開け閉めした覚えで代わりにする。
final class ExposeWatch {
    enum State: String { case none, missionControl, appExpose, desktop }

    private(set) var axState: State = .none
    /// 知らせを聞けない時の代わり（自分で開けた・閉じた・クリックやキーで閉じたと見た）
    var fallback: State = .none
    private(set) var watching = false
    var log: ((String) -> Void)?
    private var observer: AXObserver?
    private var dockPid: pid_t = 0
    private var launchObs: NSObjectProtocol?

    var state: State { watching ? axState : fallback }

    func start() {
        attach()
        // Dock が立ち上げ直されたら（設定の変更・落ちた時）付け直す
        launchObs = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.bundleIdentifier == "com.apple.dock" else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.attach() }
        }
    }

    private func attach() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode) }
        observer = nil; watching = false; axState = .none
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            log?("expose watch: Dock が見つからない（自分の覚えで代わりにする）"); return
        }
        dockPid = dock.processIdentifier
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, note, refcon in
            guard let refcon else { return }
            Unmanaged<ExposeWatch>.fromOpaque(refcon).takeUnretainedValue().handle(note as String)
        }
        guard AXObserverCreate(dockPid, cb, &obs) == .success, let obs else {
            log?("expose watch: 聞けない（アクセシビリティの許可を見る・自分の覚えで代わりにする）"); return
        }
        let app = AXUIElementCreateApplication(dockPid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        var ok = 0
        for n in ["AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeShowDesktop", "AXExposeExit"] {
            if AXObserverAddNotification(obs, app, n as CFString, me) == .success { ok += 1 }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        watching = ok == 4
        log?("expose watch: Dock の知らせ \(ok)/4\(watching ? "" : "（自分の覚えで代わりにする）")")
    }

    private func handle(_ note: String) {
        let s: State
        switch note {
        case "AXExposeShowAllWindows": s = .missionControl
        case "AXExposeShowFrontWindows": s = .appExpose
        case "AXExposeShowDesktop": s = .desktop
        default: s = .none
        }
        axState = s
        fallback = s
        log?("expose \(s.rawValue)")
    }
}
#endif
