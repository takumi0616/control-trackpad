#if os(iOS)
import UIKit
import CoreHaptics
import CoreMotion
import ControlCore

/// 指の操作の震え（11/27 本人「クリックなどをしたら、実際のマウスパッドのように振動」「押し込んだことによるスマホの振動がない」）。
/// Mac のトラックパッドは、押し込んだ時に「カチッ」、力を抜いた時に軽い「カチッ」を返す。それに近い短く鋭い震えを Core Haptics で作る。
/// Core Haptics が使えない時は UIKit の震え（画面に結びつけた物）で出す。出せたか・出せなかったかは Diag に残す
@MainActor
final class PadHaptics {
    private var engine: CHHapticEngine?
    private var players: [TrackpadEngine.Feedback: CHHapticPatternPlayer] = [:]
    private var fallback: [TrackpadEngine.Feedback: UIImpactFeedbackGenerator] = [:]
    private weak var view: UIView?
    /// Mac の「静音クリック」が入の時は弱くする
    var silent = false { didSet { if silent != oldValue { players = [:] } } }

    init(view: UIView) {
        self.view = view
        let caps = CHHapticEngine.capabilitiesForHardware()
        Diag.log("haptics supports=\(caps.supportsHaptics)")
        guard caps.supportsHaptics else { return }
        do {
            let e = try CHHapticEngine()
            e.playsHapticsOnly = true
            e.isAutoShutdownEnabled = false
            e.resetHandler = { [weak self] in
                Diag.log("haptics reset")
                Task { @MainActor in self?.players = [:]; try? self?.engine?.start() }
            }
            e.stoppedHandler = { reason in Diag.log("haptics stopped reason=\(reason.rawValue)") }
            try e.start()
            engine = e
            Diag.log("haptics engine started")
        } catch {
            Diag.log("haptics engine failed \(error)")
        }
    }

    /// 震えの形：強さ（0〜1）と鋭さ（0〜1）の短い粒。押し込みは 2 粒で「カチッ」、力を抜くのは軽く鋭く
    private func events(_ f: TrackpadEngine.Feedback) -> [CHHapticEvent] {
        let k: Float = silent ? 0.6 : 1.0
        func tick(_ i: Float, _ s: Float, _ t: TimeInterval = 0) -> CHHapticEvent {
            CHHapticEvent(eventType: .hapticTransient, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: i * k),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: s)], relativeTime: t)
        }
        /// 短い面の震え（粒だけだと SE では弱く感じる見込み。11/27 本人「感じなかった」）
        func buzz(_ i: Float, _ s: Float, _ d: TimeInterval) -> CHHapticEvent {
            CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: i * k),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: s)], relativeTime: 0, duration: d)
        }
        switch f {
        case .press: return [tick(1.0, 0.75), buzz(0.9, 0.5, 0.035), tick(0.5, 0.95, 0.012)]
        case .release: return [tick(0.7, 0.95), buzz(0.5, 0.7, 0.02)]
        case .click: return [tick(0.55, 0.85)]
        case .forceClick: return [tick(1.0, 0.5), tick(1.0, 0.8, 0.06)]
        case .gesture: return [tick(0.45, 0.3)]
        }
    }

    func play(_ f: TrackpadEngine.Feedback) {
        if let e = engine {
            do {
                let p: CHHapticPatternPlayer
                if let cached = players[f] { p = cached } else {
                    p = try e.makePlayer(with: CHHapticPattern(events: events(f), parameters: []))
                    players[f] = p
                }
                try p.start(atTime: CHHapticTimeImmediate)
                Diag.log("haptic \(f) ok")
                return
            } catch {
                Diag.log("haptic \(f) failed \(error)")
                players[f] = nil
                try? e.start()
            }
        }
        let g: UIImpactFeedbackGenerator
        if let cached = fallback[f] { g = cached } else {
            let style: UIImpactFeedbackGenerator.FeedbackStyle = f == .press || f == .forceClick ? .heavy : (f == .gesture ? .soft : .rigid)
            if #available(iOS 17.5, *), let v = view { g = UIImpactFeedbackGenerator(style: style, view: v) } else { g = UIImpactFeedbackGenerator(style: style) }
            fallback[f] = g
        }
        g.impactOccurred(intensity: silent ? 0.6 : 1.0)
        Diag.log("haptic \(f) uikit")
    }
}

/// 震えだけを試す（11/27 本人「振動を感じなかった」）。設定の「震えを試す」から、違う作り方の震えを 3 つ順に出す：
/// ① Core Haptics の長め（0.4 秒）の強い震え ② UIKit の重い 1 回 ③ 通知の震え（3 回）。どれを感じたかで、どこで止まっているか分かる。
/// どれも感じない時は iPhone の設定（アクセシビリティ → タッチ → バイブレーション）が切の見込み
@MainActor
enum HapticSelfTest {
    private static var engine: CHHapticEngine?

    static func run() async {
        Diag.log("haptic selftest start supports=\(CHHapticEngine.capabilitiesForHardware().supportsHaptics)")
        do {
            let e = try CHHapticEngine()
            e.playsHapticsOnly = true
            try await e.start()
            engine = e
            let ev = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6)], relativeTime: 0, duration: 0.4)
            try e.makePlayer(with: CHHapticPattern(events: [ev], parameters: [])).start(atTime: CHHapticTimeImmediate)
            Diag.log("haptic selftest 1 corehaptics ok")
        } catch {
            Diag.log("haptic selftest 1 corehaptics failed \(error)")
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let g = UIImpactFeedbackGenerator(style: .heavy)
        g.prepare()
        g.impactOccurred(intensity: 1.0)
        Diag.log("haptic selftest 2 uikit-impact sent")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let n = UINotificationFeedbackGenerator()
        n.prepare()
        n.notificationOccurred(.error)
        Diag.log("haptic selftest 3 uikit-notification sent")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        engine?.stop(completionHandler: nil); engine = nil
    }
}

/// UIKit の指 → TrackpadEngine.Touch（番号・位置・指の当たる面の大きさ）。
/// 強く押して当たる面だけが広がった時も拾えるよう、画面の書き換えのたびに `refresh` で見直す
@MainActor
final class TouchTracker {
    private var ids: [ObjectIdentifier: Int] = [:]
    private var live: [ObjectIdentifier: UITouch] = [:]
    private var lastRadius: [Int: CGFloat] = [:]
    private var next = 0
    let tag: String
    /// 触った記録に全部残す（トラックパッド役だけ）
    var record = false
    init(tag: String) { self.tag = tag }

    private typealias Raw = (id: Int, x: Double, y: Double, r: Double, tol: Double, f: Double, ph: Int)
    private func raw(_ id: Int, _ t: UITouch, in view: UIView) -> Raw {
        let p = t.location(in: view)
        return (id, Double(p.x), Double(p.y), Double(t.majorRadius), Double(t.majorRadiusTolerance), Double(t.force), t.phase.rawValue)
    }

    func touches(_ event: UIEvent?, in view: UIView) -> [TrackpadEngine.Touch] {
        var seen = Set<ObjectIdentifier>()
        for t in (event?.allTouches ?? []) where t.view === view && t.phase != .ended && t.phase != .cancelled {
            let k = ObjectIdentifier(t)
            seen.insert(k)
            live[k] = t
            if ids[k] == nil { ids[k] = next; next += 1 }
        }
        ids = ids.filter { seen.contains($0.key) }
        live = live.filter { seen.contains($0.key) }
        return current(in: view)
    }

    /// 1 回の知らせに詰まった指の歩みを、取った時刻ごとに並べる（UIKit は画面の書き換え 1 回に 1 度しか知らせないが、
    /// 指は 120 回/秒で取っている。間の歩みを捨てると、速さの見積もりが揺れ、受けた側で時刻どおりに流せない）。
    /// 最後の 1 つは `touches` と同じ（いまの指）
    func samples(_ event: UIEvent?, in view: UIView) -> [(time: TimeInterval, touches: [TrackpadEngine.Touch])] {
        let now = touches(event, in: view)
        guard let event else {
            if record { TouchRecorder.shared.touches(CACurrentMediaTime(), []) }
            return [(CACurrentMediaTime(), now)]
        }
        defer {
            if record {
                // 間の歩みも全部（UIKit が取った時刻ごと）。最後はいまの指
                var times = Set<TimeInterval>()
                var series: [(Int, [UITouch])] = []
                for (k, t) in live {
                    guard let id = ids[k] else { continue }
                    let cs = event.coalescedTouches(for: t) ?? [t]
                    series.append((id, cs.isEmpty ? [t] : cs))
                    for c in cs { times.insert(c.timestamp) }
                }
                if series.isEmpty { TouchRecorder.shared.touches(event.timestamp, []) }
                for ts in times.sorted() {
                    var list: [Raw] = []
                    for (id, cs) in series.sorted(by: { $0.0 < $1.0 }) {
                        let c = cs.last(where: { $0.timestamp <= ts }) ?? cs[0]
                        list.append(raw(id, c, in: view))
                    }
                    TouchRecorder.shared.touches(ts, list)
                }
            }
        }
        var series: [Int: [UITouch]] = [:]
        var times = Set<TimeInterval>()
        for (k, t) in live {
            guard let id = ids[k] else { continue }
            let cs = event.coalescedTouches(for: t) ?? [t]
            series[id] = cs.isEmpty ? [t] : cs
            for c in series[id]! { times.insert(c.timestamp) }
        }
        let sorted = times.sorted()
        guard sorted.count > 1 else { return [(sorted.first ?? event.timestamp, now)] }
        var out: [(time: TimeInterval, touches: [TrackpadEngine.Touch])] = []
        for ts in sorted.dropLast() {
            var list: [TrackpadEngine.Touch] = []
            for (id, cs) in series {
                let c = cs.last(where: { $0.timestamp <= ts }) ?? cs[0]
                let p = c.location(in: view)
                list.append(.init(id: id, x: Double(p.x), y: Double(p.y), radius: Double(c.majorRadius)))
            }
            out.append((ts, list.sorted { $0.id < $1.id }))
        }
        out.append((sorted.last!, now))
        return out
    }

    /// 当たる面の大きさが前と変わっていれば、いまの指（変わっていなければ nil）
    func refresh(in view: UIView) -> [TrackpadEngine.Touch]? {
        guard !live.isEmpty else { return nil }
        let changed = live.contains { k, t in ids[k].map { lastRadius[$0] != t.majorRadius } ?? false }
        guard changed else { return nil }
        if record {
            TouchRecorder.shared.touches(CACurrentMediaTime(), live.compactMap { k, t in ids[k].map { raw($0, t, in: view) } }.sorted { $0.id < $1.id })
        }
        return current(in: view)
    }

    func reset() { ids = [:]; live = [:]; lastRadius = [:] }
    var isTouching: Bool { !live.isEmpty }

    private func current(in view: UIView) -> [TrackpadEngine.Touch] {
        var out: [TrackpadEngine.Touch] = []
        for (k, t) in live {
            guard let id = ids[k] else { continue }
            let p = t.location(in: view)
            let r = t.majorRadius
            if lastRadius[id] != r {
                Diag.log("\(tag) touch id=\(id) r=\(String(format: "%.2f", r)) tol=\(String(format: "%.2f", t.majorRadiusTolerance)) force=\(String(format: "%.2f", t.force)) ph=\(t.phase.rawValue)")
                lastRadius[id] = r
            }
            out.append(.init(id: id, x: Double(p.x), y: Double(p.y), radius: Double(r)))
        }
        lastRadius = lastRadius.filter { e in out.contains { $0.id == e.key } }
        return out.sorted { $0.id < $1.id }
    }
}

/// 本体の揺れ（重力を除いた加速度の大きさ・G）を 100 回/秒で渡す。一気に押し込んだ時の揺れを拾う（11/27 本人「圧力が一気に押し込まれたのをクリックと感知して」）。
/// 触っている間の 0.05 秒ごとのいちばん大きい揺れを記録に残す（押し込みの強さを合わせるため）
@MainActor
final class JoltSensor {
    private let motion = CMMotionManager()
    private let tag: String
    var onJolt: ((Double, TimeInterval) -> Void)?
    /// 触っているか（記録を触っている間だけに絞る）
    var touching: () -> Bool = { false }
    private var peak = 0.0
    private var windowStart: TimeInterval = 0
    /// 最後の揺れの、画面に垂直な向きの加速度（触った記録用）
    private(set) var lastZ = 0.0

    init(tag: String) { self.tag = tag }

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 100
        motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let m else { return }
            let a = m.userAcceleration
            let g = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            MainActor.assumeIsolated { self?.sample(g, a.z) }
        }
        Diag.log("\(tag) jolt sensor started")
    }

    func stop() { if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() } }

    private func sample(_ g: Double, _ z: Double) {
        let t = CACurrentMediaTime()
        lastZ = z
        onJolt?(g, t)
        guard touching() else { peak = 0; return }
        peak = max(peak, g)
        if t - windowStart >= 0.05 {
            if peak >= 0.006 { Diag.log(String(format: "\(tag) jolt g=%.4f z=%+.4f", peak, z)) }
            peak = 0; windowStart = t
        }
    }
}

/// 指の決まりが出した押す・離す・調べるを記録に残す
func diagButtons(_ tag: String, _ out: [PeerMessage]) {
    for m in out {
        switch m {
        case .button(let b, let down): Diag.log("\(tag) button \(b) \(down ? "down" : "up")")
        case .combo(let k): Diag.log("\(tag) combo \(k)")
        default: break
        }
    }
}

/// 相手からポインタの絵が来ない・透明な時に描く矢印（11/27 本人「17eの画面にマウスが映らない」）
enum FallbackCursor {
    /// 画面の上での大きさ（pt）。框の倍率に関係なく同じ大きさで見せる
    static let size = CGSize(width: 15, height: 22)
    static let hotspot = CGPoint(x: 1.0 / 18.0, y: 1.0 / 26.0)   // 絵の幅・高さに対する割合（矢印の先）
    static let image: CGImage? = VNCSession.makeMockCursor()

    /// 絵に見える画素があるか（全部透明のポインタは「無い」と同じに扱う）
    static func isVisible(_ img: CGImage) -> Bool {
        let w = img.width, h = img.height
        guard w > 0, h > 0, w <= 256, h <= 256,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return true }
        for i in 0..<(w * h) where p[i * 4 + 3] > 16 { return true }
        return false
    }
}
#endif
