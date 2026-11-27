#if os(iOS)
import Foundation
import UIKit
import ControlCore

/// トラックパッドを触った記録を全部残す（11/27 本人「今後このトラックパッドが最適なものになるように、私が触った記録を全て正確に残す」
/// 「どんな間隔でどのくらいの強さで普段何をしているのかを常に記録、改善作業の時やブラッシュアップ作業の時はそのログを参考にさせたい」）。
///
/// 何を：指の歩みの全部（UIKit が 120 回/秒で取った間の歩みも・指の番号・位置・当たる面の大きさとその誤差・力・段階）、
/// 指の決まりが出した物の全部（動き・ボタン・スクロール・3 本指・印）、震え、本体の揺れ（100 回/秒・触っている間と離して 0.5 秒）、
/// その時の決まりの値、面の大きさ、開いた・閉じた・裏へ回った。
/// 書かない物：画面の中身・打った字（キーの知らせは数だけ）・接続先・合言葉。
///
/// 置き場：アプリの書類の `touchlog/<年月日-時>.log`（1 時間ごと・端末の時刻）。閉じた時間の物は `.log.z`（zlib の生の deflate）に縮める。
/// 時刻は端末の起動からの秒（UITouch の時刻と同じ）。各ファイルの頭と 1 分ごとに「# clock」の行で実際の日時と結ぶ。
/// 取り出しは開発機から `devicectl device copy from`（検証用の端末だけ）。取り出して照合した物の名前が `touchlog/pulled.txt` で届くと、端末からは消す。
/// 取り出していない物は消さない（全部で 3GB を越えた時だけ古い物から消し、その事を記録に書く）。
///
/// ★既定は切（2026-11-28・製品向け：「データを集めない」と言えるように）。入にするのは、設定の「操作の記録を残す」か、
/// 開発機から `touchlog/enabled` の印を端末へ置いた時（本人の SE2。`tools/control_touchlog_enable.sh`）。記録は端末の中だけで、どこへも送らない。
final class TouchRecorder: @unchecked Sendable {
    static let shared = TouchRecorder()
    static let prefKey = "ctl_touch_log"

    /// 記録するか（開いた時に読み直す）
    private(set) var enabled = false
    func refreshEnabled() {
        let marker = dir.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("enabled").path) } ?? false
        enabled = UserDefaults.standard.bool(forKey: Self.prefKey) || marker
    }

    private let queue = DispatchQueue(label: "control.touchlog", qos: .utility)
    private let dir: URL?
    private var buffer = ""
    private var handle: FileHandle?
    private var currentName = ""
    private var lastClock: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private let hourFormat: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HH"; return f
    }()
    private static let cap: Int64 = 3 * 1024 * 1024 * 1024

    private init() {
        dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("touchlog", isDirectory: true)
        if let dir { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.flushLocked() }
        t.resume()
        timer = t
        queue.async { [weak self] in self?.housekeepLocked() }
        refreshEnabled()
        let nc = NotificationCenter.default
        for n in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            nc.addObserver(forName: n, object: nil, queue: nil) { [weak self] note in
                self?.event(ProcessInfo.processInfo.systemUptime, "app", note.name.rawValue)
                self?.queue.sync { self?.flushLocked() }
            }
        }
    }

    // MARK: - 書く

    /// 指の歩み 1 つ（その時に触れている指の全部。空＝全部離れた）
    func touches(_ t: TimeInterval, _ list: [(id: Int, x: Double, y: Double, r: Double, tol: Double, f: Double, ph: Int)]) {
        var s = String(format: "T %.4f", t)
        for p in list { s += String(format: " %d,%.2f,%.2f,%.2f,%.2f,%.3f,%d", p.id, p.x, p.y, p.r, p.tol, p.f, p.ph) }
        append(s)
    }

    /// 指の決まりが出した物（届けた順）
    func output(_ t: TimeInterval, _ ms: [PeerMessage]) {
        guard !ms.isEmpty else { return }
        var s = ""
        for m in ms {
            switch m {
            case .key, .text, .combo:
                // 打った字は残さない（何をしたかの種類だけ）
                if case .combo = m { s += String(format: "O %.4f %@\n", t, "\(m)") } else { s += String(format: "O %.4f key\n", t) }
            default: s += String(format: "O %.4f %@\n", t, "\(m)")
            }
        }
        append(String(s.dropLast()))
    }

    func feedback(_ t: TimeInterval, _ f: TrackpadEngine.Feedback) { append(String(format: "H %.4f %@", t, "\(f)")) }

    /// 本体の揺れ（重力を除いた加速度の大きさ G と、画面に垂直な向き）
    func jolt(_ t: TimeInterval, g: Double, z: Double) { append(String(format: "J %.4f %.5f %+.5f", t, g, z)) }

    /// 決まりの値・面の大きさ・開いた閉じたなど
    func event(_ t: TimeInterval, _ kind: String, _ detail: String) {
        append(String(format: "E %.4f %@ %@", t, kind, detail.replacingOccurrences(of: "\n", with: " ")))
    }

    private func append(_ line: String) {
        guard enabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.buffer += line
            self.buffer += "\n"
            if self.buffer.utf8.count > 256 * 1024 { self.flushLocked() }
        }
    }

    // MARK: - ファイル

    private func flushLocked() {
        guard let dir else { buffer = ""; return }
        let now = Date()
        let name = hourFormat.string(from: now) + ".log"
        if name != currentName {
            try? handle?.close(); handle = nil
            let old = currentName
            currentName = name
            let url = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                let head = "# Control touchlog v1 device=\(Self.deviceName()) build=\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")\n"
                try? Data(head.utf8).write(to: url)
            }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
            lastClock = 0
            if !old.isEmpty { compressLocked(dir.appendingPathComponent(old)) }
        }
        let up = ProcessInfo.processInfo.systemUptime
        if up - lastClock >= 60 {
            lastClock = up
            let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            buffer = String(format: "# clock uptime=%.4f wall=%@\n", up, iso.string(from: now)) + buffer
        }
        guard !buffer.isEmpty, let h = handle else { return }
        try? h.write(contentsOf: Data(buffer.utf8))
        buffer = ""
    }

    private func compressLocked(_ url: URL) {
        guard url.pathExtension == "log", let d = try? Data(contentsOf: url),
              let z = try? (d as NSData).compressed(using: .zlib) as Data else { return }
        let out = url.appendingPathExtension("z")
        do {
            try z.write(to: out, options: .atomic)
            // 縮めた物を戻して同じか確かめてから元を消す
            if let back = try? (z as NSData).decompressed(using: .zlib) as Data, back == d { try FileManager.default.removeItem(at: url) }
            else { try? FileManager.default.removeItem(at: out) }
        } catch {}
    }

    /// 始めに：前の時間の縮めていない物を縮める・取り出し済みを消す・大きすぎたら古い物から消す
    private func housekeepLocked() {
        guard let dir, let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let current = hourFormat.string(from: Date()) + ".log"
        for n in names where n.hasSuffix(".log") && n != current { compressLocked(dir.appendingPathComponent(n)) }
        let pulledURL = dir.appendingPathComponent("pulled.txt")
        if let s = try? String(contentsOf: pulledURL, encoding: .utf8) {
            for n in s.split(separator: "\n").map(String.init) where n.hasSuffix(".log.z") && !n.contains("/") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            }
            try? FileManager.default.removeItem(at: pulledURL)
        }
        var files: [(String, Int64)] = []
        for n in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where n.hasSuffix(".log.z") {
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)
            files.append((n, (attrs?[.size] as? NSNumber)?.int64Value ?? 0))
        }
        var total = files.reduce(0) { $0 + $1.1 }
        var dropped: [String] = []
        for (n, size) in files where total > Self.cap {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            total -= size; dropped.append(n)
        }
        if !dropped.isEmpty { buffer += "E 0 dropped \(dropped.joined(separator: ","))\n" }
    }

    static func deviceName() -> String {
        var s = utsname(); uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
#endif
