#if os(iOS)
import Foundation
import ControlCore

/// 試しの記録（11/27 本人「押し込みのクリック・振動が無い」「かくつき」の原因を、実機の数で見るため）。
/// アプリの書類の置き場の `control-diag.log` に 1 行ずつ足す（指の当たる面の大きさ・震えを出せたか・2 台の往復の時間）。
/// 住所・パスワード・画面の中身は書かない。256KB を超えたら前半を捨てる。
/// 取り出しは開発機から devicectl の copy from（検証用の端末だけ）。
enum Diag {
    private static let queue = DispatchQueue(label: "control.diag")
    private static let url: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("control-diag.log")
    private static let start = Date()

    static func log(_ s: String) {
        let t = Date().timeIntervalSince(start)
        let line = String(format: "%.3f ", t) + s + "\n"
        queue.async {
            guard let url else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
                if let size = try? h.offset(), size > 256 * 1024 { trim(url) }
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// アプリを開いた時に 1 行（版・機種）
    @MainActor static func opened(_ what: String) {
        if PeerBLE.log == nil { PeerBLE.log = { Diag.log($0) } }
        let v = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        log("== \(what) build=\(v) device=\(ControlModel.deviceShortName()) at=\(ISO8601DateFormatter().string(from: Date()))")
    }

    private static func trim(_ url: URL) {
        guard let d = try? Data(contentsOf: url) else { return }
        let keep = d.suffix(128 * 1024)
        try? keep.write(to: url)
    }
}
#endif
