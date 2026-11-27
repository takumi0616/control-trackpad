#if os(iOS)
import SwiftUI
import ControlCore

/// 根の画面：下のタブ「接続先」「小さなパソコン」「鍵・設定」（計画書 §4）
public struct ControlRootView: View {
    @StateObject private var model: ControlModel

    public init() { _model = StateObject(wrappedValue: ControlModel()) }

    @State private var tab: Int = {
        switch LaunchFlags.route {
        case "pc-screen", "pad": return 1
        case "keys", "settings": return 2
        default: return 0
        }
    }()
    @State private var openKeys = LaunchFlags.route == "keys"
    @State private var openSettings = LaunchFlags.route == "settings"

    public var body: some View {
        TabView(selection: $tab) {
            NavigationStack { HostListView(hosts: model.hosts) }
                .tabItem { Label("接続先", systemImage: "desktopcomputer") }.tag(0)
            NavigationStack { PCModeView() }
                .tabItem { Label("小さなパソコン", systemImage: "laptopcomputer.and.iphone") }.tag(1)
            NavigationStack {
                List {
                    NavigationLink { KeyListView(keys: model.keys) } label: { Label("鍵", systemImage: "key.horizontal") }
                    NavigationLink { SettingsView() } label: { Label("設定", systemImage: "gearshape") }
                }
                .navigationTitle("鍵・設定")
                .navigationDestination(isPresented: $openKeys) { KeyListView(keys: model.keys) }
                .navigationDestination(isPresented: $openSettings) { SettingsView() }
            }
            .tabItem { Label("鍵・設定", systemImage: "gearshape") }.tag(2)
        }
        .environmentObject(model)
        // 初めての相手の鍵（ssh）：指紋を見せて、本人が決める
        .alert("初めての相手です", isPresented: Binding(get: { model.hostKeyPrompt != nil }, set: { if !$0 { model.answerHostKey(false) } }),
               presenting: model.hostKeyPrompt) { _ in
            Button("信頼してつなぐ") { model.answerHostKey(true) }
            Button("つながない", role: .cancel) { model.answerHostKey(false) }
        } message: { p in
            Text("\(p.host)（番号 \(p.port)）の鍵の指紋：\n\(p.keyType)\n\(p.fingerprint)\n\n相手の Mac・機体で確かめた指紋と同じなら、信頼してください。")
        }
    }
}

#endif
