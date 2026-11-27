#if os(iOS)
import SwiftUI
import CoreBluetooth
import ControlCore

/// Mac の受け手に、この iPhone を登録する（2026-11-28・製品向けのセキュリティ）。
///
/// Mac の QR には「一回きりの鍵」（5 分・1 回）しか入っていない。それでつなぎ、両方の画面に同じ 6 桁が出たら、
/// 本人が Mac で「登録する」を押す。すると Mac から、この iPhone だけの鍵が届く（Keychain に置く）。
/// QR を横から撮られても、Mac で押さなければ登録されない。1 台ずつ Mac から取り消せる。
@MainActor
final class MacRegistration: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case connecting
        case confirm(String)
        case done
        case failed(String)
    }

    let id = UUID()
    let payload: PairingPayload
    @Published private(set) var phase: Phase = .connecting
    /// 登録できた時の中身（この iPhone だけの鍵・Bluetooth の印・直接の線の鍵）
    private(set) var result: PairingPayload?
    private var pc: PeerConnection?
    private var newKey: (id: String, key: Data)?
    private var started = false

    init(payload: PairingPayload) { self.payload = payload }

    func start() {
        guard !started else { return }
        started = true
        guard payload.isOneTime, let key = payload.keyData, let svc = payload.svc else {
            phase = .failed("この QR は登録に使えません。Mac のメニューから QR を出し直してください")
            return
        }
        phase = .connecting
        Task {
            let c = await PeerDial.connectBLE(psk: key, label: ControlModel.deviceDisplayName(), service: CBUUID(string: svc), timeout: 12)
            guard let c else {
                phase = .failed("Mac が見つかりません。Mac の近くで、iPhone と Mac の Bluetooth が入になっているか、QR の時間（5 分）が過ぎていないか確かめてください")
                return
            }
            pc = c
            phase = .confirm(c.confirmCode ?? "")
            Diag.log("mac register connected")
            c.onMessage = { [weak self] m in Task { @MainActor in self?.receive(m) } }
            c.onState = { [weak self] st in
                Task { @MainActor in
                    guard let self else { return }
                    switch st {
                    case .failed, .closed:
                        if case .confirm = self.phase { self.phase = .failed("Mac との線が切れました。もう一度 QR を読んでください") }
                    default: break
                    }
                }
            }
            // 2 分たっても答えが無ければやめる
            try? await Task.sleep(nanoseconds: 130_000_000_000)
            if case .confirm = phase { cancel(); phase = .failed("Mac で答えが無かったので、やめました") }
        }
    }

    private func receive(_ m: PeerMessage) {
        guard case .command(let c) = m else { return }
        if let ok = PairingCommand.parseOK(c) {
            newKey = ok
        } else if c.hasPrefix(PairingCommand.relayKeyPrefix), let nk = newKey,
                  let rk = Data(base64Encoded: String(c.dropFirst(PairingCommand.relayKeyPrefix.count))), rk.count == 32 {
            result = PairingPayload(name: payload.name, key: nk.key, addresses: [], port: payload.port)
                .with(service: payload.svc, relay: rk)
            Diag.log("mac register done")
            phase = .done
            cancel()
        } else if c == PairingCommand.refused {
            phase = .failed("Mac で「登録しない」が押されました")
            cancel()
        }
    }

    func cancel() { pc?.cancel(); pc = nil }
}

/// 登録の画面（QR を読んだ後に出る）
struct MacRegistrationSheet: View {
    @ObservedObject var reg: MacRegistration
    var onDone: (PairingPayload) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                switch reg.phase {
                case .connecting:
                    ProgressView()
                    Text("「\(reg.payload.name)」に Bluetooth でつないでいます…").multilineTextAlignment(.center)
                case .confirm(let code):
                    Image(systemName: "lock.shield").font(.system(size: 44)).foregroundStyle(.tint)
                    Text("Mac に出ている番号と同じか確かめてください").font(.headline).multilineTextAlignment(.center)
                    Text(code).font(.system(size: 44, weight: .semibold, design: .monospaced)).accessibilityIdentifier("pair-code")
                    Text("同じなら、Mac で「登録する」を押してください。違う時は Mac で「登録しない」を押し、この画面を閉じてください。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                case .done:
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(.green)
                    Text("登録しました").font(.headline)
                case .failed(let m):
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 44)).foregroundStyle(.orange)
                    Text(m).multilineTextAlignment(.center)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Mac に登録")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(reg.phase == .done ? "閉じる" : "やめる") { reg.cancel(); dismiss() }
                }
            }
        }
        .onAppear { if reg.phase == .connecting { reg.start() } }
        .onChange(of: reg.phase) { _, p in
            if p == .done, let r = reg.result {
                onDone(r)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { dismiss() }
            }
        }
        .interactiveDismissDisabled(reg.phase == .connecting)
    }
}
#endif
