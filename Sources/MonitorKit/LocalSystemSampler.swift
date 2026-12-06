import Foundation
import Darwin
import TetherCore

/// Samples the local Mac's CPU, memory, swap, disks, and network interfaces directly via Darwin /
/// Mach APIs — avoiding `/bin/sh` and `top -l 2 -n 0 -s 1` subprocesses on every monitoring tick.
enum LocalSystemSampler {
    static func sample(previous: SystemSnapshot?, includeStatic: Bool, includeDisks: Bool) -> SystemSnapshot {
        var snap = SystemSnapshot()
        let uptime = ProcessInfo.processInfo.systemUptime
        snap.uptime = uptime
        snap.sampleClock = uptime
        snap.cpuCount = ProcessInfo.processInfo.processorCount

        // Load average
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 { snap.load = loads }

        // CPU ticks via host_processor_info (zero-sleep exact delta)
        if let ticks = readCPUTicks() {
            snap.cpuTimes = [ticks]
            if let prev = previous?.cpuTimes.last {
                snap.cpuUsage = ticks.usage(since: prev)
            }
        }

        // Memory (Activity Monitor formula: App Memory + Wired + Compressed)
        snap.memTotal = Int64(ProcessInfo.processInfo.physicalMemory)
        let vm = readMemory(total: snap.memTotal)
        snap.memUsed = vm.used
        snap.memAvailable = vm.available
        snap.swapTotal = vm.swapTotal
        snap.swapUsed = vm.swapUsed

        // Static details (first frame only; carried forward afterwards)
        if includeStatic || previous == nil {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            snap.hostname = ProcessInfo.processInfo.hostName
            snap.kernel = sysctlString("kern.osrelease") ?? ""
            snap.architecture = sysctlString("hw.machine") ?? ""
            snap.osName = "macOS \(v.majorVersion).\(v.minorVersion)\(v.patchVersion > 0 ? ".\(v.patchVersion)" : "")"
            var info: [String: String] = [
                "id": "macos",
                "version": "\(v.majorVersion).\(v.minorVersion)\(v.patchVersion > 0 ? ".\(v.patchVersion)" : "")",
            ]
            if let build = sysctlString("kern.osversion"), !build.isEmpty { info["build"] = build }
            if let kv = sysctlString("kern.version"), !kv.isEmpty { info["kernelbuild"] = kv }
            if let hw = sysctlString("hw.model"), !hw.isEmpty { info["hardware"] = hw }
            if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty { info["shell"] = shell }
            snap.osInfo = info

            var conn = ConnectionInfo()
            if let model = sysctlString("machdep.cpu.brand_string"), !model.isEmpty { conn.cpuModel = model }
            let ifaces = readInterfaces(previous: previous, now: snap.timestamp, sampleClock: snap.sampleClock, includeAddresses: true)
            snap.interfaces = ifaces
            conn.addresses = ifaces.flatMap(\.addresses).compactMap { addr -> String? in
                let ip = addr.split(separator: "/").first.map(String.init) ?? addr
                guard !ip.hasPrefix("127."), ip != "::1", !ip.contains(":") else { return nil }
                return ip
            }
            snap.connection = conn
            snap.tools = detectTools()
        } else if let prev = previous {
            snap.hostname = prev.hostname
            snap.kernel = prev.kernel
            snap.architecture = prev.architecture
            snap.osName = prev.osName
            snap.osInfo = prev.osInfo
            snap.connection = prev.connection
            snap.tools = prev.tools
            snap.interfaces = readInterfaces(previous: previous, now: snap.timestamp, sampleClock: snap.sampleClock, includeAddresses: false)
        }

        // Disks (every ~30s or first frame)
        if includeDisks || previous == nil {
            snap.disks = readDisks()
        } else if let prev = previous {
            snap.disks = prev.disks
        }
        return snap
    }

    // MARK: - Darwin / Mach readers

    private static func readCPUTicks() -> CPUTimes? {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &numCPUInfo)
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return nil }
        defer {
            let size = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }
        var busy: UInt64 = 0
        var idle: UInt64 = 0
        let stride = Int(CPU_STATE_MAX)
        for cpu in 0..<Int(numCPUs) {
            let base = cpu * stride
            let user = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            let sys = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            let idl = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            busy &+= user &+ sys &+ nice
            idle &+= idl
        }
        return CPUTimes(busy: busy, total: busy &+ idle)
    }

    private static func readMemory(total: Int64) -> (used: Int64, available: Int64, swapTotal: Int64, swapUsed: Int64) {
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let ps = Int64(pageSize > 0 ? pageSize : 4096)

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var used: Int64 = 0
        if kr == KERN_SUCCESS {
            let internalPages = Int64(stats.internal_page_count)
            let purgeable = Int64(stats.purgeable_count)
            let wired = Int64(stats.wire_count)
            let compressed = Int64(stats.compressor_page_count)
            let appPages = max(internalPages - purgeable, 0)
            used = (appPages + wired + compressed) * ps
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        var swapTotal: Int64 = 0
        var swapUsed: Int64 = 0
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            swapTotal = Int64(swap.xsu_total)
            swapUsed = Int64(swap.xsu_used)
        }
        return (used: min(used, total), available: max(total - used, 0), swapTotal: swapTotal, swapUsed: swapUsed)
    }

    private static func readDisks() -> [DiskUsage] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let n = Int(count)
        let buf = UnsafeMutablePointer<Darwin.statfs>.allocate(capacity: n)
        buf.initialize(repeating: Darwin.statfs(), count: n)
        defer { buf.deallocate() }
        let bufSize = Int32(n * MemoryLayout<Darwin.statfs>.stride)
        let actual = getfsstat(buf, bufSize, MNT_NOWAIT)
        guard actual > 0 else { return [] }
        var out: [DiskUsage] = []
        var seen = Set<String>()
        for i in 0..<Int(actual) {
            var m = buf[i]
            let fs = withUnsafePointer(to: &m.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let mount = withUnsafePointer(to: &m.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if ["devfs", "map", "autofs"].contains(where: { fs.hasPrefix($0) })
                || mount.hasPrefix("/System/Volumes/") || mount.hasPrefix("/dev") { continue }
            guard seen.insert(mount).inserted else { continue }
            let blockSize = Int64(m.f_bsize)
            let totalKB = (Int64(m.f_blocks) * blockSize) / 1024
            let availKB = (Int64(m.f_bavail) * blockSize) / 1024
            guard totalKB > 0 else { continue }
            // APFS container usage matches Finder (everything not available).
            let usedKB = max(totalKB - availKB, 0)
            out.append(DiskUsage(filesystem: fs, sizeKB: totalKB, usedKB: usedKB, availableKB: availKB, mount: mount))
        }
        return out
    }

    private static func readInterfaces(previous: SystemSnapshot?, now: Date, sampleClock: Double?,
                                       includeAddresses: Bool) -> [NetworkInterface] {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return previous?.interfaces ?? [] }
        defer { freeifaddrs(first) }

        let old = Dictionary((previous?.interfaces ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let dt: Double = {
            if let cur = sampleClock, let prev = previous?.sampleClock, cur > prev {
                let d = cur - prev
                if d > 0.1 && d < 3600 { return d }
            }
            return previous.map { now.timeIntervalSince($0.timestamp) } ?? 0
        }()

        var counters: [String: (rx: UInt64, tx: UInt64, up: Bool, physical: Bool)] = [:]
        var addrs: [String: [String]] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let namePtr = ifa.pointee.ifa_name, let sa = ifa.pointee.ifa_addr else { continue }
            let name = String(cString: namePtr)
            let family = Int32(sa.pointee.sa_family)
            if family == AF_LINK, let dataPtr = ifa.pointee.ifa_data {
                let data = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                let flags = Int32(ifa.pointee.ifa_flags)
                let up = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                let physical = name.hasPrefix("en") && (flags & IFF_LOOPBACK) == 0
                if let existing = counters[name] {
                    counters[name] = (existing.rx &+ UInt64(data.ifi_ibytes), existing.tx &+ UInt64(data.ifi_obytes), existing.up || up, existing.physical || physical)
                } else {
                    counters[name] = (UInt64(data.ifi_ibytes), UInt64(data.ifi_obytes), up, physical)
                }
            } else if includeAddresses && (family == AF_INET || family == AF_INET6) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let len = socklen_t(sa.pointee.sa_len)
                if getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let raw = String(decoding: host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    let ip = raw.split(separator: "%").first.map(String.init) ?? raw
                    if !ip.hasPrefix("fe80") { addrs[name, default: []].append(ip) }
                }
            }
        }

        var result: [NetworkInterface] = []
        result.reserveCapacity(counters.count)
        for (name, c) in counters {
            var iface = old[name] ?? NetworkInterface(name: name, rxBytes: c.rx, txBytes: c.tx)
            if let o = old[name], dt > 0.2, c.rx >= o.rxBytes, c.tx >= o.txBytes {
                iface.rxRate = Double(c.rx - o.rxBytes) / dt
                iface.txRate = Double(c.tx - o.txBytes) / dt
            } else {
                iface.rxRate = nil
                iface.txRate = nil
            }
            iface.rxBytes = c.rx
            iface.txBytes = c.tx
            iface.state = c.up ? "up" : "down"
            iface.isPhysical = c.physical
            if includeAddresses, let list = addrs[name] { iface.addresses = list }
            result.append(iface)
        }
        return result.sorted { a, b in
            let pa = a.priority, pb = b.priority
            if pa.0 != pb.0 { return pa.0 < pb.0 }
            if pa.1 != pb.1 { return pa.1 < pb.1 }
            if pa.2 != pb.2 { return pa.2 < pb.2 }
            return a.name < b.name
        }
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func detectTools() -> Set<String> {
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        let wanted = ["docker", "podman", "kubectl", "k3s", "microk8s", "oc"]
        let fm = FileManager.default
        var found = Set<String>()
        for tool in wanted {
            if searchPaths.contains(where: { fm.isExecutableFile(atPath: "\($0)/\(tool)") }) {
                found.insert(tool)
            }
        }
        return found
    }
}
