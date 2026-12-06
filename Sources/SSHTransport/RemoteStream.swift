import Foundation
import TetherCore

/// A long-running remote script whose output is delivered in chunks, e.g. a monitoring loop.
/// It rides on the shared ControlMaster connection, so it costs one channel instead of a new
/// ssh process for every refresh.
public final class RemoteStream: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var buffer = Data()
    /// Something arrived from the remote side (so the login itself worked).
    private(set) var receivedAny = false
    private var stopped = false
    private var env: [String: String] = [:]

    /// Called on the main queue for every complete record (text up to and including `separator`).
    public var onRecord: ((String) -> Void)?
    /// Optionally parse each record on its pipe reader, in arrival order. Configure before start.
    public typealias RecordDelivery = @MainActor @Sendable () -> Void
    public var prepareRecord: (@Sendable (String) -> RecordDelivery)?
    /// Called on the main queue when the stream ends, with stderr text.
    public var onEnd: ((Int32, String) -> Void)?

    private let separator: Data
    /// Windows hosts write CRLF; records are normalized to LF.
    private var normalizeLineEndings = false

    public init(separator: String) {
        precondition(!separator.isEmpty)
        self.separator = Data(separator.utf8)
    }

    public func start(executor: RemoteExecutor, script: String, arguments: [String], purpose: String) {
        start(executor: executor, script: RemoteScript(script), platform: .posix, arguments: arguments, purpose: purpose)
    }

    /// Starts the variant of `script` for `platform` (resolve it first with `resolvedPlatform()`).
    /// A remote stream first gets its host's shared connection (it never signs in for quiet work);
    /// without sharing, it waits for a sign-in in progress and for the host to need nobody.
    public func start(executor: RemoteExecutor, script remoteScript: RemoteScript, platform: RemotePlatform,
                      arguments: [String], purpose: String) {
        guard !executor.target.isLocal else {
            launch(executor: executor, script: remoteScript, platform: platform, arguments: arguments, purpose: purpose)
            return
        }
        // Getting the connection has a limit of its own (the user answering a question does not
        // count), and `stop` ends the wait.
        let host = ConnectionGate.key(executor.target.key)
        let preparing = Task {
            let prepared = await Deadline.run(seconds: 90, paused: { AskPassBridge.shared.waitsOnUser(where: { ConnectionGate.key($0) == host }) }) {
                await executor.prepared(purpose: purpose)
            }
            guard !Task.isCancelled, !self.lock.withLock({ self.stopped }) else { return }
            switch prepared {
            case .ready(let ready)?:
                self.launch(executor: ready, script: remoteScript, platform: platform, arguments: arguments, purpose: purpose)
            case .refused(let result)?:
                DispatchQueue.main.async { self.onEnd?(result.status, result.errorOutput) }
            case nil:
                DispatchQueue.main.async { self.onEnd?(255, RemoteExecutor.noAnswerMessage(executor.target)) }
            }
        }
        lock.withLock { self.preparing = preparing }
    }

    /// The connection being got for it (ended by `stop`).
    private var preparing: Task<Void, Never>?

    private func launch(executor: RemoteExecutor, script remoteScript: RemoteScript, platform: RemotePlatform,
                        arguments: [String], purpose: String) {
        guard !lock.withLock({ stopped }) else { return }
        var stdinData: Data
        if executor.target.isLocal {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-s", "--"] + arguments
            stdinData = Data(remoteScript.posix.utf8)
            stdinData.append(0x0a)
        } else {
            let call: (command: String, input: Data)
            do {
                call = try executor.invocation(remoteScript, arguments: arguments, platform: platform, extra: nil)
            } catch {
                DispatchQueue.main.async { self.onEnd?(127, error.localizedDescription) }
                return
            }
            stdinData = call.input
            normalizeLineEndings = platform.isWindows
            process.executableURL = URL(fileURLWithPath: executor.options.sshBinary)
            process.arguments = executor.options.batchArguments(target: executor.target, remoteCommand: call.command,
                                                                quiet: SSHOptions.isQuietPurpose(purpose))
        }
        env = AskPassBridge.shared.environment(for: executor.target.key, purpose: purpose)
        let quiet = SSHOptions.isQuietPurpose(purpose), local = executor.target.isLocal, key = executor.target.key
        let shared = executor.options.usesSharedConnection
        process.environment = ChildEnvironment.base.merging(env) { $1 }
        let askPass = env
        // Checked pipes: with no descriptor left, the stream fails instead of crashing the app.
        guard let out = ChildPipe(), let err = ChildPipe(), let input = ChildPipe() else {
            AskPassBridge.shared.revoke(environment: askPass)
            DispatchQueue.main.async { self.onEnd?(-1, ChildPipe.unavailableMessage) }
            return
        }
        process.standardOutput = out.write
        process.standardError = err.write
        process.standardInput = input.read
        let errData = ErrorBuffer()
        let drain = OutputDrain(ends: 2)
        process.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            // Held only until it is answered (1.5 s at most).
            let stream = self
            // The last records and messages are read first — not for long: a backgrounded
            // ControlMaster may hold the pipes open. Then nothing keeps them (they close).
            drain.whenDrained(limit: 1.5) {
                out.read.readabilityHandler = nil
                err.read.readabilityHandler = nil
                let text = errData.text
                // Only a stream that never delivered anything can have failed to sign in (one that ran
                // for hours and then lost its network did not). Through a shared connection it cannot
                // have tried to sign in at all.
                let receivedAny = stream.map { s in s.lock.withLock { s.receivedAny } } ?? false
                if quiet, !local, !shared, !receivedAny { BackgroundSignIn.shared.noteQuietResult(key, status: status, stderr: text) }
                DispatchQueue.main.async {
                    AskPassBridge.shared.revoke(environment: askPass)
                    guard let stream else { return }
                    stream.onEnd?(status, text)
                    // Nothing more comes; whatever the owner's closures hold is let go.
                    stream.onEnd = nil
                    stream.onRecord = nil
                    stream.prepareRecord = nil
                }
            }
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            for p in [out, err, input] { p.closeBoth() }
            AskPassBridge.shared.revoke(environment: askPass)
            DispatchQueue.main.async { self.onEnd?(-1, error.localizedDescription) }
            return
        }
        // The child has its ends now; Tether's copies would keep the pipes from ending.
        out.closeChildEnd(output: true)
        err.closeChildEnd(output: true)
        input.closeChildEnd(output: false)
        err.read.readabilityHandler = { h in
            let chunk = h.availableData
            // At end of file the handler would otherwise fire continuously.
            if chunk.isEmpty { h.readabilityHandler = nil; drain.reachedEnd() } else { errData.append(chunk) }
        }
        let prepare = prepareRecord
        out.read.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; drain.reachedEnd(); return }
            self?.consume(chunk, prepare: prepare)
        }
        AskPassBridge.shared.bindToken(env, pid: process.processIdentifier)
        // Stopped while the connection was being prepared: nothing more to do (its input is closed,
        // so it ends at once even if the signal is late).
        if lock.withLock({ stopped }) {
            try? input.write.close()
            process.terminate()
            return
        }
        let data = stdinData
        // Off the caller's thread (often the main one): a script larger than the pipe's buffer
        // would wait there until the far end reads it, however slow its host is.
        DispatchQueue.global().async {
            try? input.write.write(contentsOf: data)
            try? input.write.close()
        }
    }

    private func consume(_ chunk: Data, prepare: (@Sendable (String) -> RecordDelivery)?) {
        lock.lock()
        receivedAny = true
        if normalizeLineEndings && chunk.first == 0x0a && buffer.last == 0x0d { buffer.removeLast() }
        let overlap = min(separator.count - 1, buffer.count)
        let start = buffer.endIndex - overlap
        buffer.append(normalizeLineEndings ? PowerShell.normalize(chunk) : chunk)
        var records: [String] = []
        var recordStart = buffer.startIndex
        var scan = start
        while let range = buffer.range(of: separator, in: scan..<buffer.endIndex) {
            records.append(String(decoding: buffer[recordStart..<range.upperBound], as: UTF8.self))
            recordStart = range.upperBound
            scan = recordStart
        }
        if recordStart > buffer.startIndex { buffer.removeSubrange(..<recordStart) }
        if buffer.count > 4_000_000 { buffer.removeAll() } // never grow without bound
        lock.unlock()
        guard !records.isEmpty else { return }
        if let prepare {
            let deliveries = records.map(prepare)
            DispatchQueue.main.async { deliveries.forEach { $0() } }
        } else {
            DispatchQueue.main.async { [weak self] in records.forEach { self?.onRecord?($0) } }
        }
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        preparing?.cancel()
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }

    private final class ErrorBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.lock(); if data.count < 65536 { data.append(d) }; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }
}
