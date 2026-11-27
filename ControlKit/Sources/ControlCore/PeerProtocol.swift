import Foundation
import Crypto

/// 端末どうし（トラックパッド役 ↔ 画面役）の伝言。JSON 1 件 = 1 つ。
public enum PeerMessage: Codable, Equatable {
    /// 名前・役・版
    case hello(name: String, role: String, version: Int)
    /// ポインタの動き（相手の画面の画素の単位。加速はトラックパッド側で済ませてある）
    case move(dx: Double, dy: Double)
    /// button: 1 左・2 右・3 中
    case button(button: Int, down: Bool)
    /// 2 本指のなぞり（点の単位。向きは「指の動いた向き」）
    case scroll(dx: Double, dy: Double)
    /// 時刻つきのポインタの動き（t＝トラックパッド役で指が動いた時刻・秒）。受けた側が時刻どおりに均して流す。
    /// 相手が `PeerCaps.timed` を言った時だけ送る（17e の画面役には送らない）
    case moveT(dx: Double, dy: Double, t: Double)
    /// 時刻つきのスクロール。phase: 1 始め・2 続き・4 終わり（この時の dx, dy は離した時の速さ pt/秒＝受けた側が慣性を出す）・
    /// 8 取りやめ（慣性なし）・128 指が触れた（受けた側の慣性を止める）
    case scrollT(dx: Double, dy: Double, t: Double, phase: Int)
    /// 時刻つきの 2 本指の操作（Mac の受け手だけ・相手が `PeerCaps.gesture` を言った時）。kind は `GestureKind`。
    /// value：つまむ＝拡大の増分（1 歩ごとの 間隔の比 − 1）・回す＝角度の増分（度・左回りが正）・スマートズーム＝0。phase は ScrollPhase と同じ 1・2・4・8
    case gestureT(kind: Int, value: Double, t: Double, phase: Int)
    /// X11 のキーの名前（keysym）での押す・離す
    case key(keysym: UInt32, down: Bool)
    /// 変換の済んだ文字（日本語など）。貼り付けで送る
    case text(String)
    /// 変換の途中の文字（画面役の下の帯に出す。空で消す）
    case composing(String)
    /// 同時押し（例：⌃↑）。順に押して、逆順に離す
    case combo(keysyms: [UInt32])
    /// 画面の拡大（倍率の掛け算）
    case zoom(factor: Double)
    /// 画面役の状態（トラックパッド側の表示と、速度の目安に使う）
    case state(width: Int, height: Int, status: String, x: Double, y: Double, scale: Double)
    case ping(id: Int)
    case pong(id: Int)
    /// 画面役への命令（"fit" 全体に合わせる・"center" ポインタを中央へ・"zoomreset" 等倍）
    case command(String)
}

/// 受けた側ができること（「使う」の後に `.command("caps:…")` で知らせる）
/// `PeerMessage.gestureT` の種類
public enum GestureKind {
    public static let magnify = 1
    public static let rotate = 2
    public static let smartZoom = 3
}

public enum PeerCaps {
    public static let prefix = "caps:"
    /// 時刻つきの動き（moveT・scrollT）を受け、慣性も受けた側で出す（Mac の受け手）
    public static let timed = "timed1"
    /// 2 本指のつまむ・回す・2 回たたく（スマートズーム）を、Mac の本物の操作（拡大・回転・スマートズーム）として受ける（11/27 本人「ズームができない」）
    public static let gesture = "gesture1"
    public static func command(_ caps: [String]) -> String { prefix + caps.joined(separator: ",") }
    public static func parse(_ c: String) -> Set<String>? {
        guard c.hasPrefix(prefix) else { return nil }
        return Set(c.dropFirst(prefix.count).split(separator: ",").map(String.init))
    }
}

public enum ScrollPhase {
    public static let began = 1, changed = 2, ended = 4, cancelled = 8, touched = 128
}

public enum PeerCodec {
    public static func encode(_ m: PeerMessage) -> Data { (try? JSONEncoder().encode(m)) ?? Data() }
    public static func decode(_ d: Data) -> PeerMessage? { try? JSONDecoder().decode(PeerMessage.self, from: d) }
}

// MARK: - 暗号の枠（合言葉から鍵を作り、ChaChaPoly で包む）

public enum SecureChannelError: Error { case badFrame, decryptFailed, tooLarge }

/// 1 本の接続の暗号の状態。合言葉（32 バイト）と、両側が出した 16 バイトの乱数から、向きごとの鍵を作る。
/// 枠 = 4 バイトの長さ（暗号文＋タグの長さ・ビッグエンディアン）＋暗号文＋16 バイトのタグ。nonce は向きごとの通し番号（相手が合言葉を知らなければ開けない・順番の入れ替えや再送も弾く）。
public struct SecureSession {
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0
    public static let maxFrame = 1 << 20

    /// initiator＝つなぎに行った側（トラックパッド役）
    public init(psk: Data, initiatorNonce: Data, responderNonce: Data, isInitiator: Bool) {
        let ikm = SymmetricKey(data: psk)
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: initiatorNonce + responderNonce,
                                         info: Data("ControlApp peer v1".utf8), outputByteCount: 64)
        let bytes = okm.withUnsafeBytes { Data($0) }
        let k1 = SymmetricKey(data: bytes.prefix(32))
        let k2 = SymmetricKey(data: bytes.suffix(32))
        sendKey = isInitiator ? k1 : k2
        recvKey = isInitiator ? k2 : k1
    }

    /// 組を作る時に両方の画面に出す 6 桁（鍵と両方の乱数から作る。線の両端でだけ同じ・横から見た人には作れない）
    public static func confirmCode(psk: Data, initiatorNonce: Data, responderNonce: Data) -> String {
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: psk), salt: initiatorNonce + responderNonce,
                                       info: Data("ControlApp confirm v1".utf8), outputByteCount: 4)
        let n = k.withUnsafeBytes { $0.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } } % 1_000_000
        let s = String(format: "%06d", n)
        return String(s.prefix(3)) + " " + String(s.suffix(3))
    }

    private static func nonce(_ c: UInt64) -> ChaChaPoly.Nonce {
        var n = Data(count: 4)
        var be = c.bigEndian
        n.append(Data(bytes: &be, count: 8))
        return try! ChaChaPoly.Nonce(data: n)
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard plaintext.count < Self.maxFrame else { throw SecureChannelError.tooLarge }
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter))
        sendCounter += 1
        let body = box.ciphertext + box.tag
        var len = UInt32(body.count).bigEndian
        return Data(bytes: &len, count: 4) + body
    }

    public mutating func open(body: Data) throws -> Data {
        guard body.count >= 16 else { throw SecureChannelError.badFrame }
        let ct = body.prefix(body.count - 16), tag = body.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(recvCounter), ciphertext: ct, tag: tag)
            let pt = try ChaChaPoly.open(box, using: recvKey)
            recvCounter += 1
            return pt
        } catch { throw SecureChannelError.decryptFailed }
    }
}

/// 受け取った字を枠に切る
public struct FrameReader {
    private var buf = Data()
    public init() {}
    public mutating func append(_ d: Data) { buf.append(d) }
    /// 1 つの枠の本体（長さの 4 バイトを除く）。足りなければ nil。長すぎれば投げる。
    public mutating func next() throws -> Data? {
        guard buf.count >= 4 else { return nil }
        let n = buf.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard n <= SecureSession.maxFrame + 16 else { throw SecureChannelError.tooLarge }
        guard buf.count >= 4 + n else { return nil }
        let body = buf.subdata(in: (buf.startIndex + 4)..<(buf.startIndex + 4 + n))
        buf = Data(buf.dropFirst(4 + n))
        return body
    }
}

/// 鍵 1 本（id は持ち主の印。Mac の受け手では登録した iPhone ごと）
public struct PeerKey: Equatable, Sendable {
    public var id: String
    public var key: Data
    public init(id: String, key: Data) { self.id = id; self.key = key }
}

/// 組を作る途中のやり取り（`.command` で運ぶ。どちらも暗号の中）
public enum PairingCommand {
    /// Mac → iPhone：登録した。この端末だけの鍵（"pair-ok:<id>:<鍵 base64>"）
    public static let okPrefix = "pair-ok:"
    /// Mac → iPhone：断った・時間切れ
    public static let refused = "pair-no"
    /// Mac → iPhone：Mac の備えの状態（"macstatus:ax=1;login=1;ver=0.2.0"）
    public static let statusPrefix = "macstatus:"
    /// Mac → iPhone：画面共有・ssh の直接の線（relay）の鍵（"relaykey:<base64>"）。登録した端末にだけ、つながるたびに渡す
    public static let relayKeyPrefix = "relaykey:"
    public static func ok(id: String, key: Data) -> String { okPrefix + id + ":" + key.base64EncodedString() }
    public static func parseOK(_ c: String) -> (id: String, key: Data)? {
        guard c.hasPrefix(okPrefix) else { return nil }
        let parts = c.dropFirst(okPrefix.count).split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let k = Data(base64Encoded: parts[1]), k.count == 32, !parts[0].isEmpty else { return nil }
        return (parts[0], k)
    }
}

/// ペアリング（合言葉）。QR の中身。
public struct PairingPayload: Codable, Equatable {
    public var v: Int = 1
    public var name: String
    /// 32 バイトの合言葉（base64）。once が true の時は、組を作る時だけ使える一回きりの鍵
    public var key: String
    /// Bluetooth のサービスの印（無い時は key から作る＝前の形）
    public var svc: String?
    /// true＝一回きりの鍵（Mac の受け手の QR）。つないで Mac で「登録する」を押すと、この端末だけの鍵が届く
    public var once: Bool?
    /// 画面共有・ssh の直接の線（relay）の鍵（base64・Mac の受け手だけ）
    public var relay: String?
    /// 画面役の IPv4（同じ網・Tailscale のどちらも）
    public var addresses: [String]
    public var port: Int

    public init(name: String, key: Data, addresses: [String], port: Int) {
        self.name = name; self.key = key.base64EncodedString(); self.addresses = addresses; self.port = port
    }
    public var keyData: Data? { Data(base64Encoded: key) }
    public var relayKeyData: Data? { relay.flatMap { Data(base64Encoded: $0) } }
    public func with(service: String? = nil, once: Bool? = nil, relay: Data? = nil) -> PairingPayload {
        var p = self
        if let service { p.svc = service }
        if let once { p.once = once }
        if let relay { p.relay = relay.base64EncodedString() }
        return p
    }
    public var isOneTime: Bool { once == true }
    public func encoded() -> String {
        let d = (try? JSONEncoder().encode(self)) ?? Data()
        return "control-pair:" + d.base64EncodedString()
    }
    public static func decode(_ s: String) -> PairingPayload? {
        guard s.hasPrefix("control-pair:"), let d = Data(base64Encoded: String(s.dropFirst("control-pair:".count))) else { return nil }
        guard let p = try? JSONDecoder().decode(PairingPayload.self, from: d), p.v == 1, p.keyData?.count == 32 else { return nil }
        return p
    }
}
