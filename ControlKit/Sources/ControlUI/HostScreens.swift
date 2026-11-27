#if os(iOS)
import SwiftUI
import ControlCore

/// 接続先の一覧（押すと「端末」「画面」）
struct HostListView: View {
    @EnvironmentObject private var model: ControlModel
    @ObservedObject var hosts: HostStore
    @State private var editing: HostProfile?
    @State private var isNew = false
    @State private var openMock = LaunchFlags.route == "vnc"

    var body: some View {
        List {
            if hosts.hosts.isEmpty {
                ContentUnavailableView("接続先がありません", systemImage: "desktopcomputer",
                                       description: Text("右上の ＋ から、Mac や機体の住所とユーザー名を足してください。パスワードはこの iPhone の中（Keychain）だけに置きます。"))
                    .listRowBackground(Color.clear)
            }
            if LaunchFlags.mockVNC {
                // 確かめ用（-CTL_MOCK_VNC 1）：つながずに見本の絵を出す。保存しない
                Section("見本") {
                    NavigationLink { VNCScreen(host: LaunchFlags.mockHost, model: model) } label: {
                        Label("見本の画面", systemImage: "display")
                    }
                    .accessibilityIdentifier("mock-vnc")
                }
            }
            ForEach(sorted) { h in
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(h.displayName).font(.headline)
                        Text("\(h.username)・ssh \(h.sshPort)・画面 \(h.vncPort)・\(h.authMethod == .key ? "鍵" : "パスワード")")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        NavigationLink { SSHTerminalScreen(host: h, model: model) } label: {
                            Label("端末", systemImage: "terminal")
                        }
                        .accessibilityIdentifier("host-ssh")
                    }
                    NavigationLink { VNCScreen(host: h, model: model) } label: { Label("画面", systemImage: "display") }
                        .accessibilityIdentifier("host-vnc")
                }
                .swipeActions {
                    Button("消す", role: .destructive) { hosts.delete(h) }
                    Button("直す") { isNew = false; editing = h }.tint(.blue)
                }
                .contextMenu {
                    Button { isNew = false; editing = h } label: { Label("直す", systemImage: "pencil") }
                    Button(role: .destructive) { hosts.delete(h) } label: { Label("消す", systemImage: "trash") }
                }
            }
        }
        .navigationTitle("接続先")
        .navigationDestination(isPresented: $openMock) { VNCScreen(host: LaunchFlags.mockHost, model: model) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { isNew = true; editing = HostProfile() } label: { Label("足す", systemImage: "plus") }
                    .accessibilityIdentifier("host-add")
            }
        }
        .sheet(item: $editing) { h in
            NavigationStack { HostEditView(host: h, isNew: isNew) }
        }
    }

    private var sorted: [HostProfile] {
        hosts.hosts.sorted { ($0.lastUsed ?? .distantPast, $1.name) > ($1.lastUsed ?? .distantPast, $0.name) }
    }
}

/// 接続先の編集。パスワードは Keychain へ（空欄のままなら変えない）
struct HostEditView: View {
    @EnvironmentObject private var model: ControlModel
    @Environment(\.dismiss) private var dismiss
    @State var host: HostProfile
    let isNew: Bool
    @State private var sshPassword = ""
    @State private var vncPassword = ""
    @State private var clearSSH = false
    @State private var scanningRelay = false
    @State private var relayError: String?
    @State private var registering: MacRegistration?

    var body: some View {
        Form {
            Section("接続先") {
                TextField("名前（例：Air）", text: $host.name)
                TextField("住所（名前か IP）", text: $host.address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("ユーザー名", text: $host.username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Section {
                Picker("ログインの方法", selection: $host.authMethod) {
                    Text("パスワード").tag(HostProfile.AuthMethod.password)
                    Text("鍵").tag(HostProfile.AuthMethod.key)
                }
                if host.authMethod == .key {
                    Picker("鍵", selection: $host.keyID) {
                        Text("選んでいない").tag(UUID?.none)
                        ForEach(model.keys.keys) { k in Text(k.name).tag(UUID?.some(k.id)) }
                    }
                }
                SecureField(isNew ? "パスワード" : "パスワード（変える時だけ）", text: $sshPassword)
                Stepper("ssh の番号 \(host.sshPort)", value: $host.sshPort, in: 1...65535)
            } header: { Text("端末（ssh）") } footer: {
                Text("鍵で入れない時は、パスワードを試します。パスワードはこの iPhone の Keychain だけに置き、どこにも送りません。")
            }
            Section {
                TextField("画面共有のユーザー名（空なら ssh と同じ）", text: $host.vncUsername)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("画面共有のパスワード（空なら ssh と同じ）", text: $vncPassword)
                Stepper("画面の番号 \(host.vncPort)", value: $host.vncPort, in: 1...65535)
                Toggle("日本語は ssh で貼り付けて送る（相手が Mac）", isOn: $host.pasteViaSSH)
            } header: { Text("画面（VNC・Mac の画面共有）") }
            Section {
                if model.hosts.relayPairing(for: host) != nil {
                    Label("組になっています（網が無い時は、近くで直接つなぐ）", systemImage: "checkmark.circle").foregroundStyle(.green)
                    Button(role: .destructive) { model.hosts.setRelayPairing(nil, for: host) } label: { Label("直接の組を外す", systemImage: "trash") }
                } else {
                    Button { scanningRelay = true } label: { Label("Mac の受け手の QR を読む", systemImage: "qrcode.viewfinder") }
                }
            } header: { Text("近くで直接つなぐ（網なし）") } footer: {
                Text("Mac の Control（受け手）のメニュー →「iPhone を登録する（QR を出す）」の QR を読み、Mac で「登録する」を押します。組にすると、画面を開くたびにまず近くの Mac を 2.5 秒探し、見つかれば Wi-Fi の親機や Tailscale が無くても、AirDrop と同じ端末どうしの Wi-Fi で直接つなぎます。画面共有のログインはいつもどおり要ります。")
            }
            Section("メモ") { TextField("メモ", text: $host.note, axis: .vertical) }
        }
        .sheet(isPresented: $scanningRelay) {
            QRScanSheet { text in
                scanningRelay = false
                if let p = PairingPayload.decode(text), p.isOneTime {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { registering = MacRegistration(payload: p) }
                } else if let p = PairingPayload.decode(text) { model.hosts.setRelayPairing(p, for: host) }
                else { relayError = "この QR は Control の受け手の QR ではありません" }
            }
        }
        .sheet(item: $registering) { reg in
            MacRegistrationSheet(reg: reg) { saved in model.hosts.setRelayPairing(saved, for: host) }
        }
        .alert("読み取れません", isPresented: Binding(get: { relayError != nil }, set: { if !$0 { relayError = nil } })) {
            Button("閉じる", role: .cancel) { relayError = nil }
        } message: { Text(relayError ?? "") }
        .navigationTitle(isNew ? "接続先を足す" : "接続先を直す")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("やめる") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    host.address = host.address.trimmingCharacters(in: .whitespacesAndNewlines)
                    host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.hosts.upsert(host, sshPassword: sshPassword.isEmpty ? nil : sshPassword,
                                       vncPassword: vncPassword.isEmpty ? nil : vncPassword)
                    dismiss()
                }
                .disabled(host.address.isEmpty || host.username.isEmpty)
            }
        }
    }
}

#endif
