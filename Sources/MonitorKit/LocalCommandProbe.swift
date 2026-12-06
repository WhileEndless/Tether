import Darwin
import Foundation
import TetherCore

/// Native Darwin/Mach command watcher and process-tree sampler for `.local` terminals.
///
/// Replaces the 2 Hz `/bin/sh` + `ps` + `awk` + `sleep` watcher and the 3 s `ps -A` + `lsof` +
/// `nettop` subprocesses on the local Mac with direct kernel queries (`proc_pidinfo`,
/// `proc_pid_rusage`, `sysctl`), eliminating continuous fork/exec overhead while preserving
/// command history, live CPU/RAM/disk stats, and short-command tracking.
enum LocalCommandProbe {
    private static let timebaseSecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1e-9 }
        return Double(info.numer) / Double(info.denom) / 1_000_000_000.0
    }()

    /// Current watcher state for a single local POSIX shell PID (~2 µs, zero subprocesses).
    static func watchEvent(forShellPid pid: Int) -> WatchEvent {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid_t(pid)]
        guard pid > 0, sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0, kp.kp_proc.p_pid == pid_t(pid) else {
            return .gone
        }
        let pgid = Int(kp.kp_eproc.e_pgid)
        let tpgid = Int(kp.kp_eproc.e_tpgid)
        if tpgid <= 0 || tpgid == pgid { return .idle }
        let cmd = commandLine(pid: pid_t(tpgid)) ?? ""
        return .busy(pid: tpgid, commandLine: cmd)
    }

    /// Samples the foreground command tree for a batch of local `.posix` anchors in one `sysctl`.
    static func sample(anchors: [ShellAnchor], now: Date = Date()) -> [CommandFrame] {
        let all = allKernelProcs()
        var byPid: [Int: kinfo_proc] = [:]
        var children: [Int: [Int]] = [:]
        byPid.reserveCapacity(all.count)
        for p in all {
            let pid = Int(p.kp_proc.p_pid)
            let ppid = Int(p.kp_eproc.e_ppid)
            byPid[pid] = p
            children[ppid, default: []].append(pid)
        }
        var userCache: [uid_t: String] = [:]

        return anchors.map { anchor in
            var frame = CommandFrame(takenAt: now)
            guard case .posix(let rootPid) = anchor else {
                frame.problem = .noShell
                return frame
            }
            guard let rootProc = byPid[rootPid] else {
                frame.problem = .noShell
                return frame
            }
            frame.shellPid = rootPid

            // Fast exit when shell is idle (foreground group matches shell's own group).
            let shellGroup = Int(rootProc.kp_eproc.e_pgid)
            let shellTpgid = Int(rootProc.kp_eproc.e_tpgid)
            if shellTpgid <= 0 || shellTpgid == shellGroup {
                return frame
            }

            // Collect shell and all descendants in breadth-first order (matching ProbeScripts.command).
            var order: [Int] = [rootPid]
            var seen: Set<Int> = [rootPid]
            var idx = 0
            while idx < order.count {
                let current = order[idx]
                idx += 1
                for child in children[current] ?? [] where seen.insert(child).inserted {
                    order.append(child)
                }
            }
            // Also include any process in the foreground group even if reparented.
            for p in all where Int(p.kp_eproc.e_pgid) == shellTpgid {
                let pid = Int(p.kp_proc.p_pid)
                if seen.insert(pid).inserted { order.append(pid) }
            }

            let tree: [CommandProcess] = order.compactMap { pid in
                guard let kp = byPid[pid] else { return nil }
                return makeCommandProcess(kp, userCache: &userCache)
            }
            guard let shell = tree.first(where: { $0.pid == rootPid }) else {
                frame.problem = .noShell
                return frame
            }
            frame.processes = ProbeParser.foreground(tree, shell: shell)
            return frame
        }
    }

    private static func makeCommandProcess(_ kp: kinfo_proc, userCache: inout [uid_t: String]) -> CommandProcess {
        let pid = Int(kp.kp_proc.p_pid)
        let ppid = Int(kp.kp_eproc.e_ppid)
        let pgid = Int(kp.kp_eproc.e_pgid)
        let tpgid = Int(kp.kp_eproc.e_tpgid)
        let uid = kp.kp_eproc.e_ucred.cr_uid
        let user: String
        if let cached = userCache[uid] {
            user = cached
        } else {
            let resolved = username(for: uid)
            userCache[uid] = resolved
            user = resolved
        }

        let state: String = switch Int32(kp.kp_proc.p_stat) {
        case SRUN: "R"
        case SSLEEP: "S"
        case SSTOP: "T"
        case SZOMB: "Z"
        default: "-"
        }

        var proc = CommandProcess(pid: pid, ppid: ppid, group: pgid, terminalGroup: tpgid, user: user, state: state)
        let sec = Double(kp.kp_proc.p_starttime.tv_sec)
        let usec = Double(kp.kp_proc.p_starttime.tv_usec)
        if sec > 0 {
            let started = sec + usec / 1_000_000.0
            proc.hostStarted = started
            proc.started = Date(timeIntervalSince1970: started)
        }

        var taskInfo = proc_taskinfo()
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.stride)
        if proc_pidinfo(pid_t(pid), PROC_PIDTASKINFO, 0, &taskInfo, taskSize) == taskSize {
            let totalTicks = Double(taskInfo.pti_total_user) + Double(taskInfo.pti_total_system)
            proc.cpuSeconds = totalTicks * timebaseSecondsPerTick
            proc.rssBytes = Int64(taskInfo.pti_resident_size)
            proc.threads = Int(taskInfo.pti_threadnum)
        }

        var rusage = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid_t(pid), RUSAGE_INFO_V4, $0)
            }
        }
        if rc == 0 {
            proc.readBytes = Int64(rusage.ri_diskio_bytesread)
            proc.writeBytes = Int64(rusage.ri_diskio_byteswritten)
        }

        if let cmd = commandLine(pid: pid_t(pid)), !cmd.isEmpty {
            proc.commandLine = cmd
        } else {
            proc.commandLine = withUnsafeBytes(of: kp.kp_proc.p_comm) { raw in
                let bytes = raw.prefix(while: { $0 != 0 })
                return String(decoding: bytes, as: UTF8.self)
            }
        }
        return proc
    }

    private static func allKernelProcs() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        let count = size / stride + 32
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }
        return Array(procs.prefix(size / stride))
    }

    /// Reads the process's argv via `KERN_PROCARGS2` (falls back to `proc_pidpath`).
    static func commandLine(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        if sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size {
            var buf = [UInt8](repeating: 0, count: min(size, 65536))
            var len = buf.count
            if sysctl(&mib, 3, &buf, &len, nil, 0) == 0, len > MemoryLayout<Int32>.size {
                let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
                if argc > 0 {
                    var i = MemoryLayout<Int32>.size
                    // Skip exec_path (NUL-terminated) and trailing NUL padding.
                    while i < len && buf[i] != 0 { i += 1 }
                    while i < len && buf[i] == 0 { i += 1 }
                    var parts: [String] = []
                    parts.reserveCapacity(min(Int(argc), 32))
                    var totalChars = 0
                    for _ in 0..<argc {
                        guard i < len else { break }
                        let start = i
                        while i < len && buf[i] != 0 { i += 1 }
                        var arg = String(decoding: buf[start..<i], as: UTF8.self)
                        arg = arg.replacingOccurrences(of: "\n", with: " ")
                            .replacingOccurrences(of: "\r", with: " ")
                            .replacingOccurrences(of: "\t", with: " ")
                        parts.append(arg)
                        totalChars += arg.count + 1
                        if totalChars >= 1000 { break }
                        i += 1
                    }
                    let joined = parts.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                    if !joined.isEmpty { return String(joined.prefix(1000)) }
                }
            }
        }
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        return n > 0 ? String(cString: pathBuf) : nil
    }

    private static func username(for uid: uid_t) -> String {
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buf = [CChar](repeating: 0, count: 1024)
        if getpwuid_r(uid, &pwd, &buf, buf.count, &result) == 0, result != nil, let name = pwd.pw_name {
            return String(cString: name)
        }
        return String(uid)
    }
}
