#if os(iOS)
import SwiftUI
import UIKit
import SwiftTerm
import ControlCore

/// ssh の端末 1 本（接続・シェル・届いた字を SwiftTerm へ・打った字を相手へ）
@MainActor
final class SSHTermSession: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case open
        case closed
        case failed(String)
    }

    @Published private(set) var phase: Phase = .connecting
    let host: HostProfile
    private weak var model: ControlModel?
    private var conn: SSHConnection?
    private var shell: SSHShell?
    private weak var view: TerminalView?
    private var pending: [Data] = []
    private var lastSize: (Int, Int) = (0, 0)
    private var startedOnce = false

    init(host: HostProfile, model: ControlModel) {
        self.host = host
        self.model = model
    }

    func attach(_ v: TerminalView) {
        view = v
        for d in pending { v.feed(byteArray: ArraySlice([UInt8](d))) }
        pending = []
        if !startedOnce { startedOnce = true; Task { await connect() } }
    }

    private func feed(_ d: Data) {
        if let v = view { v.feed(byteArray: ArraySlice([UInt8](d))) } else { pending.append(d) }
    }

    func connect() async {
        guard let model else { return }
        shell?.close(); conn?.close()
        phase = .connecting
        let c = model.makeConnection(for: host)
        conn = c
        do {
            try await c.connect()
            let cols = max(view?.getTerminal().cols ?? 80, 20), rows = max(view?.getTerminal().rows ?? 24, 5)
            let s = try await c.openShell(cols: cols, rows: rows, locale: host.locale,
                                         onData: { [weak self] d in Task { @MainActor in self?.feed(d) } },
                                         onClose: { [weak self] in Task { @MainActor in self?.closedByRemote() } })
            shell = s
            lastSize = (cols, rows)
            phase = .open
            model.hosts.touch(host.id)
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
            c.close()
        }
    }

    private func closedByRemote() {
        if phase == .open { phase = .closed }
    }

    func input(_ bytes: ArraySlice<UInt8>) {
        guard phase == .open else { return }
        shell?.write(Data(bytes))
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0, (cols, rows) != lastSize else { return }
        lastSize = (cols, rows)
        shell?.resize(cols: cols, rows: rows)
    }

    func disconnect() {
        shell?.close(); conn?.close()
        shell = nil; conn = nil
        phase = .closed
    }

    /// 貼り付け（日本語の文など）
    func paste(_ s: String) { input(ArraySlice(Array(s.utf8))) }
}

/// SwiftTerm の端末（UIKit）を SwiftUI に置く。特殊キーの帯（Esc・Ctrl・Tab・矢印など）は SwiftTerm の物を使う
struct SSHTermHost: UIViewRepresentable {
    let session: SSHTermSession
    let fontSize: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeUIView(context: Context) -> TerminalView {
        let v = TerminalView(frame: .zero, font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        v.terminalDelegate = context.coordinator
        v.nativeBackgroundColor = .black
        v.nativeForegroundColor = UIColor(white: 0.9, alpha: 1)
        v.keyboardAppearance = .dark
        v.optionAsMetaKey = true
        v.allowMouseReporting = false
        v.backgroundColor = .black
        v.accessibilityLabel = "端末"
        v.accessibilityIdentifier = "ssh-terminal"
        session.attach(v)
        DispatchQueue.main.async { _ = v.becomeFirstResponder() }
        return v
    }

    func updateUIView(_ v: TerminalView, context: Context) {
        if abs(v.font.pointSize - fontSize) > 0.1 {
            v.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let session: SSHTermSession
        init(_ s: SSHTermSession) { session = s }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor in session.resize(cols: newCols, rows: newRows) }
        }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            Task { @MainActor in session.input(data) }
        }
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let u = URL(string: link), u.scheme == "https" || u.scheme == "http" else { return }
            UIApplication.shared.open(u)
        }
        func bell(source: TerminalView) {}
        /// 端末の出力からクリップボードを書き換えさせない（OSC 52 は使わない）
        func clipboardCopy(source: TerminalView, content: Data) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// 端末の画面（つなぐ途中・切れた・失敗の覆いと、字の大きさ・貼り付け）
struct SSHTerminalScreen: View {
    @EnvironmentObject private var model: ControlModel
    @StateObject private var session: SSHTermSession
    @AppStorage(ControlModel.Pref.termFont) private var fontSize: Double = 13
    @Environment(\.dismiss) private var dismiss

    init(host: HostProfile, model: ControlModel) {
        _session = StateObject(wrappedValue: SSHTermSession(host: host, model: model))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            SSHTermHost(session: session, fontSize: fontSize)
                .padding(.horizontal, 2)
            overlay
        }
        .navigationTitle(session.host.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { fontSize = min(fontSize + 1, 28) } label: { Label("字を大きく", systemImage: "textformat.size.larger") }
                    Button { fontSize = max(fontSize - 1, 8) } label: { Label("字を小さく", systemImage: "textformat.size.smaller") }
                    Button { if let s = UIPasteboard.general.string { session.paste(s) } } label: { Label("貼り付け", systemImage: "doc.on.clipboard") }
                    Button { Task { await session.connect() } } label: { Label("つなぎ直す", systemImage: "arrow.clockwise") }
                    Button(role: .destructive) { session.disconnect(); dismiss() } label: { Label("切る", systemImage: "xmark") }
                } label: { Label("操作", systemImage: "ellipsis.circle") }
            }
        }
        .onDisappear { session.disconnect() }
    }

    @ViewBuilder private var overlay: some View {
        switch session.phase {
        case .open: EmptyView()
        case .connecting:
            VStack(spacing: 12) { ProgressView().tint(.white); Text("つないでいます…").foregroundStyle(.white.opacity(0.85)) }
        case .closed:
            VStack(spacing: 12) {
                Text("切れました").foregroundStyle(.white.opacity(0.9))
                Button("つなぎ直す") { Task { await session.connect() } }.buttonStyle(.borderedProminent)
            }
        case .failed(let m):
            VStack(spacing: 12) {
                Text(m).foregroundStyle(.white.opacity(0.9)).multilineTextAlignment(.center).padding(.horizontal)
                Button("つなぎ直す") { Task { await session.connect() } }.buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
#endif
