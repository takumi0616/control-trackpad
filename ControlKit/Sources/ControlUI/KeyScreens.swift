#if os(iOS)
import SwiftUI
import UIKit
import ControlCore

/// 鍵の管理（作る・公開鍵を見せてコピー・取り込む・消す）。
/// 方針：Control 専用で端末ごとに 1 本・できれば Secure Enclave（書き出せない）・注記で端末が分かる。
/// 公開鍵を機体の authorized_keys へ足すのは本人（足す前に指揮・本人の許可。アプリは足さない）
struct KeyListView: View {
    @EnvironmentObject private var model: ControlModel
    @ObservedObject var keys: KeyStore
    @State private var newName = ControlModel.defaultKeyName()
    @State private var showImport = false
    @State private var importName = ""
    @State private var importPEM = ""
    @State private var importError: String?
    @State private var confirmDelete: SSHKeyInfo?

    var body: some View {
        List {
            Section {
                TextField("鍵の注記", text: $newName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button {
                    keys.generatePreferred(name: newName.isEmpty ? ControlModel.defaultKeyName() : newName)
                } label: { Label("この iPhone の鍵を作る", systemImage: "key.horizontal") }
                .accessibilityIdentifier("key-generate")
            } header: { Text("作る") } footer: {
                Text(KeyStore.secureEnclaveAvailable
                     ? "Secure Enclave（この iPhone の中の書き出せない置き場）に作ります。公開鍵だけを見せます。"
                     : "この端末では Secure Enclave が使えないので、ed25519 の鍵を Keychain に作ります。")
            }
            if !keys.keys.isEmpty {
                Section("鍵") {
                    ForEach(keys.keys) { k in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(k.name).font(.headline)
                                Spacer()
                                Text(k.isSecureEnclave ? "Secure Enclave" : "ed25519").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(k.fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Text(k.publicKey).font(.caption2.monospaced()).lineLimit(3).textSelection(.enabled)
                            HStack {
                                Button { UIPasteboard.general.string = k.publicKey } label: { Label("公開鍵をコピー", systemImage: "doc.on.doc") }
                                ShareLink(item: k.publicKey) { Label("送る", systemImage: "square.and.arrow.up") }
                            }
                            .buttonStyle(.bordered).font(.footnote)
                        }
                        .swipeActions { Button("消す", role: .destructive) { confirmDelete = k } }
                    }
                }
            }
            Section {
                Button { showImport = true } label: { Label("OpenSSH の秘密鍵を取り込む（ed25519）", systemImage: "square.and.arrow.down") }
            } footer: {
                Text("取り込みは予備です。普段は、この iPhone で作った鍵を使ってください。")
            }
        }
        .navigationTitle("鍵")
        .sheet(isPresented: $showImport) {
            NavigationStack {
                Form {
                    TextField("名前", text: $importName)
                    TextField("-----BEGIN OPENSSH PRIVATE KEY----- …", text: $importPEM, axis: .vertical)
                        .font(.caption.monospaced()).lineLimit(6...12)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let e = importError { Text(e).foregroundStyle(.red) }
                }
                .navigationTitle("鍵を取り込む")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("やめる") { importPEM = ""; showImport = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("取り込む") {
                            do {
                                try keys.importOpenSSH(name: importName.isEmpty ? "取り込んだ鍵" : importName, pem: importPEM)
                                importPEM = ""; importError = nil; showImport = false
                            } catch { importError = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
                        }
                    }
                }
            }
        }
        .confirmationDialog("この鍵を消しますか？", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { k in
            Button("消す", role: .destructive) { keys.delete(k) }
        } message: { _ in Text("この iPhone から鍵が消えます。機体の authorized_keys に足した行は、別に消してください。") }
    }
}

/// 設定（トラックパッドの速さ・端末の字）。指の決まり（タップでクリック・3 本指・スクロールの向き・軌跡の速さ）は、
/// 画面共有でつないだ Mac の設定を読んで合わせる（11/27 本人「接続したmacの設定と全く一緒にしたい」）
struct SettingsView: View {
    @AppStorage(ControlModel.Pref.padSpeedScale) private var speed: Double = 1.0
    @AppStorage(ControlModel.Pref.padAccel) private var accel: Double = 1.0
    @AppStorage(ControlModel.Pref.scrollSpeed) private var scrollSpeed: Double = 1.0
    @AppStorage(ControlModel.Pref.holdToPress) private var holdToPress = false
    @AppStorage(ControlModel.Pref.pressClick) private var pressClick = false
    @AppStorage(ControlModel.Pref.preferBluetooth) private var preferBluetooth = true
    @AppStorage(ControlModel.Pref.windowsTaps) private var windowsTaps = true
    @State private var testingHaptics = false
    @AppStorage(ControlModel.Pref.termFont) private var font: Double = 13
    @AppStorage(ControlModel.Pref.cursorScale) private var cursorScale: Double = 1.0
    @AppStorage(ControlModel.Pref.doubleTapWindow) private var doubleTapWindow: Double = TrackpadEngine.Settings().doubleTapWindow
    @AppStorage(TouchRecorder.prefKey) private var touchLog = false

    var body: some View {
        Form {
            Section {
                LabeledContent("ポインタの速さ（Mac の設定に掛ける）") {
                    HStack { Slider(value: $speed, in: 0.5...2); Text(String(format: "×%.1f", speed)).monospacedDigit().frame(width: 44) }
                }
                LabeledContent("加速") { Slider(value: $accel, in: 0...3) }
                LabeledContent("スクロールの速さ") { Slider(value: $scrollSpeed, in: 0.3...5) }
                Toggle("Windows のようなタップ（2 回でダブルクリック・たたいて置いたまま震えたらなぞってドラッグ）", isOn: $windowsTaps)
                LabeledContent("ダブルクリックの間隔") {
                    HStack { Slider(value: $doubleTapWindow, in: 0.3...1.0, step: 0.05); Text(String(format: "%.2f 秒", doubleTapWindow)).monospacedDigit().frame(width: 64) }
                }
                Toggle("押し込みでクリック（切の時はタップでクリック）", isOn: $pressClick)
                if pressClick { Toggle("指を止めて押し続けても押し込みにする（予備）", isOn: $holdToPress) }
                Button {
                    Task { testingHaptics = true; await HapticSelfTest.run(); testingHaptics = false }
                } label: { Label(testingHaptics ? "震わせています（3 回）…" : "震えを試す（3 種類を順に）", systemImage: "iphone.radiowaves.left.and.right") }
                    .disabled(testingHaptics)
            } header: { Text("トラックパッド") } footer: {
                Text("押し込みでクリックは既定で切です（iPhone のガラスは押す力を測れず、誤って押し込みになりやすいため）。切の時は、軽くたたく＝クリック・2 回＝ダブルクリック・たたいて 2 回目を置いたまま震えるまで待ってなぞる＝ドラッグ・2 本指でたたく＝右クリックです。1 回のクリックは、ダブルクリックの 1 回目と分けるため「ダブルクリックの間隔」の分だけ遅れて効きます（ダブルが 1 回ずつに分かれる時は長く、1 回のクリックが遅いと感じる時は短く）。入れた時の押し込みは、指を置いたまま一気に押し込んだ時の iPhone の揺れで決めます（iPhone のガラスは押す力を測れないため。机に置いて使うと拾いやすい）。効かない時だけ予備を入れてください。「震えを試す」で 1 つも震えない時は、iPhone の設定 → アクセシビリティ → タッチ →「バイブレーション」と、設定 → サウンドと触覚 →「システムの触覚」を入れてください。タップでクリック・副ボタンのクリック・クリックの強さ・強めのクリック・3 本指の操作・スクロールの向き・軌跡の速さは、画面共有でつないだ Mac の設定（システム設定 → トラックパッド）を ssh で読んで合わせます。読めない時は前に読んだ設定か、Mac の初期の設定で動きます。")
            }
            Section {
                Toggle("Bluetooth を先に試す", isOn: $preferBluetooth)
                LabeledContent("ポインタの大きさ（画面役）") {
                    HStack { Slider(value: $cursorScale, in: 0.5...2, step: 0.1); Text(String(format: "×%.1f", cursorScale)).monospacedDigit().frame(width: 44) }
                }
            } header: { Text("2 台の線（小さなパソコン）") } footer: {
                Text("トラックパッド役は、開くと前に組にした画面役へ、まず Bluetooth で 8 秒試し、つながらなければ Wi-Fi（同じ網・Tailscale）でつなぎます。Wi-Fi でつながった後も、8 秒ごとに Bluetooth を試して乗り換えます。切ると Wi-Fi だけ。画面役は両方で待ちます。ポインタの大きさは ×1.0 で Mac の画面の上と同じ比（小さすぎる時だけ 10pt まで広げる）。")
            }
            Section("端末") {
                Stepper("字の大きさ \(Int(font))", value: $font, in: 8...28)
            }
            Section {
                Toggle("操作の記録を残す（改善のため）", isOn: $touchLog)
                    .onChange(of: touchLog) { _, _ in TouchRecorder.shared.refreshEnabled() }
            } header: { Text("記録") } footer: {
                Text("入にすると、トラックパッドの指の動きとクリックの判定を、この iPhone の中だけに残します（どこへも送りません・最大 3GB・古い物から消す）。押した文字の中身は残しません。既定は切です。")
            }
        }
        .navigationTitle("設定")
    }
}
#endif
