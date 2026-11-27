import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Crypto

public enum SSHError: Error, LocalizedError {
    case connectFailed(String)
    case authenticationFailed
    case hostKeyRejected
    case hostKeyChanged(host: String, newFingerprint: String)
    case channelFailed(String)
    case timeout
    case closed

    public var errorDescription: String? {
        switch self {
        case .connectFailed(let m): "つながりません：\(m)"
        case .authenticationFailed: "ログインできません（ユーザー名・パスワード・鍵を確かめてください）"
        case .hostKeyRejected: "相手の鍵を信頼しなかったので、つなぎませんでした"
        case .hostKeyChanged(let h, let f): "\(h) の鍵が前と違います（なりすましの恐れ）。新しい指紋：\(f)"
        case .channelFailed(let m): "端末を開けません：\(m)"
        case .timeout: "時間切れです"
        case .closed: "切れました"
        }
    }
}

/// 初めて見る相手の鍵を、本人に見せて決めてもらう時の情報
public struct HostKeyPrompt: Sendable {
    public let host: String
    public let port: Int
    public let keyType: String
    public let fingerprint: String
    public let openSSHKey: String
}

public struct SSHCredentials {
    public var username: String
    public var password: String?
    public var privateKey: NIOSSHPrivateKey?
    public init(username: String, password: String? = nil, privateKey: NIOSSHPrivateKey? = nil) {
        self.username = username; self.password = password; self.privateKey = privateKey
    }
}

// MARK: - 認証

private final class ClientAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    let credentials: SSHCredentials
    private var triedKey = false
    private var triedPassword = false
    private let lock = NSLock()
    /// 試す物が尽きた時に呼ぶ（接続を閉じる。閉じないと相手の待ち時間〈sshd は 120 秒〉まで止まる）
    var onExhausted: (() -> Void)?
    init(_ c: SSHCredentials) { credentials = c }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods, nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        lock.lock(); defer { lock.unlock() }
        if let key = credentials.privateKey, !triedKey, availableMethods.contains(.publicKey) {
            triedKey = true
            nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: credentials.username, serviceName: "ssh-connection", offer: .privateKey(.init(privateKey: key))))
            return
        }
        if let pw = credentials.password, !pw.isEmpty, !triedPassword, availableMethods.contains(.password) {
            triedPassword = true
            nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: credentials.username, serviceName: "ssh-connection", offer: .password(.init(password: pw))))
            return
        }
        nextChallengePromise.succeed(nil)   // 試す物が尽きた
        onExhausted?()
    }
}

private final class HostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let host: String, port: Int
    let store: KnownHostsStore
    let confirm: @Sendable (HostKeyPrompt) async -> Bool
    /// 鍵が変わっていた時に、その情報を後で読めるように
    private(set) var changed: (String)?
    /// 本人が相手の鍵を断った
    private(set) var rejected = false
    init(host: String, port: Int, store: KnownHostsStore, confirm: @escaping @Sendable (HostKeyPrompt) async -> Bool) {
        self.host = host; self.port = port; self.store = store; self.confirm = confirm
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        let fp = SSHFingerprint.fingerprint(ofOpenSSHKey: line) ?? "?"
        let type = line.split(separator: " ").first.map(String.init) ?? "?"
        switch store.check(host: host, port: port, openSSHKey: line) {
        case .match:
            validationCompletePromise.succeed(())
        case .changed:
            changed = fp
            validationCompletePromise.fail(SSHError.hostKeyChanged(host: host, newFingerprint: fp))
        case .unknown:
            let prompt = HostKeyPrompt(host: host, port: port, keyType: type, fingerprint: fp, openSSHKey: line)
            let store = self.store, host = self.host, port = self.port
            Task {
                if await confirm(prompt) {
                    store.remember(host: host, port: port, openSSHKey: line)
                    validationCompletePromise.succeed(())
                } else {
                    self.rejected = true
                    validationCompletePromise.fail(SSHError.hostKeyRejected)
                }
            }
        }
    }
}

// MARK: - 子チャネルの受け口

/// 端末（shell）や 1 回きりの命令（exec）の入出力。届いた字を onData へ、切れたら onClose へ。
private final class SessionHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    var onData: (@Sendable (Data, Bool) -> Void)?    // (中身, 標準エラーか)
    var onExit: (@Sendable (Int?) -> Void)?
    var onClose: (@Sendable () -> Void)?
    private var exitStatus: Int?

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let d = unwrapInboundIn(data)
        guard case .byteBuffer(let buf) = d.data else { return }
        let bytes = Data(buf.readableBytesView)
        switch d.type {
        case .channel: onData?(bytes, false)
        case .stdErr: onData?(bytes, true)
        default: break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let e = event as? SSHChannelRequestEvent.ExitStatus { exitStatus = e.exitStatus; onExit?(e.exitStatus) }
        else { context.fireUserInboundEventTriggered(event) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose?()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buf = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))), promise: promise)
    }
}

/// 通信の誤り（相手の鍵の確かめの失敗など）が来たら、すぐ閉じる（相手の待ち時間まで止まらないように）
private final class CloseOnError: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

public final class SSHShell: @unchecked Sendable {
    fileprivate let channel: Channel
    init(channel: Channel) { self.channel = channel }

    public func write(_ data: Data) {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        channel.writeAndFlush(buf, promise: nil)
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        let ev = SSHChannelRequestEvent.WindowChangeRequest(terminalCharacterWidth: cols, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0)
        channel.triggerUserOutboundEvent(ev, promise: nil)
    }

    public func close() { channel.close(promise: nil) }
}

// MARK: - 接続

public final class SSHConnection: @unchecked Sendable {
    public let host: String
    public let port: Int
    private let credentials: SSHCredentials
    private let knownHosts: KnownHostsStore
    private let confirmHostKey: @Sendable (HostKeyPrompt) async -> Bool
    private var channel: Channel?
    private var validator: HostKeyValidator?
    public var onClose: (@Sendable () -> Void)?
    /// 実際につなぐ先（近くで直接つなぐ時の手元の受け口 127.0.0.1:番号）。ホスト鍵の照合は host・port のまま（同じ Mac として覚えた鍵で確かめる）
    public var dial: (host: String, port: Int)?

    public init(host: String, port: Int, credentials: SSHCredentials, knownHosts: KnownHostsStore, confirmHostKey: @escaping @Sendable (HostKeyPrompt) async -> Bool) {
        self.host = host; self.port = port; self.credentials = credentials
        self.knownHosts = knownHosts; self.confirmHostKey = confirmHostKey
    }

    public var isOpen: Bool { channel?.isActive ?? false }

    /// つなぐ（ホスト鍵の確認まで）。ログインの成否は最初の端末・命令を開く時に分かる。
    public func connect(timeout: TimeInterval = 12) async throws {
        let group = NIOSingletons.posixEventLoopGroup
        let auth = ClientAuth(credentials)
        let validator = HostKeyValidator(host: host, port: port, store: knownHosts, confirm: confirmHostKey)
        self.validator = validator
        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(Int64(timeout)))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: validator)),
                                            allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(CloseOnError())
                    auth.onExhausted = { [weak channel] in channel?.close(promise: nil) }
                }
            }
        do {
            let ch = try await bootstrap.connect(host: dial?.host ?? host, port: dial?.port ?? port).get()
            self.channel = ch
            ch.closeFuture.whenComplete { [weak self] _ in self?.onClose?() }
        } catch let e as SSHError {
            throw e
        } catch {
            throw SSHError.connectFailed(Self.describe(error))
        }
    }

    static func describe(_ e: Error) -> String {
        let s = "\(e)"
        if s.contains("connectTimeout") { return "時間切れ（相手に届きません）" }
        if s.contains("Connection refused") || s.contains("connection refused") { return "相手が受け付けていません（ssh が入っていない・ポート違い）" }
        return s
    }

    private func openSession(configure: @escaping (SessionHandler) -> Void) async throws -> (Channel, SessionHandler) {
        guard let channel else { throw SSHError.closed }
        let handler = SessionHandler()
        configure(handler)
        let promise = channel.eventLoop.makePromise(of: Channel.self)
        // NIOSSHHandler は通信の輪（event loop）の上でだけ触ってよい（外から createChannel を呼ぶと NIO の前提の確かめで落ちる。
        // 2026-11-27 Air の使い捨て sshd の試験で見つけた）
        channel.eventLoop.execute {
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise) { child, type in
                    guard type == .session else { return child.eventLoop.makeFailedFuture(SSHError.channelFailed("種類が違います")) }
                    return child.eventLoop.makeCompletedFuture { try child.pipeline.syncOperations.addHandler(handler) }
                }
            } catch {
                promise.fail(error)
            }
        }
        do {
            let child = try await promise.futureResult.get()
            return (child, handler)
        } catch {
            if let c = validator?.changed { throw SSHError.hostKeyChanged(host: host, newFingerprint: c) }
            if validator?.rejected == true { throw SSHError.hostKeyRejected }
            if let e = error as? SSHError { throw e }
            // ログインに失敗すると、接続ごと閉じられて子チャネルが作れない
            if !(channel.isActive) { throw SSHError.authenticationFailed }
            throw SSHError.channelFailed("\(error)")
        }
    }

    /// 対話の端末（PTY 付き）を開く
    public func openShell(cols: Int, rows: Int, term: String = "xterm-256color", locale: String = "",
                          onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) async throws -> SSHShell {
        let (child, _) = try await openSession { h in
            h.onData = { d, _ in onData(d) }
            h.onClose = onClose
        }
        if !locale.isEmpty {
            child.triggerUserOutboundEvent(SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "LANG", value: locale), promise: nil)
        }
        child.triggerUserOutboundEvent(SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false, term: term, terminalCharacterWidth: max(cols, 1), terminalRowHeight: max(rows, 1),
            terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:])), promise: nil)
        child.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: false), promise: nil)
        return SSHShell(channel: child)
    }

    public struct ExecResult { public var status: Int?; public var stdout: Data; public var stderr: Data }

    /// 命令を 1 つ流して、終わるまで待つ（標準入力に stdin を渡せる）
    public func exec(_ command: String, stdin: Data? = nil, timeout: TimeInterval = 15) async throws -> ExecResult {
        let box = ExecBox()
        let (child, _) = try await openSession { h in
            h.onData = { d, isErr in box.append(d, isErr: isErr) }
            h.onExit = { box.setStatus($0) }
            h.onClose = { box.finish() }
        }
        child.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false), promise: nil)
        if let stdin {
            var buf = child.allocator.buffer(capacity: stdin.count)
            buf.writeBytes(stdin)
            child.writeAndFlush(buf, promise: nil)
            // 標準入力を閉じる（半閉じ）
            child.close(mode: .output, promise: nil)
        }
        return try await withThrowingTaskGroup(of: ExecResult.self) { g in
            g.addTask { await box.wait() }
            g.addTask { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); child.close(promise: nil); throw SSHError.timeout }
            let r = try await g.next()!
            g.cancelAll()
            return r
        }
    }

    public func close() {
        channel?.close(promise: nil)
        channel = nil
    }
}

private final class ExecBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data(), err = Data()
    private var status: Int?
    private var done = false
    private var waiters: [CheckedContinuation<SSHConnection.ExecResult, Never>] = []

    func append(_ d: Data, isErr: Bool) { lock.lock(); if isErr { err.append(d) } else { out.append(d) }; lock.unlock() }
    func setStatus(_ s: Int?) { lock.lock(); status = s; lock.unlock() }
    func finish() {
        lock.lock()
        done = true
        let r = SSHConnection.ExecResult(status: status, stdout: out, stderr: err)
        let w = waiters; waiters = []
        lock.unlock()
        w.forEach { $0.resume(returning: r) }
    }
    func wait() async -> SSHConnection.ExecResult {
        await withCheckedContinuation { c in
            lock.lock()
            if done { let r = SSHConnection.ExecResult(status: status, stdout: out, stderr: err); lock.unlock(); c.resume(returning: r) }
            else { waiters.append(c); lock.unlock() }
        }
    }
}
