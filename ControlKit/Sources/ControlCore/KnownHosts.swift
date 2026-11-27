import Foundation

/// 相手の ssh のホスト鍵の記録（初めての相手は指紋を見せて確かめ、2 回目から違えば止める）
public final class KnownHostsStore {
    public enum Verdict: Equatable { case match, unknown, changed(previous: [String]) }
    private var map: [String: [String]] = [:]
    private let url: URL?
    private let lock = NSLock()

    public init(directory: URL? = nil, persist: Bool = true) {
        if persist {
            let dir = directory ?? HostStore.defaultDirectory()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appendingPathComponent("known_hosts.json")
            if let u = url, let d = try? Data(contentsOf: u), let m = try? JSONDecoder().decode([String: [String]].self, from: d) { map = m }
        } else { url = nil }
    }

    private func key(_ host: String, _ port: Int) -> String { port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)" }

    public func check(host: String, port: Int, openSSHKey line: String) -> Verdict {
        lock.lock(); defer { lock.unlock() }
        guard let known = map[key(host, port)], !known.isEmpty else { return .unknown }
        let cmp = Self.keyBody(line)
        return known.contains(where: { Self.keyBody($0) == cmp }) ? .match : .changed(previous: known)
    }

    public func remember(host: String, port: Int, openSSHKey line: String) {
        lock.lock(); defer { lock.unlock() }
        var list = map[key(host, port)] ?? []
        if !list.contains(where: { Self.keyBody($0) == Self.keyBody(line) }) { list.append(line) }
        map[key(host, port)] = list
        persist()
    }

    /// 鍵が変わったと分かった上で、本人が信頼し直す時
    public func replace(host: String, port: Int, openSSHKey line: String) {
        lock.lock(); defer { lock.unlock() }
        map[key(host, port)] = [line]
        persist()
    }

    private func persist() {
        guard let u = url, let d = try? JSONEncoder().encode(map) else { return }
        try? d.write(to: u, options: [.atomic])
    }

    /// 比べるのは「種類＋鍵の本体」だけ（末尾の注釈は無視）
    static func keyBody(_ line: String) -> String {
        line.split(separator: " ", omittingEmptySubsequences: true).prefix(2).joined(separator: " ")
    }
}
