// Details behind each system reading, for the notch's detail view: per-core load, the memory
// breakdown, GPU counters, temperatures and fans, and the busiest processes.
//
// Sampled once a second, and only while that detail view is showing. Readers follow Stats
// (https://github.com/exelban/stats, MIT, see SystemStats.swift) where it has one: CPU
// Modules/CPU/readers.swift (LoadReader per core), RAM Modules/RAM/readers.swift, GPU
// Modules/GPU/reader.swift, Sensors Modules/Sensors/values.swift (keys) and SMC/smc.swift (fans).

import AppKit
import Darwin
import IOKit

// MARK: - Data

enum StatDetailInfo: Sendable {
    case cpu(CPUDetail, [ProcessUsage])
    case ram(RAMDetail, [ProcessUsage])
    case gpu(GPUDetail)
    case sensors(SensorDetail)
}

struct ProcessUsage: Identifiable, Equatable, Sendable {
    let pid: pid_t
    let name: String
    /// Share of one core (1 = a full core; can exceed 1 for multi-threaded work), like Activity Monitor.
    let cpu: Double
    /// Physical footprint in bytes (Activity Monitor's "Memory").
    let memory: Double
    var id: pid_t { pid }
}

struct CPUDetail: Sendable {
    var user: Double
    var system: Double
    /// Per logical core, 0…1. Efficiency cores come first on Apple silicon.
    var cores: [Double]
    var efficiencyCores: Int
    var loadAverage: [Double]
    var uptime: TimeInterval
    var processCount: Int

    var idle: Double { max(0, 1 - user - system) }
    /// Average load of the efficiency / performance cores (nil until per-core load is known).
    var efficiencyAverage: Double? { average(cores.prefix(efficiencyCores)) }
    var performanceAverage: Double? { average(cores.dropFirst(efficiencyCores)) }
    private func average(_ s: some Collection<Double>) -> Double? { s.isEmpty ? nil : s.reduce(0, +) / Double(s.count) }

    static func loadAverage() -> [Double] {
        var l = [Double](repeating: 0, count: 3)
        return getloadavg(&l, 3) == 3 ? l : []
    }
}

struct RAMDetail: Sendable {
    var total: Double, used: Double
    var app: Double, wired: Double, compressed: Double, cached: Double, free: Double
    /// 1 normal, 2 warning, 4 critical (kern.memorystatus_vm_pressure_level).
    var pressure: Int
    /// Share of memory the system considers available (kern.memorystatus_level).
    var available: Double?
    var swapUsed: Double, swapTotal: Double
    /// What the compressed memory holds once decompressed.
    var compressedHolds: Double
    /// Per second, since the previous sample (nil on the first).
    var swapInRate: Double?, swapOutRate: Double?, pageInRate: Double?, pageOutRate: Double?
}

struct GPUDetail: Sendable {
    var name: String?
    var cores: Int?
    var utilization: Double?
    var renderer: Double?
    var tiler: Double?
    var memoryInUse: Double?
    var memoryAllocated: Double?
    /// Times the GPU had to be reset since boot (recoveryCount).
    var resets: Int?
    var temperature: Double?
}

struct FanReading: Sendable, Equatable {
    var rpm: Double
    var min: Double?
    var max: Double?
    /// The speed it's asked to run at, and whether something (Tuck's helper) set it by hand.
    var target: Double?
    var manual: Bool
}

struct BatteryInfo: Sendable {
    var charge: Double          // 0…1
    var health: Double?         // full-charge capacity / design capacity
    var cycles: Int?
    var charging: Bool
    var onAdapter: Bool
    var fullyCharged: Bool
    var adapterWatts: Int?
    var minutesRemaining: Int?  // to empty, or to full while charging
}

struct SensorDetail: Sendable {
    var cpuHottest: Double?
    var cpuAverage: Double?
    var gpu: Double?
    var ssd: Double?
    var battery: Double?
    var airflow: Double?
    var palmRest: Double?
    var wifi: Double?
    var fans: [FanReading]
    /// Watts: the whole system, what comes in from the adapter, and into/out of the battery.
    var systemPower: Double?
    var adapterPower: Double?
    var batteryPower: Double?
    var batteryInfo: BatteryInfo?
}

/// What the detail view shows; observed by that view only.
@MainActor
final class StatDetailFeed: ObservableObject {
    @Published private(set) var kind: StatKind?
    @Published private(set) var history: [Double] = []
    @Published private(set) var info: StatDetailInfo?

    func reset(kind: StatKind?, history: [Double]) {
        self.kind = kind
        self.history = history
        info = nil
    }

    func update(history: [Double], info: StatDetailInfo) {
        self.history = history
        self.info = info
    }
}

// MARK: - Helpers

func sysctlInt32(_ name: String) -> Int32? {
    var v: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : nil
}

// MARK: - CPU per core (Stats: LoadReader, usagePerCore)

final class CoreLoadReader {
    static let efficiencyCoreCount = Int(sysctlInt32("hw.perflevel1.logicalcpu") ?? 0)
    private var previous: [integer_t] = []

    func read() -> [Double] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let now = Array(UnsafeBufferPointer(start: info, count: Int(infoCount)))
        defer { previous = now }
        guard previous.count == now.count else { return [] }
        let n = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { c in
            func delta(_ state: Int32) -> Double {
                let i = c * n + Int(state)
                return Double(UInt32(bitPattern: now[i]) &- UInt32(bitPattern: previous[i]))
            }
            let busy = delta(CPU_STATE_USER) + delta(CPU_STATE_SYSTEM) + delta(CPU_STATE_NICE)
            let total = busy + delta(CPU_STATE_IDLE)
            return total > 0 ? min(1, busy / total) : 0
        }
    }
}

// MARK: - Memory breakdown (Stats: RAM UsageReader; Activity Monitor's categories)

/// The memory breakdown plus swap and paging rates (differences between samples).
final class RAMDetailReader {
    private var previous: (time: UInt64, swapIns: UInt64, swapOuts: UInt64, pageIns: UInt64, pageOuts: UInt64)?

    func read() -> RAMDetail {
        var detail = RAMDetail.read()
        var vm = vm_statistics64()
        var count = UInt32(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        } == KERN_SUCCESS
        guard ok else { return detail }
        let page = Double(vm_kernel_page_size)
        detail.compressedHolds = Double(vm.total_uncompressed_pages_in_compressor) * page
        let now = (time: mach_absolute_time(), swapIns: vm.swapins, swapOuts: vm.swapouts, pageIns: vm.pageins, pageOuts: vm.pageouts)
        if let p = previous {
            var tb = mach_timebase_info()
            mach_timebase_info(&tb)
            let seconds = Double(now.time - p.time) * Double(tb.numer) / Double(tb.denom) / 1e9
            if seconds > 0.2 {
                func rate(_ a: UInt64, _ b: UInt64) -> Double { Double(a >= b ? a - b : 0) * page / seconds }
                detail.swapInRate = rate(now.swapIns, p.swapIns)
                detail.swapOutRate = rate(now.swapOuts, p.swapOuts)
                detail.pageInRate = rate(now.pageIns, p.pageIns)
                detail.pageOutRate = rate(now.pageOuts, p.pageOuts)
            }
        }
        previous = now
        return detail
    }
}

extension RAMDetail {
    static func read() -> RAMDetail {
        var basic = host_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<host_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &basic) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { host_info(mach_host_self(), HOST_BASIC_INFO, $0, &basicCount) }
        }
        var vm = vm_statistics64()
        var count = UInt32(MemoryLayout<vm_statistics64_data_t>.offset(of: \.swapped_count)! / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        let page = Double(vm_kernel_page_size)
        func pages(_ n: natural_t) -> Double { Double(n) * page }
        let used = (pages(vm.active_count) + pages(vm.inactive_count) + pages(vm.speculative_count) + pages(vm.wire_count)
                    + pages(vm.compressor_page_count) - pages(vm.purgeable_count) - pages(vm.external_page_count))
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        return RAMDetail(
            total: Double(basic.max_mem), used: max(0, used),
            app: max(0, pages(vm.internal_page_count) - pages(vm.purgeable_count)),
            wired: pages(vm.wire_count), compressed: pages(vm.compressor_page_count),
            cached: pages(vm.external_page_count) + pages(vm.purgeable_count),
            free: pages(vm.free_count),
            pressure: Int(sysctlInt32("kern.memorystatus_vm_pressure_level") ?? 1),
            available: sysctlInt32("kern.memorystatus_level").map { Double($0) / 100 },
            swapUsed: Double(swap.xsu_used), swapTotal: Double(swap.xsu_total),
            compressedHolds: 0)
    }
}

// MARK: - GPU (Stats: GPU reader, IOAccelerator PerformanceStatistics)

extension GPUDetail {
    /// The accelerators, found once (looking them up walks the IORegistry), with their fixed
    /// model name and core count.
    private final class Accelerators: @unchecked Sendable {
        struct Entry { let service: io_service_t; let name: String?; let cores: Int? }
        private(set) var entries: [Entry] = []

        func current() -> [Entry] {
            if entries.isEmpty { find() }
            return entries
        }

        /// Forget them (e.g. the driver went away), so the next read looks them up again.
        func reset() {
            entries.forEach { IOObjectRelease($0.service) }
            entries = []
        }

        private func find() {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOAcceleratorClassName), &iterator) == kIOReturnSuccess else { return }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                func property(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                entries.append(Entry(service: service, name: property("model") as? String, cores: property("gpu-core-count") as? Int))
            }
        }
    }
    private static let accelerators = Accelerators()

    /// One read of the busiest accelerator's statistics (see GPUReader: reading resets them).
    /// Only the "PerformanceStatistics" property is read: fetching all of the driver's properties
    /// cost ~20 ms a second.
    static func sample() -> GPUDetail? {
        var detail = GPUDetail()
        var best = -1 // like the tile (GPUReader): the busiest accelerator
        let entries = accelerators.current()
        var anyRead = false
        for entry in entries {
            guard let perf = IORegistryEntryCreateCFProperty(entry.service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any] else { continue }
            anyRead = true
            func percent(_ key: String) -> Double? { (perf[key] as? Int).map { Double(min(max($0, 0), 100)) / 100 } }
            let busy = (perf["Device Utilization %"] as? Int) ?? (perf["GPU Activity(%)"] as? Int) ?? 0
            guard busy > best else { continue }
            best = busy
            detail.name = entry.name
            detail.cores = entry.cores
            detail.utilization = percent("Device Utilization %") ?? percent("GPU Activity(%)")
            detail.renderer = percent("Renderer Utilization %")
            detail.tiler = percent("Tiler Utilization %")
            detail.memoryInUse = (perf["In use system memory"] as? Int).map(Double.init)
            detail.memoryAllocated = (perf["Alloc system memory"] as? Int).map(Double.init)
            detail.resets = perf["recoveryCount"] as? Int
        }
        if !anyRead { accelerators.reset() }
        return best >= 0 ? detail : nil
    }
}

// MARK: - Temperatures and fans (Stats: Sensors values.swift keys, SMC fans)

final class SensorReader {
    private let smc = SMC()
    private lazy var chip = TemperatureReader.chipName()
    private lazy var gpuKeys: [String] = {
        if chip.contains("m1") { return ["Tg05", "Tg0D", "Tg0L", "Tg0T"] }
        if chip.contains("m2") { return ["Tg0f", "Tg0j"] }
        if chip.contains("m3") { return ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"] }
        if chip.contains("m4") { return ["Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"] }
        return ["TG0P", "TG0D"] // Intel
    }()
    private lazy var fanCount = Int(smc.value("FNum") ?? 0)
    // Apple silicon SMC keys (Stats: Sensors values.swift). Missing keys just read as nil.
    private let ssdKeys = ["TH0x", "TH0a", "TH0b", "TH0c"]
    private let batteryKeys = ["TB0T", "TB1T", "TB2T"]
    private let airflowKeys = ["TaLP", "TaRF", "TaLT", "TaRT"]
    private let palmKeys = ["Ts0P", "Ts1P"]
    private let wifiKeys = ["TW0P"]

    /// Power in watts, or nil when the key is missing or implausible.
    private func watts(_ key: String) -> Double? {
        guard let v = smc.value(key), v.isFinite, v >= 0, v < 500 else { return nil }
        return v
    }

    private func temperatures(_ keys: [String]) -> [Double] {
        keys.compactMap { smc.value($0) }.filter { $0 > 0 && $0 < 130 }
    }

    func gpuTemperature() -> Double? { temperatures(gpuKeys).max() }

    /// The battery's report changes slowly and is a large IORegistry read: every 30 s.
    private var batteryCache: (info: BatteryInfo?, at: Date)?
    private func cachedBattery() -> BatteryInfo? {
        if let c = batteryCache, Date().timeIntervalSince(c.at) < 30 { return c.info }
        let info = Self.battery()
        batteryCache = (info, Date())
        return info
    }

    /// Each SMC key is a round trip to the SMC (~1 ms): the temperatures besides the CPU's change
    /// slowly and are read every 3 s; a fan's range never changes and is read once.
    private struct Slow { var gpu, ssd, battery, airflow, palmRest, wifi: Double? }
    private var slow: (value: Slow, at: Date)?
    private var fanRanges: [Int: (min: Double?, max: Double?)] = [:]

    /// - Parameter cpu: the CPU core temperatures just read for the tile (not read twice).
    func read(cpu: [Double]) -> SensorDetail {
        let fans = (0..<min(fanCount, 4)).map { i in
            let range = fanRanges[i] ?? (smc.value("F\(i)Mn"), smc.value("F\(i)Mx"))
            fanRanges[i] = range
            return FanReading(rpm: smc.value("F\(i)Ac") ?? 0, min: range.min, max: range.max,
                              target: smc.value("F\(i)Tg"),
                              manual: ((smc.value("F\(i)md") ?? smc.value("F\(i)Md")) ?? 0) > 0)
        }
        if slow == nil || Date().timeIntervalSince(slow!.at) >= 2.9 {
            slow = (Slow(gpu: gpuTemperature(), ssd: temperatures(ssdKeys).max(), battery: temperatures(batteryKeys).max(),
                         airflow: temperatures(airflowKeys).max(), palmRest: temperatures(palmKeys).max(),
                         wifi: temperatures(wifiKeys).max()), Date())
        }
        let t = slow!.value
        return SensorDetail(
            cpuHottest: cpu.max(), cpuAverage: cpu.isEmpty ? nil : cpu.reduce(0, +) / Double(cpu.count),
            gpu: t.gpu, ssd: t.ssd, battery: t.battery, airflow: t.airflow, palmRest: t.palmRest, wifi: t.wifi,
            fans: fans,
            systemPower: watts("PSTR"), adapterPower: watts("PDTR"), batteryPower: watts("PPBR"),
            batteryInfo: cachedBattery())
    }

    /// The battery's own report (IORegistry AppleSmartBattery), as System Information shows it.
    static func battery() -> BatteryInfo? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == kIOReturnSuccess,
              let d = props?.takeRetainedValue() as? [String: Any],
              (d["BatteryInstalled"] as? Bool) ?? true,
              let current = d["CurrentCapacity"] as? Int, let maxCap = d["MaxCapacity"] as? Int, maxCap > 0
        else { return nil }
        // Capacities sit at the top level on some Macs and inside BatteryData on others.
        let data = d["BatteryData"] as? [String: Any] ?? [:]
        func int(_ key: String) -> Int? { (d[key] as? Int) ?? (data[key] as? Int) }
        let design = int("DesignCapacity")
        let full = int("AppleRawMaxCapacity") ?? int("NominalChargeCapacity")
        let charging = d["IsCharging"] as? Bool ?? false
        let minutes = (charging ? d["AvgTimeToFull"] : d["AvgTimeToEmpty"]) as? Int
        return BatteryInfo(
            charge: Double(current) / Double(maxCap),
            health: design.flatMap { de in full.map { de > 0 ? min(1, Double($0) / Double(de)) : 0 } },
            cycles: d["CycleCount"] as? Int,
            charging: charging,
            onAdapter: d["ExternalConnected"] as? Bool ?? false,
            fullyCharged: d["FullyCharged"] as? Bool ?? false,
            adapterWatts: (d["AdapterDetails"] as? [String: Any])?["Watts"] as? Int,
            minutesRemaining: minutes.flatMap { $0 > 0 && $0 < 65535 ? $0 : nil })
    }
}

// MARK: - Processes (Activity Monitor's % CPU and Memory)

final class ProcessReader {
    enum Sort { case cpu, memory }

    private var previous: [pid_t: UInt64] = [:]
    private var previousTime: UInt64 = 0
    private var names: [pid_t: String] = [:]
    /// How many processes are running (all users), as of the last read.
    private(set) var lastCount = 0

    /// Walking every process costs ~25 ms: at most every 3 s (Activity Monitor: every 5 s).
    private var cache: (sort: Sort, rows: [ProcessUsage], at: UInt64)?
    private static let interval: UInt64 = {
        var tb = mach_timebase_info()
        mach_timebase_info(&tb)
        return 2_900_000_000 * UInt64(tb.denom) / UInt64(tb.numer)
    }()

    func read(top n: Int, by sort: Sort) -> [ProcessUsage] {
        if let c = cache, c.sort == sort, mach_absolute_time() - c.at < Self.interval { return c.rows }
        let rows = readNow(top: n, by: sort)
        cache = (sort, rows, mach_absolute_time())
        return rows
    }

    private func readNow(top n: Int, by sort: Sort) -> [ProcessUsage] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        lastCount = max(0, got)
        // rusage CPU times are in mach time units on Apple silicon, like mach_absolute_time.
        let now = mach_absolute_time()
        let wall = previousTime > 0 ? Double(now - previousTime) : 0
        var times: [pid_t: UInt64] = [:]
        var rows: [(pid: pid_t, cpu: Double, memory: Double)] = []
        for pid in pids.prefix(max(0, got)) where pid > 0 {
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { continue } // other users' processes (root) aren't readable
            let t = info.ri_user_time + info.ri_system_time
            times[pid] = t
            var cpu = 0.0
            if wall > 0, let p = previous[pid], t >= p { cpu = Double(t - p) / wall }
            rows.append((pid, cpu, Double(info.ri_phys_footprint)))
        }
        previous = times
        previousTime = now
        names = names.filter { times[$0.key] != nil }
        let top = rows.sorted { sort == .cpu ? $0.cpu > $1.cpu : $0.memory > $1.memory }.prefix(n)
        return top.map { ProcessUsage(pid: $0.pid, name: name(of: $0.pid), cpu: $0.cpu, memory: $0.memory) }
    }

    private func name(of pid: pid_t) -> String {
        if let n = names[pid] { return n }
        var n = NSRunningApplication(processIdentifier: pid)?.localizedName
        if n == nil {
            // The executable's file name: proc_name cuts names at 32 characters.
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
                let last = URL(fileURLWithPath: String(cString: path)).lastPathComponent
                // A program whose file was replaced while running (e.g. an update) reports "deleted".
                if last != "deleted", !last.hasSuffix("(deleted)") { n = last }
            }
            if n == nil {
                var buf = [CChar](repeating: 0, count: 256)
                if proc_name(pid, &buf, UInt32(buf.count)) > 0 { n = String(cString: buf) }
            }
        }
        let result = n ?? "pid \(pid)"
        names[pid] = result
        return result
    }
}
