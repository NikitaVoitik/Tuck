// What the busy processes are doing: groups them into activities ("iOS build · Rise", "Claude
// agent · Tuck", "Simulator · iPhone 17", "Helium") and, for work an agent of T3 Code started,
// links the T3 thread.
//
// How a process is placed:
//  1. Its ancestry (parent pids) up to launchd. The first program after the first shell (or right
//     under an agent) is the "task": xcodebuild, cargo, vite, a python script…; everything below
//     it (compilers, linkers, workers) belongs to that task.
//  2. T3 Code starts one agent process per thread with T3CODE_THREAD_ID in its environment;
//     everything it runs inherits it. Only that one variable is kept from the environment (the
//     rest can hold secrets), and only this user's processes can be read at all.
//  3. iOS Simulator processes run under the device's launchd_sim (or are CoreSimulator services
//     named after the device): one group per device.
//  4. Otherwise: the app the process belongs to (its top ancestor, or the app macOS holds
//     responsible for an XPC service).
//
// CPU includes processes that started and ended between two samples (a build's compiler jobs):
// when a process ends, its parent collects its CPU time (rusage "children" time). That growth is
// added to the parent's group, minus what was already counted while the child was seen running.

import AppKit
import Darwin

// MARK: - Facts

/// Facts about a process that don't change while it runs, read once per process (~30 µs:
/// arguments + environment are one sysctl, the working directory one proc_pidinfo).
struct ProcessFacts: Sendable {
    let path: String
    let args: [String]
    /// T3CODE_THREAD_ID from its environment.
    let threadID: String?
    let cwd: String?
    /// The process macOS holds responsible for this one (the app behind an XPC service), if another.
    let responsible: pid_t?

    var executable: String { (path as NSString).lastPathComponent }

    static func read(_ pid: pid_t) -> ProcessFacts {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
        let (args, thread) = argumentsAndThread(pid)
        let responsible = Responsibility.responsible(for: pid).flatMap { $0 != pid && $0 > 1 ? $0 : nil }
        return ProcessFacts(path: path, args: args, threadID: thread, cwd: workingDirectory(pid), responsible: responsible)
    }

    /// KERN_PROCARGS2: argc, the executable path, argv, then the environment. Of the environment
    /// only T3CODE_THREAD_ID is kept.
    private static func argumentsAndThread(_ pid: pid_t) -> ([String], String?) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return ([], nil) }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return ([], nil) }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 } // executable path
        while i < size, buf[i] == 0 { i += 1 } // padding
        let key = Array("T3CODE_THREAD_ID=".utf8)
        var args: [String] = []
        var thread: String?
        var index = 0
        while i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            if i == start { break } // end of the environment
            if index < argc {
                if args.count < 32 { args.append(String(decoding: buf[start..<min(i, start + 512)], as: UTF8.self)) }
            } else if thread == nil, i - start > key.count, buf[start..<start + key.count].elementsEqual(key) {
                thread = String(decoding: buf[(start + key.count)..<i], as: UTF8.self)
            }
            index += 1
            i += 1
        }
        return (args, thread)
    }

    private static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size)) > 0 else { return nil }
        let dir = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return dir.isEmpty || dir == "/" ? nil : dir
    }
}

/// `responsibility_get_pid_responsible_for_pid` (private; what Activity Monitor and privacy
/// prompts use). Looked up at runtime: without it, XPC services stay on their own.
enum Responsibility {
    private typealias Fn = @convention(c) (pid_t) -> pid_t
    private static let fn: Fn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: Fn.self) }
    static func responsible(for pid: pid_t) -> pid_t? { fn.map { $0(pid) } }
}

// MARK: - Sampling

/// One process in one sample.
struct ProcessSampleRow: Sendable {
    let pid: pid_t
    let ppid: pid_t
    /// The kernel's short name (proc_name).
    let name: String
    /// Share of one core since the previous sample, of the process itself (Activity Monitor's %CPU).
    let cpu: Double
    /// …and of its descendants that ended in between, as far as not counted while they ran.
    let ended: Double
    /// The busiest of those descendants (as of the previous sample): `ended` is mostly the last
    /// moments of its work (a build that just finished), so it is credited to its activity.
    let endedHeir: pid_t?
    /// Physical footprint in bytes (resident size for other users' processes, see `privileged`).
    let memory: Double
    /// Another user's process (root, _windowserver…): read through `ps`, without its
    /// arguments, environment or footprint.
    var privileged = false
}

/// Where the grouping reads processes from (the sampler; a fixed tree in tests).
protocol ProcessSource: AnyObject {
    var rows: [pid_t: ProcessSampleRow] { get }
    /// CPU no process accounts for (shares of one core): the kernel (kernel_task, which `ps`
    /// doesn't list), and processes that ended unseen under launchd.
    var unattributed: Double { get }
    /// Processes that started and ended between two samples (found by `discover()`): no CPU of
    /// their own here (it arrives as their parent's `ended`), but their place in the tree, so
    /// the work they did can be named.
    var ghosts: [pid_t: ProcessSampleRow] { get }
    func facts(_ pid: pid_t) -> ProcessFacts?
}

/// Walks every process. Not thread-safe: used on one queue.
///
/// This user's processes are read directly (proc_pid_rusage: exact CPU time, footprint). Other
/// users' (root daemons, WindowServer: often a third of all CPU) can't be; /bin/ps can (it runs
/// as root), so their cumulative CPU time comes from one `ps` per sample (~20 ms of ps's time).
/// The machine's total CPU time minus everything counted is the kernel's.
final class ProcessSampler: ProcessSource {
    private struct Seen { let start: UInt64; let own: UInt64; let children: UInt64; let ppid: pid_t; var rate: Double = 0 }
    private var previous: [pid_t: Seen] = [:]
    /// Other users' processes: CPU time in centiseconds, as `ps` reports it.
    private var previousPrivileged: [pid_t: (start: UInt64, centis: Int)] = [:]
    private var previousTime: UInt64 = 0
    private var previousWall: UInt64 = 0
    private var previousHost: (busy: UInt64, total: UInt64)?
    private var factsCache: [pid_t: (start: UInt64, name: String, facts: ProcessFacts)] = [:]
    private var identity: [pid_t: (start: UInt64, name: String)] = [:]
    /// Other users' processes' parent, start and name (they don't change while it runs).
    private var privilegedInfo: [pid_t: (ppid: pid_t, start: UInt64, name: String)] = [:]
    /// Processes `discover()` found since the last sample.
    private struct Found { let ppid: pid_t; let name: String; let start: UInt64; var facts: ProcessFacts?; var lastAlive: UInt64 }
    private var found: [pid_t: Found] = [:]
    private(set) var ghosts: [pid_t: ProcessSampleRow] = [:]
    private var ghostFacts: [pid_t: ProcessFacts] = [:]

    /// How many processes are running (all users), as of the last sample.
    private(set) var processCount = 0
    /// The rows of the last sample.
    private(set) var rows: [pid_t: ProcessSampleRow] = [:]
    /// Seconds the last sample covers (0 after the first: CPU needs two).
    private(set) var interval: Double = 0
    /// The whole machine's CPU use over the last sample (shares of one core), and what no process
    /// accounts for.
    private(set) var hostBusy: Double = 0
    private(set) var unattributed: Double = 0
    /// Read other users' processes through `ps` (off: they're part of `unattributed`)…
    var readsPrivileged = true
    /// …at most this often (seconds; in between, at the rates the last `ps` measured).
    var privilegedEvery: TimeInterval = 0
    private var previousPSTime: UInt64 = 0
    private var previousPSWall: UInt64 = 0
    private var privilegedRates: [pid_t: (cpu: Double, rss: Double)] = [:]

    /// ~5 ms for ~1300 processes, plus `ps`.
    func sample() {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        processCount = max(0, got)
        let now = mach_absolute_time()
        let wallNow = Self.micros()
        let ticks = previousTime > 0 ? Double(now - previousTime) : 0
        let seconds = ticks > 0 ? Self.seconds(UInt64(ticks)) : 0

        var current: [pid_t: Seen] = [:]
        var ids: [pid_t: (start: UInt64, name: String)] = [:]
        var out: [pid_t: (ppid: pid_t, name: String, own: Double, ended: Double, memory: Double)] = [:]
        var others: [(pid: pid_t, ppid: pid_t, name: String, start: UInt64)] = []
        var seenPrivileged: [pid_t: (ppid: pid_t, start: UInt64, name: String)] = [:]
        for pid in pids.prefix(processCount) where pid > 0 {
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else {
                // Another user's process: proc_pidinfo refuses, the process table doesn't (~150 µs,
                // so once per process).
                if let k = privilegedInfo[pid] ?? Self.kinfo(pid) {
                    seenPrivileged[pid] = k
                    ids[pid] = (k.start, k.name)
                    others.append((pid, k.ppid, k.name, k.start))
                }
                continue
            }
            let start = UInt64(bsd.pbi_start_tvsec) * 1_000_000 + UInt64(bsd.pbi_start_tvusec)
            let ppid = pid_t(bsd.pbi_ppid)
            let name = Self.string(bsd.pbi_name).nonEmpty ?? Self.string(bsd.pbi_comm)
            ids[pid] = (start, name)
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { others.append((pid, ppid, name, start)); continue }
            // rusage times are in mach time units on Apple silicon, like mach_absolute_time.
            let own = info.ri_user_time + info.ri_system_time
            let children = info.ri_child_user_time + info.ri_child_system_time
            current[pid] = Seen(start: start, own: own, children: children, ppid: ppid)
            var ownDelta: UInt64 = 0, childDelta: UInt64 = 0
            if ticks > 0 {
                if let p = previous[pid], p.start == start {
                    ownDelta = own &- min(own, p.own)
                    childDelta = children &- min(children, p.children)
                } else if start >= previousWall {
                    // Started since the previous sample: its whole life is in this interval.
                    ownDelta = own
                    childDelta = children
                }
            }
            out[pid] = (ppid, name, Double(ownDelta), Double(childDelta), Double(info.ri_phys_footprint))
        }
        // Descendants that ended: the nearest living ancestor's "children" time now holds their
        // whole life (it collected them, or a collector that ended too), part of which was counted
        // while they were seen running.
        // The heir is the one that most likely did the work: by CPU-seconds while seen, or (never
        // seen measured) by how long it lived, as if on one core.
        var heirs: [pid_t: (pid: pid_t, score: Double)] = [:]
        func livingAncestor(_ ppid: pid_t) -> pid_t? {
            var a = ppid, hops = 0
            while hops < 64, out[a] == nil {
                if let pa = previous[a] { a = pa.ppid } else if let f = found[a] { a = f.ppid } else { return nil }
                hops += 1
            }
            return previous[a] != nil ? a : nil
        }
        for (pid, p) in previous where current[pid]?.start != p.start {
            guard let a = livingAncestor(p.ppid), var heir = out[a] else { continue }
            heir.ended = max(0, heir.ended - Double(p.own + p.children))
            out[a] = heir
            let score = p.rate * Self.seconds(UInt64(max(ticks, 1)))
            if score > (heirs[a]?.score ?? -1) { heirs[a] = (pid, score) }
        }
        var ghosts: [pid_t: ProcessSampleRow] = [:]
        var ghostFacts: [pid_t: ProcessFacts] = [:]
        for (pid, f) in found where current[pid]?.start != f.start && ids[pid]?.start != f.start {
            ghosts[pid] = ProcessSampleRow(pid: pid, ppid: f.ppid, name: f.name, cpu: 0, ended: 0, endedHeir: nil, memory: 0)
            if let facts = f.facts { ghostFacts[pid] = facts }
            guard !ActivityGrouper.wrappers.contains(f.name), let a = livingAncestor(f.ppid) else { continue }
            // Commands (what a shell or an agent ran: read when found) first: a helper deeper down
            // may have lost its parent's trail.
            let score = Double(f.lastAlive - min(f.lastAlive, f.start)) / 1e6 + (f.facts != nil ? 1e6 : 0)
            if score > (heirs[a]?.score ?? -1) { heirs[a] = (pid, score) }
        }
        self.ghosts = ghosts
        self.ghostFacts = ghostFacts
        found = [:]
        var rows: [pid_t: ProcessSampleRow] = [:]
        for (pid, r) in out {
            rows[pid] = ProcessSampleRow(pid: pid, ppid: r.ppid, name: r.name,
                                         cpu: ticks > 0 ? r.own / ticks : 0, ended: ticks > 0 ? r.ended / ticks : 0,
                                         endedHeir: r.ended > 0 ? heirs[pid]?.pid : nil, memory: r.memory)
        }
        for (pid, r) in rows { current[pid]?.rate = r.cpu + r.ended }

        // Other users' processes, through ps: their CPU over the time since the last ps (which
        // can be longer than this sample: see `privilegedEvery`), the same rate in between.
        var privileged = previousPrivileged
        // (And right after the first, which only gives a starting point: no rates until the second.)
        let psDue = previousPSTime == 0 || privilegedRates.isEmpty || Self.seconds(now - previousPSTime) >= privilegedEvery - 0.5
        if readsPrivileged, !others.isEmpty {
            if psDue, let ps = Self.ps(others.map(\.pid)) {
                let psSeconds = previousPSTime > 0 ? Self.seconds(now - previousPSTime) : 0
                let since = previousPSWall
                privileged = [:]
                privilegedRates = [:]
                for o in others {
                    guard let r = ps[o.pid] else { continue }
                    privileged[o.pid] = (o.start, r.centis)
                    var cpu = 0.0
                    if psSeconds > 0 {
                        if let p = previousPrivileged[o.pid], p.start == o.start { cpu = Double(max(0, r.centis - p.centis)) / 100 / psSeconds }
                        else if o.start >= since { cpu = Double(r.centis) / 100 / psSeconds }
                    }
                    if psSeconds > 0 { privilegedRates[o.pid] = (cpu, r.rss) }
                }
                previousPSTime = now
                previousPSWall = wallNow
            }
            for o in others {
                guard let r = privilegedRates[o.pid] else { continue }
                var row = ProcessSampleRow(pid: o.pid, ppid: o.ppid, name: o.name, cpu: seconds > 0 ? r.cpu : 0, ended: 0, endedHeir: nil, memory: r.rss)
                row.privileged = true
                rows[o.pid] = row
            }
        }

        // The machine's total.
        let host = Self.hostTicks()
        if let h = host, let p = previousHost, h.total > p.total {
            hostBusy = Double(h.busy &- p.busy) / Double(h.total &- p.total) * Double(Self.cores)
            unattributed = max(0, hostBusy - rows.values.reduce(0) { $0 + $1.cpu + $1.ended })
        } else {
            hostBusy = 0
            unattributed = 0
        }
        previousHost = host

        privilegedInfo = seenPrivileged
        self.rows = rows
        interval = seconds
        identity = ids
        factsCache = factsCache.filter { ids[$0.key]?.start == $0.value.start }
        previous = current
        previousPrivileged = privileged
        previousTime = now
        previousWall = wallNow
    }

    /// Notes processes that started since the last look (~0.3 ms), without measuring anything:
    /// one that ends before the next sample can still be named. Commands (what a shell or an
    /// agent ran) have their arguments read now, while they still exist.
    func discover() {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0, previousTime > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        let now = Self.micros()
        var new: [(pid: pid_t, ppid: pid_t, name: String, start: UInt64)] = []
        for pid in pids.prefix(max(0, got)) where pid > 0 {
            if previous[pid] != nil || previousPrivileged[pid] != nil { continue }
            if found[pid] != nil { found[pid]?.lastAlive = now; continue }
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { continue }
            let start = UInt64(bsd.pbi_start_tvsec) * 1_000_000 + UInt64(bsd.pbi_start_tvusec)
            guard start >= previousWall else { continue } // was there at the last sample (another user's)
            new.append((pid, pid_t(bsd.pbi_ppid), Self.string(bsd.pbi_name).nonEmpty ?? Self.string(bsd.pbi_comm), start))
        }
        // Then which are commands: parents can be new too (`time swift build`).
        let newNames = Dictionary(new.map { ($0.pid, $0.name) }) { a, _ in a }
        for n in new {
            let parent = identity[n.ppid]?.name ?? found[n.ppid]?.name ?? newNames[n.ppid] ?? ""
            let command = ActivityGrouper.wrappers.contains(parent) || ActivityGrouper.agents[parent] != nil
                || ActivityGrouper.wrappers.contains(n.name)
            found[n.pid] = Found(ppid: n.ppid, name: n.name, start: n.start, facts: command ? ProcessFacts.read(n.pid) : nil, lastAlive: now)
        }
    }

    /// Read on first use per process, and again when it becomes another program (exec: same pid
    /// and start, new name; `zsh -c cmd` often execs its command).
    func facts(_ pid: pid_t) -> ProcessFacts? {
        guard let id = identity[pid] else { return ghostFacts[pid] }
        if let c = factsCache[pid], c.start == id.start, c.name == id.name { return c.facts }
        let f = ProcessFacts.read(pid)
        factsCache[pid] = (id.start, id.name, f)
        return f
    }

    /// Parent, start and name from the process table (sysctl KERN_PROC_PID), which any process
    /// may read. The name is cut at 16 characters there: the executable's file name is preferred.
    private static func kinfo(_ pid: pid_t) -> (ppid: pid_t, start: UInt64, name: String)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        let start = UInt64(tv.tv_sec) * 1_000_000 + UInt64(tv.tv_usec)
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let exe = proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? (String(cString: path) as NSString).lastPathComponent : ""
        let name = exe.isEmpty ? string(info.kp_proc.p_comm) : String(exe.prefix(32))
        return (info.kp_eproc.e_ppid, start, name)
    }

    /// `ps -o pid=,time=,rss= -p …`: cumulative CPU time ([[dd-]hh:]mm:ss.cc) and resident KB.
    /// Spawned directly (posix_spawn): Foundation's Process took ~70 ms more per run.
    private static func ps(_ pids: [pid_t]) -> [pid_t: (centis: Int, rss: Double)]? {
        guard let data = run("/bin/ps", ["-o", "pid=,time=,rss=", "-p", pids.map(String.init).joined(separator: ",")]) else { return nil }
        var out: [pid_t: (Int, Double)] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 3, let pid = pid_t(f[0]), let centis = centiseconds(f[1]), let rss = Double(f[2]) else { continue }
            out[pid] = (centis, rss * 1024)
        }
        return out
    }

    /// Runs a program and returns what it printed (nil if it couldn't start).
    static func run(_ path: String, _ args: [String]) -> Data? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, fds[0])
        posix_spawn_file_actions_addclose(&actions, fds[1])
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, path, &actions, nil, argv, environ)
        close(fds[1])
        guard spawned == 0 else { close(fds[0]); return nil }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fds[0], &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        close(fds[0])
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return data
    }

    /// "1-02:03:04.56", "02:03:04.56", "3:04.56" → centiseconds.
    static func centiseconds(_ s: Substring) -> Int? {
        var rest = s
        var days = 0
        if let dash = rest.firstIndex(of: "-") {
            guard let d = Int(rest[..<dash]) else { return nil }
            days = d
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":")
        guard let last = parts.last, let secs = Double(last) else { return nil }
        var total = secs
        var mult = 60.0
        for part in parts.dropLast().reversed() {
            guard let v = Double(part) else { return nil }
            total += v * mult
            mult *= 60
        }
        return Int((total + Double(days) * 86400) * 100 + 0.5)
    }

    private static let cores = ProcessInfo.processInfo.activeProcessorCount
    private static func hostTicks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1), idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        return (user + system + nice, user + system + idle + nice)
    }

    static func seconds(_ machTicks: UInt64) -> Double {
        Double(machTicks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
    private static let timebase: mach_timebase_info_data_t = { var tb = mach_timebase_info(); mach_timebase_info(&tb); return tb }()
    private static func micros() -> UInt64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return UInt64(tv.tv_sec) * 1_000_000 + UInt64(tv.tv_usec)
    }
    private static func string<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Activities

/// A group of processes doing one thing.
struct Activity: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case build, agent, tool, simulator, app, system, kernel }

    /// Stable while the activity runs (the task's pid, the simulator's device, the app's pid).
    let id: String
    let kind: Kind
    /// "iOS build", "Claude agent", "Simulator", "Helium".
    var title: String
    /// What it works on: the scheme, the project, the device. nil when nothing better than the title.
    var subject: String?
    /// The T3 thread that started it, if any.
    var thread: String?
    /// The thread was found on the task (or the agent above it), not only on a detached process.
    var threadIsDirect: Bool
    /// A process whose icon stands for the group (the app), if it has one.
    var iconPID: pid_t?
    var cpu: Double
    var memory: Double
    /// Its processes, busiest first (by CPU), with their own share.
    var members: [ProcessUsage]
    var processCount: Int

    /// What "the same activity" means across runs, for the last 10 minutes: the same build of the
    /// same project for the same thread is one row however often it ran (each run is a new task).
    var mergeKey: String {
        switch kind {
        case .build, .tool: "\(kind.rawValue)|\(title)|\(subject ?? "")|\(thread ?? "")"
        case .agent: thread.map { "agent|\($0)" } ?? id
        default: id
        }
    }
}

/// Places processes into activities. Run on the sampler's queue.
final class ActivityGrouper {
    let source: ProcessSource
    init(sampler: ProcessSource) { source = sampler }

    /// Simulators an agent's work named (by UDID: `-destination id=…`, `--udid …`), and when: a
    /// simulator stays linked to that thread for a while after the command that named it ends.
    private var simulatorThreads: [String: (thread: String, at: Date)] = [:]
    /// Where each process went last time (for crediting the last moments of ended ones).
    private var lastPlacement: [pid_t: Placement] = [:]

    /// Programs that only run another one (the one they run is the task).
    static let wrappers: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "nu", "env", "nohup", "timeout",
                                        "gtimeout", "xargs", "script", "login", "sudo", "caffeinate", "time", "nice", "arch",
                                        "xcrun", "tmux", "screen", "-zsh", "-bash", "-fish", "sandbox-exec", "stdbuf",
                                        "taskpolicy", "direnv", "flock", "watch", "entr"]
    static let agents: [String: String] = ["claude": "Claude agent", "codex": "Codex agent", "opencode": "OpenCode agent",
                                           "gemini": "Gemini agent", "cursor-agent": "Cursor agent", "amp": "Amp agent",
                                           "aider": "Aider agent", "goose": "Goose agent", "droid": "Droid agent"]
    /// System daemons that do one job together, by process name (macOS's own background work).
    static let families: [String: (title: String, subject: String?)] = {
        var f: [String: (String, String?)] = [:]
        func add(_ names: [String], _ title: String, _ subject: String? = nil) { for n in names { f[n] = (title, subject) } }
        add(["mds", "mds_stores", "mdworker", "mdworker_shared", "mdbulkimport", "mdsync", "corespotlightd", "spotlightknowledged",
             "spotlightknowledged.updater", "Spotlight", "searchpartyuseragent"], "Spotlight", "indexing")
        add(["backupd", "backupd-helper", "TMHelperAgent"], "Time Machine", "backing up")
        add(["photoanalysisd", "mediaanalysisd", "photolibraryd", "mediaanalysisd-access", "PhotosReliveWidget"], "Photos", "analysing the library")
        add(["softwareupdated", "softwareupdate", "mobileassetd", "SoftwareUpdateNotificationManager", "installd",
             "system_installd", "storedownloadd"], "Software Update")
        add(["cloudd", "bird", "fileproviderd", "FileProvider", "nsurlsessiond", "CloudKeychainProxy"], "iCloud", "syncing")
        add(["siriactionsd", "siriknowledged", "siriinferenced", "intelligenceplatformd", "IntelligencePlatformComputeService",
             "intelligencetasksd", "BiomeAgent", "biomesyncd", "knowledgeconstructiond", "duetexpertd", "ContextStoreAgent",
             "generativeexperiencesd", "modelmanagerd", "AppIntentsLiveEntityService", "suggestd", "proactived"],
            "Apple Intelligence & Siri")
        add(["XProtect", "XprotectService", "XProtectPluginService", "syspolicyd", "trustd", "amfid", "MRT"], "Security checks")
        add(["diagnosticd", "logd", "ReportCrash", "spindump", "osanalyticshelper", "symptomsd", "analyticsd", "sysdiagnose"],
            "System logging & diagnostics")
        add(["WindowServer"], "WindowServer", "drawing the screen")
        add(["coreaudiod", "audioclocksyncd", "AudioComponentRegistrar"], "Audio")
        add(["fseventsd", "revisiond", "apfsd", "deleted", "deleted_helper"], "File system")
        add(["sysmond"], "sysmond", "serving Activity Monitor and top")
        return f
    }()

    /// Builds the activities of the source's last sample.
    func activities() -> [Activity] {
        // Ended processes take part in the tree (to name what they did), not in the sums.
        let rows = source.rows.merging(source.ghosts) { live, _ in live }
        var placed: [pid_t: Placement] = [:]
        var groups: [String: Activity] = [:]
        // T3 Code's own processes: by name first (reading every process's facts costs ~60 ms).
        let t3 = Set(rows.compactMap { pid, row in row.name.hasPrefix("T3 Code") && isT3App(pid) ? pid : nil })
        let udids = Simulators.udids()
        udidCache = udidCache.filter { rows[$0.key] != nil }

        func add(_ place: Placement, pid: pid_t, name: String, cpu: Double, memory: Double, counts: Bool) {
            var g = groups[place.key] ?? Activity(id: place.key, kind: place.kind, title: place.title, subject: place.subject,
                                                  thread: place.thread, threadIsDirect: place.threadIsDirect, iconPID: place.iconPID,
                                                  cpu: 0, memory: 0, members: [], processCount: 0)
            if g.thread == nil, let t = place.thread { g.thread = t; g.threadIsDirect = place.threadIsDirect }
            g.cpu += cpu
            g.memory += memory
            if counts {
                g.processCount += 1
                g.members.append(ProcessUsage(pid: pid, name: name, cpu: cpu, memory: memory))
            }
            groups[place.key] = g
        }
        for (pid, row) in source.rows where row.cpu + row.ended > 0.0005 || row.memory > 20_000_000 {
            let place = placement(of: pid, rows: rows, t3: t3, udids: udids, memo: &placed)
            let heirPlace = row.endedHeir.flatMap { heir in
                lastPlacement[heir] ?? (rows[heir] != nil ? placement(of: heir, rows: rows, t3: t3, udids: udids, memo: &placed) : nil)
            }
            if let heir = row.endedHeir, let heirPlace, heirPlace.key != place.key {
                add(place, pid: pid, name: displayName(pid, row), cpu: row.cpu, memory: row.memory, counts: true)
                add(heirPlace, pid: heir, name: "", cpu: row.ended, memory: 0, counts: false)
            } else {
                add(place, pid: pid, name: displayName(pid, row), cpu: row.cpu + row.ended, memory: row.memory, counts: true)
            }
        }
        lastPlacement = placed
        if source.unattributed >= 0.01 {
            groups["kernel"] = Activity(id: "kernel", kind: .kernel, title: "macOS kernel", subject: nil, thread: nil,
                                        threadIsDirect: false, iconPID: nil, cpu: source.unattributed, memory: 0,
                                        members: [], processCount: 0)
        }
        let now = Date()
        simulatorThreads = simulatorThreads.filter { now.timeIntervalSince($0.value.at) < 600 }
        return groups.values.map { g in
            var g = g
            g.members.sort { $0.cpu > $1.cpu }
            if g.kind == .simulator {
                if g.thread == nil, let link = simulatorThreads[String(g.id.dropFirst(4))] { g.thread = link.thread }
                // The app it's running (the busiest one installed on the device).
                if let app = g.members.first(where: { $0.cpu > 0.01 && (source.facts($0.pid)?.path.contains("/Containers/Bundle/Application/") ?? false) }) {
                    g.subject = [g.subject, app.name].compactMap { $0 }.joined(separator: " · ")
                }
            }
            if g.members.count > 8 { g.members = Array(g.members.prefix(8)) }
            return g
        }
    }

    // MARK: Placement

    private struct Placement {
        var key: String
        var kind: Activity.Kind
        var title: String
        var subject: String?
        var thread: String?
        var threadIsDirect: Bool
        var iconPID: pid_t?
    }

    private func placement(of pid: pid_t, rows: [pid_t: ProcessSampleRow], t3: Set<pid_t>, udids: Set<String>,
                           memo: inout [pid_t: Placement]) -> Placement {
        if let p = memo[pid] { return p }
        // Ancestry, from the process up to (not including) launchd.
        var chain: [pid_t] = []
        var cur = pid
        while cur > 1, chain.count < 64, let r = rows[cur] {
            chain.append(cur)
            cur = r.ppid
        }
        let place = resolve(chain: chain, rows: rows, t3: t3, udids: udids)
        memo[pid] = place
        return place
    }

    /// The simulator a process's arguments name, if any (cached while it runs).
    private var udidCache: [pid_t: String?] = [:]
    private func simulatorUDID(_ pid: pid_t, _ udids: Set<String>) -> String? {
        if let c = udidCache[pid] { return c }
        var found: String?
        if !udids.isEmpty, let args = source.facts(pid)?.args {
            outer: for a in args where a.utf8.count >= 36 {
                for token in Simulators.uuidTokens(in: a) where udids.contains(token) { found = token; break outer }
            }
        }
        udidCache[pid] = found
        return found
    }

    private func resolve(chain: [pid_t], rows: [pid_t: ProcessSampleRow], t3: Set<pid_t>, udids: Set<String>) -> Placement {
        guard let pid = chain.first else { return Placement(key: "?", kind: .system, title: "?", threadIsDirect: false) }
        let top = Array(chain.reversed()) // root first

        // 1. Under an agent: one T3 Code started (its child, with the thread id), or one started
        //    in a terminal. What the agent runs is a task of its own; its helpers (MCP servers)
        //    are the agent's.
        let t3Agent = top.firstIndex { rows[$0].map { t3.contains($0.ppid) } ?? false && source.facts($0)?.threadID != nil }
        if let ai = t3Agent ?? top.firstIndex(where: isAgent) {
            let agent = top[ai]
            let thread = source.facts(agent)?.threadID
            if let thread, let udid = top[ai...].lazy.compactMap({ self.simulatorUDID($0, udids) }).first {
                simulatorThreads[udid] = (thread, Date())
            }
            if let task = taskRoot(in: Array(top[(ai + 1)...])) {
                return describeTask(task, thread: thread, direct: thread != nil)
            }
            // Without a project (an agent working in your home folder): the app it runs in.
            let host = thread == nil ? top[..<ai].reversed().lazy.compactMap({ self.appName($0) }).first : nil
            return Placement(key: "agent:\(agent)", kind: .agent, title: agentTitle(agent),
                             subject: project(source.facts(agent)?.cwd) ?? host,
                             thread: thread, threadIsDirect: thread != nil, iconPID: nil)
        }

        // 2. iOS Simulator: under the device's launchd_sim, a CoreSimulator service named after the
        //    device, or a tool driving it (T3's device runner, simctl) that names it.
        if let sim = top.first(where: { rows[$0]?.name == "launchd_sim" }), let udid = Simulators.udid(inLaunchdSimArgs: source.facts(sim)?.args ?? []) {
            return simulator(udid: udid)
        }
        if let name = rows[pid]?.name, name.hasPrefix("Sim"), let device = Simulators.deviceName(inServiceName: name) {
            if let udid = Simulators.udid(named: device) { return simulator(udid: udid) }
            return Placement(key: "sim:\(device)", kind: .simulator, title: "Simulator", subject: device, threadIsDirect: false)
        }
        if let udid = chain.lazy.compactMap({ self.simulatorUDID($0, udids) }).first {
            return simulator(udid: udid)
        }

        if let root = top.first, t3.contains(root) {
            return Placement(key: "app:t3", kind: .app, title: appName(root) ?? "T3 Code", threadIsDirect: false, iconPID: root)
        }

        // 3. Xcode building (the app's build service and its compilers).
        if let service = top.first(where: { ["SWBBuildService", "XCBBuildService"].contains(rows[$0]?.name ?? "") }) {
            return Placement(key: "xcode-build:\(service)", kind: .build, title: "Xcode build", subject: nil,
                             threadIsDirect: false, iconPID: top.first)
        }

        // 4. An agent's command that outlived the agent's shell (`nohup npm run dev &`): its own
        //    thread id, under launchd. A task some shell started (a terminal). Or a process that
        //    carries a thread id although its agent is gone.
        if let root = top.first, !isApp(root), let thread = source.facts(root)?.threadID {
            return describeTask(root, thread: thread, direct: false)
        }
        if let task = taskRoot(in: top) {
            let thread = top.lazy.compactMap { self.source.facts($0)?.threadID }.first
            return describeTask(task, thread: thread, direct: false, under: top.first)
        }
        if let root = top.first, !isApp(root), let thread = top.lazy.compactMap({ self.source.facts($0)?.threadID }).first {
            return describeTask(root, thread: thread, direct: false)
        }

        // 5. The app it belongs to: its top ancestor, or the one responsible for it.
        var root = top.first ?? pid
        if let r = source.facts(root)?.responsible, rows[r] != nil, !isApp(root) {
            root = topAncestor(r, rows) ?? r
            if t3.contains(root) {
                return Placement(key: "app:t3", kind: .app, title: appName(root) ?? "T3 Code", threadIsDirect: false, iconPID: root)
            }
        }
        if let name = appName(root) {
            return Placement(key: "app:\(root)", kind: .app, title: name, threadIsDirect: false, iconPID: root)
        }

        // 6. macOS's own background work, by job.
        if let name = rows[pid]?.name, let family = Self.families[name] ?? (rows[root]?.name).flatMap({ Self.families[$0] }) {
            return Placement(key: "family:\(family.title)", kind: .system, title: family.title, subject: family.subject, threadIsDirect: false)
        }
        return Placement(key: "proc:\(root)", kind: .system, title: displayName(root, rows[root]), threadIsDirect: false, iconPID: nil)
    }

    /// The first program after the first wrapper (shell) in `chain` (root first): what someone
    /// typed, or what an agent ran. nil without a shell (an app and its helpers, an agent's own
    /// helpers), or when the chain is only shells.
    private func taskRoot(in chain: [pid_t]) -> pid_t? {
        guard let shell = chain.firstIndex(where: isShell) else { return nil }
        return chain[shell...].first { !isShell($0) }
    }

    /// A process of the last sample, or one that ended since the one before.
    private func row(_ pid: pid_t) -> ProcessSampleRow? { source.rows[pid] ?? source.ghosts[pid] }

    private func isShell(_ pid: pid_t) -> Bool {
        guard let name = row(pid)?.name else { return false }
        return Self.wrappers.contains(name)
    }

    /// A coding agent's own process (claude's executable is named after its version: by argv[0]).
    private func isAgent(_ pid: pid_t) -> Bool {
        guard let row = row(pid), !row.privileged, !Self.wrappers.contains(row.name) else { return false }
        if Self.agents[row.name] != nil { return true }
        guard let a0 = source.facts(pid)?.args.first else { return false }
        return Self.agents[(a0 as NSString).lastPathComponent] != nil
    }

    private func topAncestor(_ pid: pid_t, _ rows: [pid_t: ProcessSampleRow]) -> pid_t? {
        var cur = pid, last: pid_t?
        while cur > 1, let r = rows[cur] { last = cur; cur = r.ppid }
        return last
    }

    private func simulator(udid: String) -> Placement {
        Placement(key: "sim:\(udid)", kind: .simulator, title: "Simulator", subject: Simulators.name(of: udid), threadIsDirect: false)
    }

    // MARK: Naming tasks

    private func describeTask(_ task: pid_t, thread: String?, direct: Bool, under root: pid_t? = nil) -> Placement {
        let f = source.facts(task)
        let name = row(task)?.name ?? "?"
        let exe = (f?.args.first).map { ($0 as NSString).lastPathComponent } ?? name
        let args = Array((f?.args ?? []).dropFirst())
        let proj = project(f?.cwd)
        let (kind, title, subject) = Self.describe(exe: exe, args: args, project: proj, fallback: displayName(task, row(task)))
        var s = subject
        if !direct, thread == nil, let root, isApp(root), let app = appName(root) {
            s = s ?? app // a terminal's command: say where it runs
        }
        return Placement(key: "task:\(task)", kind: kind, title: title, subject: s, thread: thread, threadIsDirect: direct, iconPID: nil)
    }

    /// What a command is, from its program and arguments: ("iOS build", "Rise") for
    /// `xcodebuild -scheme Rise -destination 'platform=iOS Simulator,…'`.
    static func describe(exe: String, args: [String], project: String?, fallback: String) -> (Activity.Kind, String, String?) {
        func value(after flags: String...) -> String? {
            for flag in flags {
                if let i = args.firstIndex(of: flag), i + 1 < args.count { return args[i + 1] }
                if let a = args.first(where: { $0.hasPrefix(flag + "=") }) { return String(a.dropFirst(flag.count + 1)) }
            }
            return nil
        }
        // Not flags, nor toolchain selectors (`cargo +nightly test`).
        func positional(_ skip: Int = 0) -> String? { args.filter { !$0.hasPrefix("-") && !$0.hasPrefix("+") }.dropFirst(skip).first }
        func base(_ s: String) -> String { (s as NSString).lastPathComponent }
        func stem(_ s: String) -> String { (base(s) as NSString).deletingPathExtension }

        switch exe {
        case "xcodebuild":
            let dest = [value(after: "-destination"), value(after: "-sdk")].compactMap { $0 }.joined(separator: " ").lowercased()
            let platform = dest.contains("ios") || dest.contains("iphone") ? "iOS"
                : dest.contains("watch") ? "watchOS" : dest.contains("tvos") || dest.contains("appletv") ? "tvOS"
                : dest.contains("xros") || dest.contains("vision") ? "visionOS" : dest.contains("macos") ? "macOS" : "Xcode"
            let actions = ["test-without-building", "build-for-testing", "test", "archive", "analyze", "clean", "build"]
            let action = actions.first(where: args.contains) ?? "build"
            let verb = action == "test-without-building" || action == "build-for-testing" ? "test" : action
            let subject = value(after: "-scheme")
                ?? (value(after: "-workspace") ?? value(after: "-project")).map(stem)
                ?? project
            return (.build, "\(platform) \(verb)", subject)
        case "swift", "swift-build", "swift-test", "swift-run", "swift-package":
            let sub = exe == "swift" ? (positional() ?? "") : String(exe.dropFirst(6))
            if ["build", "test", "run"].contains(sub) { return (.build, "Swift \(sub)", project) }
            return (.tool, exe == "swift" && sub.isEmpty ? "Swift" : "Swift \(sub)", project)
        case "cargo":
            let sub = positional() ?? ""
            return (["build", "test", "run", "check", "clippy", "bench", "install"].contains(sub) ? .build : .tool, "Cargo \(sub)".trimmed, project)
        case "go":
            let sub = positional() ?? ""
            return (["build", "test", "run", "install", "vet"].contains(sub) ? .build : .tool, "Go \(sub)".trimmed, project)
        case "make", "gmake", "ninja", "cmake", "bazel", "bazelisk", "gradle", "gradlew", "mvn", "tuist", "xcodegen", "fastlane", "pod":
            let target = exe == "make" || exe == "gmake" || exe == "ninja" ? positional() : nil
            return (.build, ([exe == "gmake" ? "make" : exe, target].compactMap { $0 }).joined(separator: " "), project)
        case "npm", "pnpm", "yarn", "bun", "deno", "npx", "bunx", "pnpx":
            let sub = positional()
            let script = sub == "run" || sub == "exec" || sub == "x" ? positional(1) : sub
            let title = [exe, script].compactMap { $0 }.joined(separator: " ")
            let building = ["build", "test", "tsc", "lint", "typecheck", "check", "vitest", "jest"].contains { title.contains($0) }
            return (building ? .build : .tool, title, project)
        case "node", "nodejs":
            // node …/node_modules/vite/bin/vite.js → vite; node script.js → node script.js
            guard let script = positional() else { return (.tool, "node", project) }
            let parts = script.split(separator: "/").map(String.init)
            if let i = parts.lastIndex(of: "node_modules"), i + 1 < parts.count {
                let pkg = parts[i + 1].hasPrefix("@") && i + 2 < parts.count ? parts[i + 2] : parts[i + 1]
                let building = ["typescript", "tsc", "vitest", "jest", "eslint", "webpack", "esbuild", "rollup", "turbo", "next"].contains(pkg)
                return (building ? .build : .tool, pkg == "typescript" ? "tsc" : pkg, project)
            }
            return (.tool, "node \(base(script))", project)
        case _ where exe.hasPrefix("python") || exe == "Python" || exe == "uv" || exe == "uvx":
            if exe == "uv" || exe == "uvx" { return (.tool, ([exe] + args.prefix(2)).joined(separator: " "), project) }
            if let i = args.firstIndex(of: "-m"), i + 1 < args.count { return (.tool, "Python \(args[i + 1])", project) }
            return (.tool, "Python" + (positional().map { " \(base($0))" } ?? ""), project)
        case "ruby", "bundle", "rake", "rails":
            return (.tool, ([exe] + [positional()].compactMap { $0 }.map(base)).joined(separator: " "), project)
        case "docker", "docker-compose", "colima", "limactl", "podman":
            return (.tool, ([exe] + [positional()].compactMap { $0 }).joined(separator: " "), project)
        case "git":
            return (.tool, "git \(positional() ?? "")".trimmed, project)
        case "clang", "clang++", "cc", "c++", "swiftc", "swift-frontend", "rustc", "ld", "ld64":
            return (.build, "Compiling", project)
        default:
            if let agent = agents[exe] { return (.agent, agent, project) }
            return (.tool, fallback, project)
        }
    }

    private func agentTitle(_ pid: pid_t) -> String {
        let name = row(pid)?.name ?? ""
        let exe = (source.facts(pid)?.args.first).map { ($0 as NSString).lastPathComponent } ?? name
        return Self.agents[exe] ?? Self.agents[name] ?? "Agent"
    }

    /// "Tuck" for ~/.t3/worktrees/Tuck/t3-…/Sources, the git repository's folder otherwise.
    private func project(_ cwd: String?) -> String? {
        guard let cwd else { return nil }
        let parts = cwd.split(separator: "/").map(String.init)
        if let i = parts.firstIndex(of: ".t3"), i + 2 < parts.count, ["worktrees", "projects"].contains(parts[i + 1]) {
            return parts[i + 2]
        }
        return Projects.repositoryName(containing: cwd)
    }

    // MARK: Names

    private func isT3App(_ pid: pid_t) -> Bool {
        guard let path = source.facts(pid)?.path else { return false }
        return path.contains("/T3 Code") && path.contains(".app/Contents/MacOS/")
    }

    /// A process that is an app's main executable (not a helper inside it).
    private func isApp(_ pid: pid_t) -> Bool {
        guard let path = source.facts(pid)?.path, let r = path.range(of: ".app/Contents/MacOS/") else { return false }
        return !path[..<r.lowerBound].contains(".app/") // not nested in another app
    }

    private func appName(_ pid: pid_t) -> String? {
        if let n = Names.runningAppName(pid) { return n }
        guard let path = source.facts(pid)?.path, let r = path.range(of: ".app/") else { return nil }
        return (String(path[..<r.lowerBound]) as NSString).lastPathComponent
    }

    func displayName(_ pid: pid_t, _ row: ProcessSampleRow?) -> String {
        // A process can set its own title (npm: "npm exec @playwright/mcp@latest --config …"): its first words.
        if let n = Names.localizedName(pid) { return n.split(separator: " ").prefix(3).joined(separator: " ") }
        let f = source.facts(pid)
        // Agents' executables are named after their version ("2.1.334"): use the command they were run as.
        // A program whose file was replaced while running (an update) reports "deleted".
        if let exe = f?.executable, !exe.isEmpty, exe.first?.isNumber == false, exe != "deleted", !exe.hasSuffix("(deleted)") { return exe }
        if let a0 = f?.args.first, !a0.isEmpty { return (a0 as NSString).lastPathComponent }
        return row?.name ?? "pid \(pid)"
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
}

// MARK: - Lookups (cached)

enum Names {
    /// Per pid: the app's name, and whether it's an app proper (not an XPC service or agent).
    nonisolated(unsafe) private static var cache: [pid_t: (name: String, app: Bool)?] = [:]
    private static let lock = NSLock()
    private static func lookup(_ pid: pid_t) -> (name: String, app: Bool)? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache[pid] { return c }
        let r = NSRunningApplication(processIdentifier: pid)
        let n = r.flatMap { app in app.localizedName.map { ($0, app.activationPolicy != .prohibited) } }
        if cache.count > 4000 { cache.removeAll() }
        cache[pid] = n
        return n
    }
    /// An app's name (Dock or menu bar apps), for naming groups.
    static func runningAppName(_ pid: pid_t) -> String? { lookup(pid).flatMap { $0.app ? $0.name : nil } }
    /// Any name Launch Services knows (XPC services too), for naming processes.
    static func localizedName(_ pid: pid_t) -> String? { lookup(pid)?.name }
}

enum Projects {
    nonisolated(unsafe) private static var cache: [String: String?] = [:]
    private static let lock = NSLock()

    /// The folder holding `.git` at or above `dir`, else nil. Home and system folders don't count.
    static func repositoryName(containing dir: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache[dir] { return c }
        var url = URL(fileURLWithPath: dir)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var found: String?
        while url.path.count > home.count, url.path.hasPrefix(home) {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { found = url.lastPathComponent; break }
            url.deleteLastPathComponent()
        }
        if cache.count > 500 { cache.removeAll() }
        cache[dir] = found
        return found
    }
}

/// Simulator devices: ~/Library/Developer/CoreSimulator/Devices/<UDID>/device.plist names them.
enum Simulators {
    nonisolated(unsafe) private static var names: [String: String] = [:]
    nonisolated(unsafe) private static var loadedAt: Date?
    private static let lock = NSLock()

    static func udid(inLaunchdSimArgs args: [String]) -> String? {
        for a in args {
            let parts = a.split(separator: "/")
            if let i = parts.firstIndex(of: "Devices"), i + 1 < parts.count, parts[i + 1].count == 36 { return String(parts[i + 1]) }
        }
        return nil
    }

    /// "SimMetalHost (Rise-Caustic: default)" → "Rise-Caustic" (the kernel cuts names at 32 bytes).
    static func deviceName(inServiceName name: String) -> String? {
        guard let open = name.firstIndex(of: "(") else { return nil }
        let rest = name[name.index(after: open)...]
        let end = rest.firstIndex(of: ":") ?? rest.firstIndex(of: ")") ?? rest.endIndex
        let device = rest[..<end].trimmingCharacters(in: .whitespaces)
        return device.isEmpty ? nil : device
    }

    static func name(of udid: String) -> String? {
        load()
        lock.lock(); defer { lock.unlock() }
        return names[udid]
    }

    /// Substrings shaped like a UUID (8-4-4-4-12 hex digits), uppercased.
    static func uuidTokens(in s: String) -> [String] {
        let bytes = Array(s.utf8)
        guard bytes.count >= 36 else { return [] }
        func hex(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...70).contains(b) || (97...102).contains(b) }
        var out: [String] = []
        var i = 0
        while i + 36 <= bytes.count {
            var ok = true
            for j in 0..<36 {
                let b = bytes[i + j]
                if [8, 13, 18, 23].contains(j) ? b != 45 : !hex(b) { ok = false; break }
            }
            if ok, i + 36 == bytes.count || !hex(bytes[i + 36]), i == 0 || !hex(bytes[i - 1]) {
                out.append(String(decoding: bytes[i..<i + 36], as: UTF8.self).uppercased())
                i += 36
            } else {
                i += 1
            }
        }
        return out
    }

    static func udids() -> Set<String> {
        load()
        lock.lock(); defer { lock.unlock() }
        return Set(names.keys)
    }

    static func udid(named device: String) -> String? {
        load()
        lock.lock(); defer { lock.unlock() }
        return names.first { $0.value == device }?.key
    }

    private static func load() {
        lock.lock()
        let stale = loadedAt.map { Date().timeIntervalSince($0) > 60 } ?? true
        lock.unlock()
        guard stale else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        var found: [String: String] = [:]
        for udid in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where udid.count == 36 {
            let plist = dir.appendingPathComponent(udid).appendingPathComponent("device.plist")
            if let d = NSDictionary(contentsOf: plist), let name = d["name"] as? String { found[udid] = name }
        }
        lock.lock()
        names = found
        loadedAt = Date()
        lock.unlock()
    }
}

// MARK: - The last 10 minutes

/// What an activity used over the log's window.
struct ActivitySummary: Identifiable, Sendable {
    var activity: Activity
    /// Average share of one core over the window.
    var average: Double
    /// Its busiest moment (share of one core) and its largest footprint.
    var peak: Double
    var peakMemory: Double
    /// When it was last seen busy (seconds since the reference date).
    var lastSeen: TimeInterval
    /// How many separate runs it was (a build run three times).
    var runs: Int
    var id: String { activity.mergeKey }
}

/// What the activities used over the last 10 minutes, one entry per process walk.
@MainActor
final class ActivityLog {
    /// How far back it (and the graphs) go.
    nonisolated static let window: TimeInterval = 600
    private struct Entry { let t: TimeInterval; let interval: TimeInterval; let activities: [Activity] }
    private var entries: [Entry] = []

    func add(_ activities: [Activity], interval: TimeInterval, at t: TimeInterval) {
        let kept = activities.filter { $0.cpu > 0.005 || $0.memory > 100_000_000 }.map { a -> Activity in
            var a = a
            a.members = [] // only "now" lists them
            return a
        }
        entries.append(Entry(t: t, interval: interval, activities: kept))
        if let first = entries.firstIndex(where: { t - $0.t <= ActivityLog.window }), first > 0 { entries.removeFirst(first) }
    }

    func clear() { entries = [] }

    /// Seconds the log covers (up to the window).
    func span(now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> TimeInterval {
        guard let first = entries.first else { return 0 }
        return min(ActivityLog.window, now - first.t + first.interval)
    }

    /// Busiest first (by CPU time over the window). Runs of the same thing (see
    /// Activity.mergeKey) are one row.
    func summary(now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> [ActivitySummary] {
        let span = max(1, span(now: now))
        var out: [String: ActivitySummary] = [:]
        var runs: [String: Set<String>] = [:]
        for e in entries {
            for a in e.activities {
                let key = a.mergeKey
                var s = out[key] ?? ActivitySummary(activity: a, average: 0, peak: 0, peakMemory: 0, lastSeen: e.t, runs: 0)
                s.average += a.cpu * e.interval / span
                s.peak = max(s.peak, a.cpu)
                s.peakMemory = max(s.peakMemory, a.memory)
                if a.cpu > 0.005 { s.lastSeen = e.t }
                // The newest description (a thread found later, a renamed task).
                let thread = s.activity.thread
                s.activity = a
                if a.thread == nil { s.activity.thread = thread }
                runs[key, default: []].insert(a.id)
                s.runs = runs[key]!.count
                out[key] = s
            }
        }
        return out.values.sorted { $0.average > $1.average }
    }
}

// MARK: - T3 threads

/// Titles and links of T3 Code threads, from T3's own CLI (`t3 thread show <id> --json`, ~0.5 s),
/// looked up when a thread first shows and again every 2 minutes while it does.
@MainActor
final class T3Threads: ObservableObject {
    struct Info: Equatable {
        var title: String
        /// running, waiting, completed, …
        var status: String?
        var link: URL?
    }

    @Published private(set) var info: [String: Info] = [:]
    private var fetchedAt: [String: Date] = [:]
    private var inFlight: Set<String> = []

    private static let home: URL = {
        if let h = ProcessInfo.processInfo.environment["T3CODE_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")
    }()
    private static var cli: URL { home.appendingPathComponent("bin/t3") }
    private static var environmentID: String? {
        (try? String(contentsOf: home.appendingPathComponent("userdata/environment-id"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Looks up the threads not known yet (or not lately).
    func want(_ ids: some Sequence<String>) {
        for id in Set(ids) where !inFlight.contains(id) {
            if let at = fetchedAt[id], Date().timeIntervalSince(at) < 120 { continue }
            guard inFlight.count < 3, FileManager.default.isExecutableFile(atPath: Self.cli.path) else { return }
            inFlight.insert(id)
            let cli = Self.cli
            Task.detached(priority: .utility) {
                let result = Self.show(id, cli: cli)
                await MainActor.run {
                    self.inFlight.remove(id)
                    self.fetchedAt[id] = Date()
                    if let result { self.info[id] = result } else if self.info[id] == nil { dlog("t3 thread \(id): not found") }
                }
            }
        }
    }

    /// The link that opens the thread in T3 Code: `t3code://threads/<environment>/<thread>`.
    func url(for id: String) -> URL? {
        if let web = info[id]?.link, web.host == "app.t3.codes", web.path.hasPrefix("/threads/") {
            var c = URLComponents(url: web, resolvingAgainstBaseURL: false)
            c?.scheme = "t3code"
            c?.host = "threads"
            c?.percentEncodedPath = String(web.absoluteString.split(separator: "/threads", maxSplits: 1).last ?? "")
            if let u = c?.url { return u }
        }
        guard let env = Self.environmentID,
              let encoded = id.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"))
        else { return nil }
        return URL(string: "t3code://threads/\(env)/\(encoded)")
    }

    func open(_ id: String) {
        guard let url = url(for: id) else { return }
        dlog("open thread \(url.absoluteString)")
        NSWorkspace.shared.open(url)
    }

    nonisolated private static func show(_ id: String, cli: URL) -> Info? {
        let p = Process()
        p.executableURL = cli
        p.arguments = ["thread", "show", id, "--json", "--messages", "0"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = json["thread"] as? [String: Any], let title = t["title"] as? String else { return nil }
        return Info(title: title, status: t["status"] as? String, link: (t["link"] as? String).flatMap(URL.init(string:)))
    }
}
