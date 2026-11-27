import Foundation
import CoreBluetooth
import Crypto

/// 2 台を Bluetooth LE でつなぐ運び手（11/27 本人「Bluetooth を作る」。Wi-Fi の省電力の眠りで出る、かくつきを避けるため）。
///
/// - 画面役＝周辺機（CBPeripheralManager）。合言葉から作った印（サービスの UUID）を出して待つ。
/// - トラックパッド役＝中心（CBCentralManager）。同じ印を探してつなぐ。
/// - 印は合言葉の SHA-256 の頭（合言葉そのものは出さない）。合言葉を作り直すと印も変わる。
/// - 運ぶのはバイトだけ。暗号・合言葉の確かめは上の `PeerConnection` が Wi-Fi の時と同じにする。
/// - トラックパッド役→画面役は「返事なしの書き込み」、画面役→トラックパッド役は「知らせ（notify）」。
///   1 回で送れる長さに切り、詰まったら待って順に流す（BLE の線は順番どおり・落とさない）
public enum PeerBLE {
    /// 試しの記録へ 1 行（画面の側が Diag へつなぐ。住所・合言葉は書かない）
    nonisolated(unsafe) public static var log: ((String) -> Void)?
    /// トラックパッド役 → 画面役（返事なしの書き込み）
    public static let toScreenUUID = CBUUID(string: "8F1C2D3E-4A5B-4C6D-9E7F-10A2B3C4D5E1")
    /// 画面役 → トラックパッド役（notify）
    public static let toPadUUID = CBUUID(string: "8F1C2D3E-4A5B-4C6D-9E7F-10A2B3C4D5E2")

    /// 合言葉ごとのサービスの印（UUID v4 の形にした SHA-256 の頭 16 バイト）
    public static func serviceUUID(psk: Data) -> CBUUID {
        var h = SHA256()
        h.update(data: Data("control-ble-v1".utf8))
        h.update(data: psk)
        var b = Array(h.finalize().prefix(16))
        b[6] = (b[6] & 0x0f) | 0x40
        b[8] = (b[8] & 0x3f) | 0x80
        return CBUUID(data: Data(b))
    }

    /// 送る塊を、1 回の長さ（max）ごとに切る
    static func chunks(_ d: Data, max: Int) -> [Data] {
        let m = Swift.max(20, max)
        var out: [Data] = []
        var i = d.startIndex
        while i < d.endIndex {
            let j = d.index(i, offsetBy: m, limitedBy: d.endIndex) ?? d.endIndex
            out.append(Data(d[i..<j]))
            i = j
        }
        return out
    }
}

// MARK: - 画面役（周辺機）

/// 画面役が Bluetooth で待つ。トラックパッド役が知らせを受け始めたら、その相手 1 台ごとに `PeerConnection` を作って渡す
public final class BLEListener: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    public var onConnection: ((PeerConnection) -> Void)?
    public var onState: ((String) -> Void)?

    private let keys: () -> [PeerKey]
    private let name: String
    private let service: CBUUID
    private let queue = DispatchQueue(label: "peer.ble.screen")
    private var pm: CBPeripheralManager?
    private var toPad: CBMutableCharacteristic?
    private var links: [UUID: BLEPeripheralLink] = [:]
    /// 相手の線を作る前に届いた書き込み（知らせの受け始めより先に来た時の取りこぼし防ぎ）
    private var early: [UUID: [Data]] = [:]
    private var stopped = false

    public convenience init(psk: Data, name: String) {
        self.init(service: PeerBLE.serviceUUID(psk: psk), keys: { [PeerKey(id: "", key: psk)] }, name: name)
    }

    /// Mac の受け手：印は Mac ごとに固定（鍵を作り直しても変わらない）・鍵は登録した iPhone ごと（線が来るたびに読む）
    public init(service: CBUUID, keys: @escaping () -> [PeerKey], name: String) {
        self.keys = keys; self.name = name; self.service = service
        super.init()
    }

    public func start() {
        queue.async {
            self.stopped = false
            if self.pm == nil { self.pm = CBPeripheralManager(delegate: self, queue: self.queue, options: nil) }
            else { self.setUp() }
        }
    }

    public func stop() {
        queue.async {
            self.stopped = true
            self.pm?.stopAdvertising()
            self.pm?.removeAllServices()
            let ls = Array(self.links.values)
            self.links = [:]; self.early = [:]
            ls.forEach { $0.remoteClosed() }
        }
    }

    private func setUp() {
        guard let pm, pm.state == .poweredOn, !stopped else { return }
        pm.removeAllServices()
        let toScreen = CBMutableCharacteristic(type: PeerBLE.toScreenUUID, properties: [.writeWithoutResponse],
                                               value: nil, permissions: [.writeable])
        let toPad = CBMutableCharacteristic(type: PeerBLE.toPadUUID, properties: [.notify], value: nil, permissions: [.readable])
        let s = CBMutableService(type: service, primary: true)
        s.characteristics = [toScreen, toPad]
        self.toPad = toPad
        pm.add(s)
    }

    public func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        PeerBLE.log?("ble screen state=\(p.state.rawValue)")
        switch p.state {
        case .poweredOn: setUp()
        case .poweredOff: onState?("Bluetooth が切です（Wi-Fi で待ちます）")
        case .unauthorized: onState?("Bluetooth の許可がありません（設定 → Control → Bluetooth。Wi-Fi で待ちます）")
        case .unsupported: onState?("この端末は Bluetooth LE を使えません")
        default: break
        }
        if p.state != .poweredOn {
            let ls = Array(links.values)
            links = [:]; early = [:]
            ls.forEach { $0.remoteClosed() }
        }
    }

    public func peripheralManager(_ p: CBPeripheralManager, didAdd s: CBService, error: Error?) {
        if let error { onState?("Bluetooth の準備に失敗：\(error.localizedDescription)"); return }
        guard !stopped else { return }
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service]])
    }

    public func peripheralManagerDidStartAdvertising(_ p: CBPeripheralManager, error: Error?) {
        if let error { onState?("Bluetooth で待てません：\(error.localizedDescription)") }
        else { onState?("Bluetooth でも待っています") }
    }

    public func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo c: CBCharacteristic) {
        guard c.uuid == PeerBLE.toPadUUID, let toPad, !stopped else { return }
        PeerBLE.log?("ble screen subscribed mtu=\(central.maximumUpdateValueLength)")
        links[central.identifier]?.remoteClosed()
        p.setDesiredConnectionLatency(.low, for: central)
        let link = BLEPeripheralLink(central: central, characteristic: toPad, manager: p, queue: queue)
        link.onCancel = { [weak self, weak link] in
            guard let self, let link, self.links[central.identifier] === link else { return }
            self.links[central.identifier] = nil
        }
        links[central.identifier] = link
        let pc = PeerConnection(transport: link, keys: keys, isInitiator: false, label: name)
        onConnection?(pc)
        if let pending = early.removeValue(forKey: central.identifier) { pending.forEach { link.deliver($0) } }
    }

    public func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom c: CBCharacteristic) {
        guard c.uuid == PeerBLE.toPadUUID else { return }
        links.removeValue(forKey: central.identifier)?.remoteClosed()
        early[central.identifier] = nil
    }

    public func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests where r.characteristic.uuid == PeerBLE.toScreenUUID {
            guard let v = r.value, !v.isEmpty else { continue }
            if let l = links[r.central.identifier] { l.deliver(v) }
            else if early[r.central.identifier, default: []].count < 64 { early[r.central.identifier, default: []].append(v) }
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) {
        links.values.forEach { $0.flush() }
    }
}

/// 画面役から見た、トラックパッド役 1 台との線（知らせで送る・書き込みで受ける）
final class BLEPeripheralLink: PeerTransport, @unchecked Sendable {
    var stateHandler: ((PeerTransportState) -> Void)?
    var dataHandler: ((Data) -> Void)?
    let kind = "ble"
    var onCancel: (() -> Void)?

    private let central: CBCentral
    private let characteristic: CBMutableCharacteristic
    private weak var manager: CBPeripheralManager?
    private let queue: DispatchQueue   // 周辺機の待ち行列（CoreBluetooth はここからだけ触る）
    private var pending: [Data] = []
    private var started = false
    private var closed = false
    private var inbox: [Data] = []

    init(central: CBCentral, characteristic: CBMutableCharacteristic, manager: CBPeripheralManager, queue: DispatchQueue) {
        self.central = central; self.characteristic = characteristic; self.manager = manager; self.queue = queue
    }

    func start(queue _: DispatchQueue) {
        queue.async {
            guard !self.closed else { return }
            self.started = true
            self.stateHandler?(.ready)
            let early = self.inbox; self.inbox = []
            early.forEach { self.dataHandler?($0) }
        }
    }

    /// 周辺機の待ち行列から呼ぶ
    func deliver(_ d: Data) {
        guard !closed else { return }
        if started { dataHandler?(d) } else if inbox.count < 64 { inbox.append(d) }
    }

    func send(_ d: Data) {
        queue.async {
            guard !self.closed else { return }
            self.pending += PeerBLE.chunks(d, max: self.central.maximumUpdateValueLength)
            self.flush()
        }
    }

    /// 周辺機の待ち行列から呼ぶ。送れるだけ送り、詰まったら `peripheralManagerIsReady` を待つ
    func flush() {
        guard let m = manager, !closed else { return }
        while let first = pending.first {
            guard m.updateValue(first, for: characteristic, onSubscribedCentrals: [central]) else { return }
            pending.removeFirst()
        }
    }

    /// 相手が離れた・Bluetooth が切れた
    func remoteClosed() {
        guard !closed else { return }
        closed = true
        pending = []
        stateHandler?(.closed)
    }

    /// こちらから閉じる（周辺機からは相手を切れないので、捨てるだけ。相手は返事が来ないのを見てつなぎ直す）
    func cancel() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.pending = []
            self.onCancel?()
        }
    }
}

// MARK: - トラックパッド役（中心）

/// トラックパッド役から画面役への Bluetooth の線 1 本。印（サービスの UUID）を探してつなぎ、知らせを受け始めたら ready
public final class BLEDialLink: NSObject, PeerTransport, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    public var stateHandler: ((PeerTransportState) -> Void)?
    public var dataHandler: ((Data) -> Void)?
    public let kind = "ble"

    private let service: CBUUID
    private var queue: DispatchQueue?
    private var cm: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var toScreen: CBCharacteristic?
    private var pending: [Data] = []
    private var ready = false
    private var done = false

    public init(psk: Data, service: CBUUID? = nil) {
        self.service = service ?? PeerBLE.serviceUUID(psk: psk)
        super.init()
    }

    public func start(queue: DispatchQueue) {
        self.queue = queue
        queue.async { self.cm = CBCentralManager(delegate: self, queue: queue, options: nil) }
    }

    private func fail(_ why: String) {
        guard !done else { return }
        PeerBLE.log?("ble pad fail \(why)")
        done = true
        stateHandler?(.failed(why))
        tearDown()
    }

    private func tearDown() {
        if let cm {
            if cm.isScanning { cm.stopScan() }
            if let p = peripheral { cm.cancelPeripheralConnection(p) }
        }
        peripheral = nil; toScreen = nil; pending = []
    }

    public func centralManagerDidUpdateState(_ c: CBCentralManager) {
        PeerBLE.log?("ble pad state=\(c.state.rawValue)")
        switch c.state {
        case .poweredOn:
            guard !done, peripheral == nil else { return }
            c.scanForPeripherals(withServices: [service], options: nil)
        case .poweredOff: fail("Bluetooth が切です")
        case .unauthorized: fail("Bluetooth の許可がありません")
        case .unsupported: fail("Bluetooth LE を使えません")
        default: break
        }
    }

    public func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard !done, peripheral == nil else { return }
        PeerBLE.log?("ble pad found rssi=\(rssi)")
        c.stopScan()
        peripheral = p
        p.delegate = self
        c.connect(p, options: nil)
    }

    public func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard !done else { return }
        PeerBLE.log?("ble pad connected")
        p.discoverServices([service])
    }

    public func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        fail("Bluetooth でつなげません（\(error?.localizedDescription ?? "?")）")
    }

    public func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard !done else { return }
        PeerBLE.log?("ble pad disconnected \(error?.localizedDescription ?? "")")
        done = true
        stateHandler?(.closed)
        peripheral = nil
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard !done else { return }
        guard let s = p.services?.first(where: { $0.uuid == service }) else { fail("画面役の Bluetooth の口がありません"); return }
        p.discoverCharacteristics([PeerBLE.toScreenUUID, PeerBLE.toPadUUID], for: s)
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard !done else { return }
        let cs = s.characteristics ?? []
        guard let w = cs.first(where: { $0.uuid == PeerBLE.toScreenUUID }),
              let n = cs.first(where: { $0.uuid == PeerBLE.toPadUUID }) else { fail("画面役の Bluetooth の口がありません"); return }
        toScreen = w
        p.setNotifyValue(true, for: n)
    }

    public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard !done, c.uuid == PeerBLE.toPadUUID else { return }
        if let error { fail("Bluetooth の知らせを受けられません（\(error.localizedDescription)）"); return }
        guard c.isNotifying, !ready else { return }
        ready = true
        PeerBLE.log?("ble pad notify on mtu=\(p.maximumWriteValueLength(for: .withoutResponse))")
        stateHandler?(.ready)
        flush()
    }

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard !done, c.uuid == PeerBLE.toPadUUID, let v = c.value, !v.isEmpty else { return }
        dataHandler?(v)
    }

    public func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { flush() }

    /// PeerConnection の待ち行列（＝この中心の待ち行列）から呼ばれる
    public func send(_ d: Data) {
        guard let queue else { return }
        queue.async {
            guard !self.done, let p = self.peripheral else { return }
            self.pending += PeerBLE.chunks(d, max: p.maximumWriteValueLength(for: .withoutResponse))
            self.flush()
        }
    }

    private func flush() {
        guard ready, !done, let p = peripheral, let w = toScreen else { return }
        while let first = pending.first, p.canSendWriteWithoutResponse {
            p.writeValue(first, for: w, type: .withoutResponse)
            pending.removeFirst()
        }
    }

    public func cancel() {
        guard let queue else { done = true; return }
        queue.async {
            guard !self.done else { return }
            self.done = true
            self.tearDown()
        }
    }
}

extension PeerDial {
    /// Bluetooth でつなぐ（合言葉が合って ready になったら返す。Bluetooth が切・許可なし・時間切れは nil）
    public static func connectBLE(psk: Data, label: String, service: CBUUID? = nil, timeout: TimeInterval = 3) async -> PeerConnection? {
        let race = DialRace(count: 1)
        return await withCheckedContinuation { cont in
            race.onDecide = { cont.resume(returning: $0) }
            let pc = PeerConnection(transport: BLEDialLink(psk: psk, service: service), psk: psk, isInitiator: true, label: label)
            race.conns = [pc]
            pc.onState = { [weak pc] st in
                guard let pc else { return }
                switch st {
                case .ready: race.won(pc)
                case .failed, .closed: race.lost(pc)
                case .connecting, .waiting: break
                }
            }
            pc.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { race.timedOut() }
        }
    }
}
