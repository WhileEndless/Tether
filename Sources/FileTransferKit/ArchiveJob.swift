import Foundation
import os
import TetherCore
import SSHTransport

/// Sends many files as one tar stream: `tar -c` on one side is piped through ssh into `tar -x` on
/// the other. Nothing is written to a temporary archive, every file travels in a single stream (no
/// per-file round trips), and data is counted as it passes so progress, speed and ETA are exact.
///
/// Files are unpacked into a hidden staging folder next to the destination and then moved to their
/// final (conflict-free) names, so a cancelled or failed transfer never leaves half a tree behind
/// and never overwrites anything.
///
/// The stream is compressed as it flows (`TransferCompression`: zstd, lz4, gzip, xz or bzip2, the
/// fastest both ends have unless one is chosen): tar → count → compress → ssh going up, ssh →
/// uncompress → count → tar coming down, so progress counts the files' own bytes. ssh's own
/// compression would belong to the shared connection, not to one of its clients.
///
/// Stopping (cancel, a stalled stream, quitting) ends every process of the chain — asked first,
/// killed after a grace period — and removes the staging folder on both sides.
@MainActor
final class ArchiveJob: TransferJob {
    private let item: TransferItem
    private let options: SSHOptions
    private let compression: TransferCompression?
    private let environment: [String: String]
    private let timeouts: TransferTimeouts
    private let onFinish: @MainActor () -> Void
    private var producer: Process?
    private var consumer: Process?
    /// The chain's third process: ssh, when a compressor (going up) or uncompressor (coming down)
    /// sits between it and the count.
    private var extra: Process?
    /// The method used (shown with the transfer), once known.
    private(set) var method: TransferCompression?
    private let pump = StreamPump()
    private var cancelled = false
    /// Stopped by the watchdog: nothing moved for too long.
    private var stalled = false
    private var finished = false
    private(set) var stagingURL: URL?
    private var lastSample: (date: Date, bytes: Int64)?
    private var watchdog: StallWatchdog?
    /// Uploads: their names were just checked on the server, so it answers (going up, the first
    /// megabytes only fill pipes, see `update`). Downloads: the stream's first byte came.
    var hasMoved: Bool { item.direction == .upload || watchdog?.isWarm ?? true }
    /// Uploads: the folder holding the stream's last member (see `endName`).
    private var endMarkFolder: URL?
    private var errorCollector: ErrorCollector?
    /// Names (lowercased) other transfers will write into a local folder: never chosen here.
    var reservedElsewhere: @MainActor (URL) -> Set<String> = { _ in [] }

    init(item: TransferItem, options: SSHOptions, compression: TransferCompression?, environment: [String: String],
         timeouts: TransferTimeouts = TransferTimeouts(), onFinish: @escaping @MainActor () -> Void) {
        self.item = item
        self.options = options
        self.compression = compression
        self.environment = environment
        self.timeouts = timeouts
        self.onFinish = onFinish
    }

    /// Unique for the item (twelve hex digits of its id): removing it never touches anything else.
    var stagingName: String {
        LocalFiles.stagingPrefix + item.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    }

    /// The last member of an upload's stream: the server moves nothing into place unless it
    /// arrived, so a stream cut off between two files (a cancel, a dropped connection) never
    /// leaves part of the transfer at the destination.
    var endName: String {
        ".tether-end-" + item.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    }

    private var processes: [Process] { [producer, consumer, extra].compactMap { $0 } }

    /// Starts with the compression chosen beforehand (see `TransferManager`: what both ends
    /// have, and whether the compressing end is fast enough); nil: not compressed.
    func start() {
        start(with: compression)
    }

    /// Where programs are looked for on this Mac (Apple's, then Homebrew's and MacPorts').
    nonisolated static let localFolders = ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]

    nonisolated static func localPath(_ program: String) -> String? {
        localFolders.map { $0 + "/" + program }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func start(with method: TransferCompression?) {
        self.method = method
        item.compression = method
        item.stage = .streaming
        let producer: Process
        let consumer: Process
        let tool = method?.program
        /// Between the compressor and ssh (closed here once both started).
        var wires: [ChildPipe] = []
        switch item.direction {
        case .upload:
            let mark = FileManager.default.temporaryDirectory.appendingPathComponent("tether-end-\(item.id.uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: mark, withIntermediateDirectories: true)
                try Data().write(to: mark.appendingPathComponent(endName))
            } catch {
                fail(error.localizedDescription)
                return
            }
            endMarkFolder = mark
            producer = Self.localTarCreate(item.sources.map { URL(fileURLWithPath: $0) } + [mark.appendingPathComponent(endName)])
            let remote = remoteProcess(script: Self.unpackScript,
                                       arguments: [tool ?? "-", item.remotePath, stagingName, endName] + item.renames.flatMap { [$0.from, $0.to] })
            if let tool, let path = Self.localPath(tool) {
                // Counted here, compressed on the way to ssh.
                let coder = Self.process(path, ["-1", "-c"])
                guard let wire = ChildPipe() else { fail(ChildPipe.unavailableMessage); return }
                coder.standardOutput = wire.write
                remote.standardInput = wire.read
                wires.append(wire)
                extra = remote
                consumer = coder
            } else {
                consumer = remote
            }
        case .download:
            let staging = item.localURL.appendingPathComponent(stagingName, isDirectory: true)
            do {
                // The staging folder itself must be new (never one that exists, which would be
                // removed afterwards).
                try FileManager.default.createDirectory(at: item.localURL, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            } catch {
                fail(error.localizedDescription)
                return
            }
            stagingURL = staging
            let remote = remoteProcess(script: Self.packScript, arguments: [tool ?? "-", item.remotePath] + item.sources.map { "./" + $0 })
            if let tool, let path = Self.localPath(tool) {
                // Uncompressed as it arrives, then counted.
                let coder = Self.process(path, ["-d", "-c"])
                guard let wire = ChildPipe() else { cleanUpStaging(); fail(ChildPipe.unavailableMessage); return }
                remote.standardOutput = wire.write
                coder.standardInput = wire.read
                wires.append(wire)
                extra = remote
                producer = coder
            } else {
                producer = remote
            }
            consumer = Self.process("/usr/bin/tar", ["-x", "-f", "-", "-C", staging.path])
        }
        self.producer = producer
        self.consumer = consumer

        let extra = self.extra
        let all = [producer, consumer] + (extra.map { [$0] } ?? [])
        // Checked pipes: with no descriptor left, the transfer fails instead of crashing the app.
        let errors = ErrorCollector { [weak self] stage in
            Task { @MainActor in self?.serverSays(stage) }
        }
        errorCollector = errors
        var errorEnds: [FileHandle] = []
        for _ in all {
            guard let end = errors.attach() else { break }
            errorEnds.append(end)
        }
        guard let pipeOut = ChildPipe(), let pipeIn = ChildPipe(), errorEnds.count == all.count else {
            wires.forEach { $0.closeBoth() }
            cleanUpStaging()
            fail(ChildPipe.unavailableMessage)
            return
        }
        for (p, end) in zip(all, errorEnds) { p.standardError = end }
        producer.standardOutput = pipeOut.write
        consumer.standardInput = pipeIn.read
        if extra == nil || item.direction == .download { consumer.standardOutput = FileHandle.nullDevice }
        if extra == nil || item.direction == .upload { producer.standardInput = FileHandle.nullDevice }
        if let extra, item.direction == .upload { extra.standardOutput = FileHandle.nullDevice }
        if let extra, item.direction == .download { extra.standardInput = FileHandle.nullDevice }
        let group = DispatchGroup()
        for p in all {
            group.enter()
            p.terminationHandler = { _ in group.leave() }
        }
        var started = 0
        do {
            // From the far end back: each one's reader is there before its writer starts.
            for p in all.reversed() { try p.run(); started += 1 }
            for p in all { AskPassBridge.shared.bindToken(environment, pid: p.processIdentifier) }
        } catch {
            // Those that never started never end: their part of the group is given back here (a
            // group let go while waiting ends the app).
            for p in all.reversed().dropFirst(started) { p.terminationHandler = nil; group.leave() }
            // Only a process that started can be stopped (stopping one that never ran ends the app).
            for p in all where p.isRunning { p.terminate() }
            for pipe in [pipeOut, pipeIn] + wires { pipe.closeBoth() }
            errors.closeChildEnds()
            cleanUpStaging()
            fail(error.localizedDescription)
            return
        }
        // The pipe ends this process does not use must be closed, or EOF never arrives.
        pipeOut.closeChildEnd(output: true)
        pipeIn.closeChildEnd(output: false)
        errors.closeChildEnds()
        for wire in wires {
            try? wire.read.close()
            try? wire.write.close()
        }

        // Nothing moving for too long (a connection gone silent, a server that stopped reading):
        // stopped with a clear message rather than waiting for ever.
        let watchdog = StallWatchdog(timeouts: timeouts) { [weak self] in self?.stall() }
        let asking = environment
        watchdog.waitWhile = { AskPassBridge.shared.waitsOnUser(environment: asking) }
        self.watchdog = watchdog
        watchdog.start()

        group.enter()
        let readFD = pipeOut.read.fileDescriptor
        let writeFD = pipeIn.write.fileDescriptor
        pump.run(from: readFD, to: writeFD, progress: { [weak self] bytes in
            Task { @MainActor in self?.update(bytes) }
        }, done: { [weak self] reachedEOF in
            try? pipeOut.read.close()
            try? pipeIn.write.close()
            // The far end now finishes (unpacks, moves into place): that counts as moving.
            Task { @MainActor in
                self?.watchdog?.activity(warm: true)
                if reachedEOF, self?.item.stage == .streaming { self?.item.stage = .finishing }
            }
            group.leave()
        })
        // A short grace period lets the last stderr lines arrive.
        group.notify(queue: .main) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
              MainActor.assumeIsolated {
                // Every process of the chain must have done its part (ssh's status counts too).
                let far = extra.map { $0.terminationStatus } ?? 0
                self?.finish(producerStatus: producer.terminationStatus,
                             consumerStatus: consumer.terminationStatus == 0 ? far : consumer.terminationStatus,
                             errors: errors.text)
              }
            }
        }
    }

    func cancel() {
        guard !finished else { return }
        cancelled = true
        // Still asking the server which compressors it has: nothing runs yet, so it ends now (the
        // answer, when it comes, is not used).
        guard producer != nil else { endWithoutProcesses(); return }
        stop()
    }

    private func stall() {
        guard !finished, !cancelled else { return }
        stalled = true
        stop()
    }

    /// Asks every process to end, and kills what is still there after the grace period (an ssh
    /// waiting on a dead connection, a program ignoring SIGTERM): the job always ends.
    private func stop() {
        watchdog?.stop()
        pump.stop()
        for p in processes where p.isRunning { p.terminate() }
        let grace = timeouts.stopGrace
        DispatchQueue.main.asyncAfter(deadline: .now() + grace) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.finished else { return }
                for p in self.processes where p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
    }

    // MARK: Quitting

    func signalForQuit(_ signal: Int32) {
        watchdog?.stop()
        pump.stop()
        for p in processes where p.isRunning { kill(p.processIdentifier, signal) }
    }

    var hasExited: Bool { processes.allSatisfy { !$0.isRunning } }

    func cleanUpForQuit() {
        if let placing { placing.wait(); finishPlacement(); return }
        guard !finished else { return }
        // Every process had already ended well (its end was not handled yet): a complete
        // transfer, kept — a download is moved into place now.
        if producer != nil, processes.allSatisfy({ !$0.isRunning && $0.terminationReason == .exit && $0.terminationStatus == 0 }) {
            finish(producerStatus: 0, consumerStatus: 0, errors: "")
            if let placing { placing.wait(); finishPlacement() }
            return
        }
        cancelled = true
        finished = true
        errorCollector?.close()
        cleanUpStaging()
        removeEndMark()
        // The server's unpacking script removes its staging folder when the stream ends; this is
        // in case it could not (a detached ssh, as Tether is ending).
        if item.direction == .upload, !item.target.isLocal {
            TransferManager.detachedRemoteScript(RemoteFileSystem.stagingCleanupScript, arguments: [item.remotePath, stagingName],
                                                 target: item.target, options: options)
        }
        item.finishedAt = Date()
        item.state = .cancelled
    }

    // MARK: Progress and the end

    private func update(_ bytes: Int64) {
        guard item.state == .running, !finished else { return }
        // Going up, the first megabytes fill pipes and buffers before ssh has even connected.
        watchdog?.activity(warm: bytes >= (item.direction == .upload ? 8 << 20 : 1))
        if bytes > item.bytesDone { item.lastActivity = Date() }
        item.bytesDone = bytes
        if let total = item.totalBytes, total > 0 {
            item.progress = min(Double(bytes) / Double(total), 0.99)
        }
        item.transferred = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let now = Date()
        if let last = lastSample, now.timeIntervalSince(last.date) >= 0.5 {
            let rate = Double(bytes - last.bytes) / now.timeIntervalSince(last.date)
            if rate > 0 {
                item.speed = ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file) + "/s"
                if let total = item.totalBytes, total > bytes {
                    let secs = Int(Double(total - bytes) / rate)
                    item.eta = String(format: "%d:%02d", secs / 60, secs % 60)
                }
            }
            lastSample = (now, bytes)
        } else if lastSample == nil {
            lastSample = (now, bytes)
        }
    }

    private func finish(producerStatus: Int32, consumerStatus: Int32, errors: String) {
        guard !finished else { return }
        finished = true
        watchdog?.stop()
        item.finishedAt = Date()
        removeEndMark()
        // Every process ended well: the transfer is complete, also when a cancel came too late.
        if producerStatus == 0 && consumerStatus == 0 && !stalled {
            if item.direction == .download, let stagingURL {
                item.stage = .movingIntoPlace
                item.finishedAt = nil
                beginPlacement(from: stagingURL)
                return
            }
            item.progress = 1
            item.filesDone = item.fileCount ?? item.entries.count
            item.state = .completed
            cleanUpStaging()
        } else if cancelled {
            cleanUpStaging()
            // The server may have been moving items into place: those that got there are complete.
            if item.direction == .upload, item.stage == .movingIntoPlace {
                item.note = "Cancelled while moving into place on \(item.target.displayName): items already moved there are complete and stay."
            }
            item.state = .cancelled
        } else if stalled {
            cleanUpStaging()
            item.state = .failed(TransferFailure.stalled(host: item.target.displayName, after: timeouts.stall))
        } else {
            cleanUpStaging()
            // Asked again next time: a program that failed here may not really work there.
            if method != nil { HostProbe.forget(item.target) }
            item.state = .failed(TransferFailure.message(errors, host: item.target.displayName,
                                                         fallback: "Transfer failed (exit codes \(producerStatus)/\(consumerStatus))"))
        }
        item.checkDestinationAfterDisconnect()
        if item.state != .completed && !item.destinationNeedsChecking { removeRemoteStaging() }
        errorCollector?.close()
        onFinish()
    }

    /// Going up, a stopped or failed stream may leave the server's staging folder behind (its
    /// script removes it when it sees the stream end — not if it never sees that).
    private func removeRemoteStaging() {
        guard item.direction == .upload else { return }
        let fs = RemoteFileSystem(executor: RemoteExecutor(target: item.target, options: options))
        let name = stagingName, dir = item.remotePath
        Task { await fs.removeStaging(name, in: dir) }
    }

    /// A stage the server's unpacking script reported ("@@stage moving" on its error output).
    private func serverSays(_ stage: String) {
        guard !finished, item.state == .running else { return }
        switch stage {
        case "moving": item.stage = .movingIntoPlace
        case "cleaning": item.stage = .removingTemporary
        default: break
        }
    }

    private func fail(_ message: String) {
        guard !finished else { return }
        finished = true
        // Its error pipes are let go too (they would otherwise stay open, waiting for an end).
        errorCollector?.close()
        removeEndMark()
        item.finishedAt = Date()
        item.state = .failed(message)
        onFinish()
    }

    /// Ends a job cancelled before any process started.
    private func endWithoutProcesses() {
        guard !finished else { return }
        finished = true
        item.finishedAt = Date()
        item.state = .cancelled
        onFinish()
    }

    /// An item could not be moved into place: what arrived is kept in a visible folder (named in
    /// the error) instead of being thrown away.
    private var keepStaging = false

    private struct Placement: Sendable {
        var paths: [Int: String] = [:]
        var problem: String?
    }

    private var placing: DispatchWorkItem?
    private let placement = OSAllocatedUnfairLock(initialState: Placement())

    private func beginPlacement(from staging: URL) {
        let destination = item.localURL, names = item.renames, reserved = reservedElsewhere(destination)
        let result = placement
        let work = DispatchWorkItem {
            let moved = Self.place(names, from: staging, into: destination, reserved: reserved)
            result.withLock { $0 = moved }
        }
        placing = work
        work.notify(queue: .main) { [self] in finishPlacement() }
        DispatchQueue.global(qos: .utility).async(execute: work)
    }

    private func finishPlacement() {
        guard placing != nil else { return }
        placing = nil
        let result = placement.withLock { $0 }
        for (i, path) in result.paths where item.entries.indices.contains(i) && item.entries[i].to != path {
            item.entries[i].to = path
            item.entries[i].renamed = true
        }
        item.finishedAt = Date()
        if let problem = result.problem {
            keepStaging = true
            item.state = .failed(problem)
        } else {
            item.progress = 1
            item.filesDone = item.fileCount ?? item.entries.count
            item.state = .completed
            cleanUpStaging()
        }
        errorCollector?.close()
        onFinish()
    }

    private nonisolated static func place(_ names: [(from: String, to: String)], from staging: URL,
                                          into destination: URL, reserved: Set<String>) -> Placement {
        var result = Placement()
        var problems: [String] = []
        for (i, pair) in names.enumerated() {
            let from = staging.appendingPathComponent(pair.from)
            var failure = EEXIST
            for _ in 0..<5 {
                let name = LocalFiles.uniqueNames(in: destination, for: [pair.to], alsoTaken: reserved)[0]
                let to = destination.appendingPathComponent(name)
                if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 {
                    result.paths[i] = to.path
                    break
                }
                failure = errno
                if failure != EEXIST { break }
            }
            if result.paths[i] == nil, problems.count < 3 {
                problems.append("\(pair.to): " + NSError(domain: NSPOSIXErrorDomain, code: Int(failure)).localizedDescription)
            }
        }
        if !problems.isEmpty {
            let name = LocalFiles.uniqueNames(in: destination, for: ["Incomplete download"])[0]
            let kept = destination.appendingPathComponent(name)
            let place = renamex_np(staging.path, kept.path, UInt32(RENAME_EXCL)) == 0 ? kept : staging
            result.problem = problems.joined(separator: "\n") + "\nWhat arrived is kept in \(place.path)"
        }
        return result
    }

    /// Off the main thread for a large tree (`LocalFiles.discard`).
    private func cleanUpStaging() {
        guard !keepStaging, let stagingURL else { return }
        LocalFiles.discard(stagingURL)
    }

    private func removeEndMark() {
        if let endMarkFolder { try? FileManager.default.removeItem(at: endMarkFolder) }
        endMarkFolder = nil
    }

    // MARK: Processes

    private func remoteProcess(script: String, arguments: [String]) -> Process {
        if item.target.isLocal {
            let p = Self.process("/bin/sh", ["-c", script, "sh"] + arguments)
            p.environment = ChildEnvironment.local
            return p
        }
        // Its own sign-in (sharing off): an unreachable server fails after the usual time.
        let args = options.commonOptions() + ["-T"]
            + (options.usesSharedConnection ? [] : ["-o", "ConnectTimeout=\(options.connectTimeout)"])
            + options.destination(item.target) + [RemoteChannel.shCommand(script, arguments: arguments)]
        let p = Self.process(options.sshBinary, args)
        var env = ChildEnvironment.base
        for (k, v) in environment { env[k] = v }
        p.environment = env
        return p
    }

    /// `tar -c` of local files, each relative to its own folder. GNU format: long names and large
    /// files work everywhere, and no macOS-only metadata (resource forks, xattrs) is included.
    static func localTarCreate(_ files: [URL]) -> Process {
        // -H: an item that is itself a symbolic link (a linked folder) sends what it points to; a
        // link to a path on this Mac would mean nothing on the server.
        var args = ["-c", "-f", "-", "-H", "--format", "gnutar", "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags"]
        for f in files {
            args += ["-C", f.deletingLastPathComponent().path, "./" + f.lastPathComponent]
        }
        let p = process("/usr/bin/tar", args)
        var env = ChildEnvironment.base
        env["COPYFILE_DISABLE"] = "1"
        p.environment = env
        return p
    }

    static func process(_ executable: String, _ arguments: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        return p
    }

    /// Unpacks stdin into a staging folder inside the destination, then moves each item to its
    /// final name (pairs of `from to` arguments). The staging folder is always removed, also when
    /// the stream ends early (the connection dropped, the transfer was cancelled).
    /// `$1`: the program the stream is compressed with (zstd, lz4, gzip, xz, bzip2) or `-`; its
    /// exit status counts too (a stream cut off between two files must not pass as complete).
    static let unpackScript = #"""
    z=$1; d=$2; t="$2/$3"; e=$4; shift 4
    case $z in zstd|lz4|gzip|xz|bzip2|-) ;; *) echo "Unknown compression: $z" >&2; exit 2 ;; esac
    case $e in .tether-end-*) ;; *) echo "Missing end mark" >&2; exit 2 ;; esac
    # A destination folder made here is removed again when nothing reached it (rmdir: only empty).
    made=; [ -d "$d" ] || made=1
    mkdir -p -- "$d" || exit 1
    mkdir -- "$t" || { [ -n "$made" ] && rmdir -- "$d" 2>/dev/null; exit 1; }
    trap 'rm -rf -- "$t"; [ -n "$made" ] && rmdir -- "$d" 2>/dev/null' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    if [ "$z" = - ]; then tar -xf - -C "$t" || exit 1
    else
      exec 4>&1
      s=$( { { "$z" -d -c; echo $? >&3; } | tar -xf - -C "$t" >&4; } 3>&1 ) || exit 1
      [ "${s:-1}" = 0 ] || { echo "The compressed stream ended early ($z exit status ${s:-unknown})" >&2; exit 1; }
    fi
    [ -f "$t/$e" ] || { echo "The stream ended early, so nothing was moved into place" >&2; exit 1; }
    rm -f -- "$t/$e"
    echo "@@stage moving" >&2
    # Takes the final name only while it is free, never replacing anything: a folder by making it
    # (mkdir fails when the name exists) and moving its contents in, with its permissions; a file
    # by a hard link (which fails when the name exists); anything else after a check.
    place() {
      if [ -e "$2" ] || [ -L "$2" ]; then return 3; fi
      if [ -d "$1" ] && [ ! -L "$1" ]; then
        mkdir -- "$2" 2>/dev/null || return 3
        m=$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null)
        for f in "$1"/* "$1"/.[!.]* "$1"/..?*; do
          [ -e "$f" ] || [ -L "$f" ] || continue
          mv -- "$f" "$2/" || return 1
        done
        # Apply original permissions AFTER moving contents in so read-only dirs (0555/0500) succeed.
        case "$2" in -*) ;; *) [ -n "$m" ] && chmod "$m" "$2" 2>/dev/null ;; esac
        return 0
      fi
      if [ -f "$1" ] && [ ! -L "$1" ] && ln -- "$1" "$2" 2>/dev/null; then rm -f -- "$1"; return 0; fi
      if [ -e "$2" ] || [ -L "$2" ]; then return 3; fi
      mv -- "$1" "$2"
    }
    # Each stage line doubles as a check that Tether is still there: once the connection is gone,
    # writing it fails (SIGPIPE), and the script stops and removes what it made.
    s=0
    while [ $# -ge 2 ]; do
      echo "@@stage moving" >&2
      place "$t/$1" "$d/$2"; r=$?
      if [ $r = 3 ]; then echo "$2 already exists in $d" >&2; s=1; elif [ $r != 0 ]; then s=1; fi
      shift 2
    done
    echo "@@stage cleaning" >&2
    exit $s
    """#

    /// Packs the named items of a directory to stdout, compressed with `$1` (or not: `-`). tar's
    /// own exit status is kept through the pipe.
    static let packScript = #"""
    z=$1
    case $z in zstd|lz4|gzip|xz|bzip2|-) ;; *) echo "Unknown compression: $z" >&2; exit 2 ;; esac
    cd -- "$2" || exit 1
    shift 2
    [ "$z" = - ] && exec tar -cf - "$@"
    exec 4>&1
    if [ "$z" = zstd ]; then
      s=$( { { tar -cf - "$@"; echo $? >&3; } | { zstd -1 -T0 -c 2>/dev/null || zstd -1 -c; } >&4; c=$?; [ "$c" = 0 ] || echo "$c" >&3; } 3>&1 )
    else
      s=$( { { tar -cf - "$@"; echo $? >&3; } | "$z" -1 -c >&4; c=$?; [ "$c" = 0 ] || echo "$c" >&3; } 3>&1 )
    fi
    case "$s" in 0) exit 0 ;; *) exit 1 ;; esac
    """#

    nonisolated static func clean(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") && !$0.contains("Ignoring unknown extended header")
                && !$0.hasPrefix("@@stage ") }
        return lines.suffix(3).joined(separator: "\n")
    }
}

/// Copies bytes between two file descriptors on a background thread and reports the running total.
/// It waits with `poll` in short steps, so `stop()` ends it within a quarter of a second even when
/// neither end moves (a reader that stopped reading, a writer that went silent).
final class StreamPump: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func run(from readFD: Int32, to writeFD: Int32, progress: @escaping @Sendable (Int64) -> Void,
             done: @escaping @Sendable (Bool) -> Void) {
        // A reader that went away must not kill the app with SIGPIPE.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        // Only this process holds these ends (the children have the others).
        for fd in [readFD, writeFD] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        let thread = Thread { [self] in
            let size = 256 * 1024
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            defer { buffer.deallocate() }
            var total: Int64 = 0
            var reachedEOF = false
            var lastReport: UInt64 = 0
            loop: while !isStopped {
                let n = read(readFD, buffer, size)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN {
                        _ = Self.wait(readFD, for: Int16(POLLIN))
                        continue
                    }
                    break
                }
                if n == 0 { reachedEOF = true; break }
                var offset = 0
                while offset < n {
                    if isStopped { break loop }
                    let w = write(writeFD, buffer + offset, n - offset)
                    if w < 0 {
                        if errno == EINTR { continue }
                        if errno == EAGAIN {
                            _ = Self.wait(writeFD, for: Int16(POLLOUT))
                            continue
                        }
                        break loop
                    }
                    if w == 0 { break loop }
                    offset += w
                }
                total += Int64(n)
                let now = DispatchTime.now().uptimeNanoseconds
                if now &- lastReport >= 200_000_000 {
                    lastReport = now
                    progress(total)
                }
            }
            progress(total)
            done(reachedEOF)
        }
        thread.name = "Tether transfer"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Whether the descriptor is ready (or closed or in error: the next call says which), waiting
    /// at most a quarter of a second.
    private static func wait(_ fd: Int32, for events: Int16) -> Bool {
        var p = pollfd(fd: fd, events: events, revents: 0)
        let r = poll(&p, 1, 250)
        return r > 0 || (r < 0 && errno != EINTR)
    }
}

/// Collects stderr of several processes (bounded), passing on the stage lines the server's
/// script writes there ("@@stage <name>").
final class ErrorCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let onStage: (@Sendable (String) -> Void)?

    init(onStage: (@Sendable (String) -> Void)? = nil) {
        self.onStage = onStage
    }

    /// One stderr pipe: its reads and its closing never overlap (a read of a closed handle raises).
    private final class Source: @unchecked Sendable {
        let pipe: ChildPipe
        let lock = NSLock()
        var closed = false
        init(_ pipe: ChildPipe) { self.pipe = pipe }
    }
    private var sources: [Source] = []

    /// Stops reading: the far end's next line then fails, as when ssh's channel closes.
    func close() {
        lock.lock()
        let all = sources
        sources.removeAll()
        lock.unlock()
        for s in all {
            s.lock.lock()
            if !s.closed {
                s.closed = true
                s.pipe.read.readabilityHandler = nil
                try? s.pipe.read.close()
            }
            s.lock.unlock()
            try? s.pipe.write.close()
        }
    }

    /// Once the processes started: Tether's copies of their ends are closed, so each pipe ends
    /// when its process does.
    func closeChildEnds() {
        lock.lock(); let all = sources; lock.unlock()
        for s in all { try? s.pipe.write.close() }
    }

    /// The end a process writes its errors to; nil when the system has no descriptor left.
    func attach() -> FileHandle? {
        guard let pipe = ChildPipe() else { return nil }
        let source = Source(pipe)
        lock.lock(); sources.append(source); lock.unlock()
        final class Pending: @unchecked Sendable { var line = Data() }
        let pending = Pending()
        pipe.read.readabilityHandler = { [weak self] h in
            source.lock.lock()
            guard !source.closed else { source.lock.unlock(); return }
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                source.lock.unlock()
                return
            }
            source.lock.unlock()
            guard let self else { return }
            self.lock.lock()
            self.data.append(chunk)
            if self.data.count > 16_384 { self.data = self.data.suffix(8_192) }
            self.lock.unlock()
            guard let onStage = self.onStage else { return }
            // Only this pipe's handler touches its partial line.
            pending.line.append(chunk)
            while let nl = pending.line.firstIndex(of: 0x0a) {
                let line = String(decoding: pending.line[pending.line.startIndex..<nl], as: UTF8.self)
                pending.line.removeSubrange(pending.line.startIndex...nl)
                if line.hasPrefix("@@stage ") { onStage(String(line.dropFirst(8))) }
            }
            if pending.line.count > 4096 { pending.line.removeAll() }
        }
        return pipe.write
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Fails a transfer that moved nothing for too long, instead of letting it wait for ever. Before
/// any real data moved, the longer `firstData` limit applies (the connection may still be signing
/// in, waiting for a password); after that, `stall`.
///
/// Only time the Mac is awake counts (system uptime), and a check that comes late — the Mac slept,
/// or macOS held Tether back — starts the count again: a transfer over a connection that survived
/// the sleep goes on instead of failing as "stalled" the moment the Mac wakes.
@MainActor
final class StallWatchdog {
    private let timeouts: TransferTimeouts
    private let onStall: @MainActor () -> Void
    private var last = ProcessInfo.processInfo.systemUptime
    private(set) var isWarm = false
    private var task: Task<Void, Never>?
    /// While this holds (its ssh's own password question is open), nothing moving is not a stall.
    var waitWhile: () -> Bool = { false }

    init(timeouts: TransferTimeouts, onStall: @escaping @MainActor () -> Void) {
        self.timeouts = timeouts
        self.onStall = onStall
    }

    func start() {
        last = ProcessInfo.processInfo.systemUptime
        let step = max(min(timeouts.stall / 4, 1), 0.05)
        task = Task { @MainActor [weak self] in
            var checked = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(step))
                guard let self, !Task.isCancelled else { return }
                let now = ProcessInfo.processInfo.systemUptime
                defer { checked = now }
                if now - checked > step * 2 + 3 || self.waitWhile() { self.last = now; continue }
                let limit = self.isWarm ? self.timeouts.stall : max(self.timeouts.firstData, self.timeouts.stall)
                if now - self.last > limit {
                    self.stop()
                    self.onStall()
                    return
                }
            }
        }
    }

    /// Something moved; `warm`: real data (from now on the shorter limit applies).
    func activity(warm: Bool) {
        last = ProcessInfo.processInfo.systemUptime
        if warm { isWarm = true }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Readable reasons for a failed transfer.
enum TransferFailure {
    static func isLostConnection(_ text: String) -> Bool { SSHFailure.isLostDuringTransfer(text) }

    static func message(_ errors: String, host: String, fallback: String) -> String {
        let cleaned = ArchiveJob.clean(errors)
        // The jump host answered but could not reach the server (before the session limit below:
        // its "administratively prohibited" is the jump host's, not the server's MaxSessions).
        if SSHFailure.isJumpCannotReachTarget(errors) {
            let why = SSHFailure.jumpFailureReason(errors).map { " (\($0))" } ?? ""
            return "The jump host could not reach \(host)\(why), so the transfer did not go through. It is sent again once \(host) can be reached."
        }
        // Not a lost connection: the server's limit of sessions per connection (MaxSessions).
        if SharedConnections.isSessionRefused(errors) {
            return "\(host) refused one more session on its connection (the server limits sessions per connection), so the transfer did not start. Retry in a moment, or close some of its tabs."
        }
        if isLostConnection(errors) {
            let reason = cleaned.split(separator: "\n").last.map { "\n" + $0 } ?? ""
            return "The connection to \(host) was lost, so the transfer stopped. Retry sends it again from the start.\(reason)"
        }
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// A failure the connection caused (lost, or stalled), which one more try may not have.
    static func isConnectionFailure(_ message: String) -> Bool {
        message.contains("was lost, so the transfer stopped") || message.hasPrefix("Nothing moved for ")
    }

    /// Tried once more by itself once the host can be reached: its connection was lost or stalled,
    /// the server's session limit was reached for a moment, the network was not there, or its
    /// sign-in was stopped while nobody could answer (asleep, locked).
    static func waitsForConnection(_ message: String) -> Bool {
        isConnectionFailure(message) || waitsForUser(message) || message.contains("refused one more session")
            || message.hasPrefix("The jump host could not reach")
            || message.hasPrefix("Incomplete upload:") || message.hasPrefix("Incomplete download:")
            || SSHFailure.isNetwork(message) || SSHFailure.isUnreachable(message)
            || message.contains(SSHFailure.networkChangedDuringSignIn)
    }

    /// Its sign-in was stopped (nobody there to answer, Tether locked): tried again once someone is.
    static func waitsForUser(_ message: String) -> Bool {
        message.contains("The sign-in was stopped")
    }

    static func stalled(host: String, after seconds: TimeInterval) -> String {
        let span = seconds >= 120 ? "\(Int(seconds / 60)) minutes" : seconds >= 60 ? "a minute" : "\(Int(seconds.rounded())) seconds"
        return "Nothing moved for \(span): the connection to \(host) seems to have stalled, so the transfer was stopped. Retry sends it again from the start."
    }
}
