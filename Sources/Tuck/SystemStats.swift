// System readings (CPU, RAM, GPU, CPU temperature), drawn natively in the notch instead of
// screen-capturing another app's menu bar icons.
//
// The readers are adapted from Stats (https://github.com/exelban/stats):
//   Modules/CPU/readers.swift, Modules/RAM/readers.swift, Modules/GPU/reader.swift,
//   Modules/Sensors/readers.swift + values.swift, SMC/smc.swift.
//
// MIT License — Copyright (c) 2019 Serhiy Mytrovtsiy
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software
// and associated documentation files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use, copy, modify, merge, publish,
// distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following conditions:
// The above copyright notice and this permission notice shall be included in all copies or
// substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
// BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
// DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import AppKit
import Combine
import IOKit

enum StatKind: String, CaseIterable, Sendable {
    case temperature, ram, gpu, cpu

    static let statsBundleID = "eu.exelban.Stats"

    /// Stats labels each status item with its module in AXHelp: "CPU: Mini", "Sensors: Mini", …
    init?(statsHelp help: String) {
        let module = help.split(separator: ":").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        switch module {
        case "cpu": self = .cpu
        case "ram": self = .ram
        case "gpu": self = .gpu
        case "sensors": self = .temperature
        default: return nil
        }
    }

    /// Identity of Tuck's own tile for this reading.
    var itemID: String { "tuck.stat.\(rawValue)" }
    init?(itemID: String) {
        guard itemID.hasPrefix("tuck.stat."), let k = StatKind(rawValue: String(itemID.dropFirst(10))) else { return nil }
        self = k
    }

    /// Full name, for captions and the detail view.
    var title: String {
        switch self {
        case .cpu: "CPU"
        case .ram: "Memory"
        case .gpu: "GPU"
        case .temperature: "Temperature"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .ram: "memorychip"
        case .gpu: "rectangle.3.group"
        case .temperature: "thermometer.medium"
        }
    }

    /// The label Stats' mini widget shows.
    var label: String {
        switch self {
        case .cpu: "CPU"
        case .ram: "RAM"
        case .gpu: "GPU"
        case .temperature: "Sensor"
        }
    }

    /// Formatted like Stats' mini widget: `Int(value.rounded(toPlaces: 2) * 100)` + suffix.
    func format(_ value: Double?) -> String {
        guard let value else { return "–" }
        switch self {
        case .temperature: return "\(Int(value.rounded()))°"
        default: return "\(Int((value * 100).rounded()))%"
        }
    }
}

/// A reading at a moment (seconds since the reference date).
struct StatPoint: Sendable, Equatable {
    let t: TimeInterval
    let v: Double
}

/// Samples the readings once a second while the notch is open. While it's closed, if "Record in
/// Background" is on (the default), every 2.5 s, and what the processes are doing every 15 s
/// (in between, only which processes started: a build that ends within 15 s is still named), so
/// the graphs and "Last 10 min" cover what happened while nobody was looking (~0.2% of one
/// core; with it off, nothing runs while closed). While a detail view is showing, that reading's
/// details (per core, per process, …) are sampled too.
@MainActor
final class SystemStats: ObservableObject {
    /// The tile values. Published only while open, and only when what a tile shows changes.
    @Published private(set) var values: [StatKind: Double] = [:]
    /// Observed by the detail view only, so its once-a-second updates redraw nothing else.
    let detail = StatDetailFeed()
    /// What processes were doing over the last 10 minutes.
    let activityLog = ActivityLog()
    /// The reading whose details are wanted (the open detail view), if any.
    var detailKind: StatKind? {
        didSet {
            guard detailKind != oldValue else { return }
            detail.reset(kind: detailKind, history: detailKind.map { history[$0] ?? [] } ?? [])
            if isOpen, detailKind != nil { sample(after: 0) }
        }
    }

    /// Keep sampling (slowly) while the notch is closed.
    var recordsInBackground: Bool {
        get { UserDefaults.standard.object(forKey: "tuck.stats.background") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "tuck.stats.background")
            if !newValue, !isOpen { forget() }
            schedule()
        }
    }

    /// The last 10 minutes of each reading.
    private var history: [StatKind: [StatPoint]] = [:]
    static let historyWindow = ActivityLog.window
    /// Seconds between samples while open / closed.
    static let openInterval: TimeInterval = 1
    static let backgroundInterval: TimeInterval = 2.5
    /// Seconds between process walks while a process list shows / otherwise.
    private static let processInterval: (shown: TimeInterval, background: TimeInterval) = (2.9, 14.5)

    private var timer: Timer?
    private var isOpen = false
    private let queue = DispatchQueue(label: "tuck.stats", qos: .utility)
    private let readers = Readers()

    init() { schedule() }

    func start() {
        guard !isOpen else { return }
        isOpen = true
        // CPU load is a difference between two samples: without a recent one (background
        // recording off), take one now and the first value 0.25 s later.
        let recent = history[.cpu]?.last.map { Date.timeIntervalSinceReferenceDate - $0.t < Self.backgroundInterval * 2 } ?? false
        if !recent { queue.async { [readers] in _ = readers.cpu.read() } }
        sample(after: recent ? 0 : 0.25)
        schedule()
    }

    func stop() {
        guard isOpen else { return }
        isOpen = false
        if !recordsInBackground { forget() }
        schedule()
    }

    /// Without background recording the graphs would join samples minutes apart: start afresh.
    private func forget() {
        history = [:]
        activityLog.clear()
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard isOpen || recordsInBackground else { return }
        let interval = isOpen ? Self.openInterval : Self.backgroundInterval
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return t.invalidate() }
                self.sample(after: 0)
            }
        }
        t.tolerance = isOpen ? 0.1 : 1
        timer = t
    }

    /// Debug (`render`): fills the detail feed for `kind` once, whether or not the notch is open.
    func refreshDetail(for kind: StatKind, then done: @escaping @MainActor () -> Void) {
        if detailKind != kind { detailKind = kind }
        queue.async { [weak self, readers] in
            let walk = readers.walkProcesses(every: 0)
            let info = readers.detail(for: kind)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now = Date.timeIntervalSinceReferenceDate
                    if let walk { self.activityLog.add(walk.activities, interval: walk.interval, at: now) }
                    self.detail.update(history: self.history[kind] ?? [], info: info,
                                       recent: self.activityLog.summary(now: now), span: self.activityLog.span(now: now))
                    done()
                }
            }
        }
    }

    private func sample(after delay: TimeInterval) {
        let kind = detailKind
        let open = isOpen
        let processesShown = open && (kind == .cpu || kind == .ram)
        queue.asyncAfter(deadline: .now() + delay) { [weak self, readers] in
            let new: [StatKind: Double] = [
                .cpu: readers.cpu.read(),
                .ram: readers.ram.read(),
                .gpu: readers.gpu.read(),
                // Each read asks the SMC for ~12 keys: while closed, every 10 s is plenty.
                .temperature: readers.temperature.read(every: open ? 1.9 : 9.5),
            ].compactMapValues { $0 }
            let walk = readers.walkProcesses(every: processesShown ? Self.processInterval.shown : Self.processInterval.background)
            if walk == nil { readers.processes.discover() } // name what ends before the next walk
            let info = open ? kind.map { readers.detail(for: $0) } : nil
            let now = Date.timeIntervalSinceReferenceDate
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for (k, v) in new {
                        var h = self.history[k] ?? []
                        h.append(StatPoint(t: now, v: v))
                        if let first = h.firstIndex(where: { now - $0.t <= Self.historyWindow }), first > 0 { h.removeFirst(first) }
                        self.history[k] = h
                    }
                    if let walk { self.activityLog.add(walk.activities, interval: walk.interval, at: now) }
                    guard self.isOpen else { return }
                    if let kind, kind == self.detailKind, let info {
                        let processes = kind == .cpu || kind == .ram
                        self.detail.update(history: self.history[kind] ?? [], info: info,
                                           recent: processes ? self.activityLog.summary(now: now) : nil,
                                           span: processes ? self.activityLog.span(now: now) : 0)
                    }
                    // Only when what's shown changes (52.3° → 52.4° reads the same): each change redraws.
                    func shown(_ v: [StatKind: Double]) -> [StatKind: String] { Dictionary(uniqueKeysWithValues: StatKind.allCases.map { ($0, $0.format(v[$0])) }) }
                    guard shown(new) != shown(self.values) else { return }
                    self.values = new
                }
            }
        }
    }

    /// Readers run on `queue` only.
    private final class Readers: @unchecked Sendable {
        let cpu = CPUReader()
        let ram = RAMReader()
        let gpu = GPUReader()
        let temperature = TemperatureReader()
        lazy var cores = CoreLoadReader()
        let processes = ProcessSampler()
        lazy var grouper = ActivityGrouper(sampler: processes)
        lazy var sensors = SensorReader()
        lazy var memory = RAMDetailReader()
        private var lastWalk: UInt64 = 0
        private var lastActivities: [Activity] = []

        /// Walks the processes if the last walk is older than `seconds` (~10 ms).
        func walkProcesses(every seconds: TimeInterval) -> (activities: [Activity], interval: TimeInterval)? {
            let now = mach_absolute_time()
            guard lastWalk == 0 || ProcessSampler.seconds(now - lastWalk) >= seconds else { return nil }
            lastWalk = now
            // Other users' processes (one `ps`, ~20 ms) every walk while a list shows, else every 30 s.
            processes.privilegedEvery = seconds < 5 ? 0 : 30
            processes.sample()
            lastActivities = grouper.activities()
            return processes.interval > 0 ? (lastActivities, processes.interval) : nil
        }

        func report(by sort: ProcessReport.Sort) -> ProcessReport {
            let rows = processes.rows.values
            let top = (sort == .cpu ? rows.sorted { $0.cpu > $1.cpu } : rows.sorted { $0.memory > $1.memory }).prefix(15)
            return ProcessReport(
                top: top.map { ProcessUsage(pid: $0.pid, name: grouper.displayName($0.pid, $0), cpu: $0.cpu, memory: $0.memory) },
                activities: sort == .cpu ? lastActivities.sorted { $0.cpu > $1.cpu } : lastActivities.sorted { $0.memory > $1.memory })
        }

        func detail(for kind: StatKind) -> StatDetailInfo {
            switch kind {
            case .cpu:
                return .cpu(CPUDetail(user: cpu.lastUser, system: cpu.lastSystem, cores: cores.read(),
                                      efficiencyCores: CoreLoadReader.efficiencyCoreCount, loadAverage: CPUDetail.loadAverage(),
                                      uptime: ProcessInfo.processInfo.systemUptime, processCount: processes.processCount),
                            report(by: .cpu))
            case .ram:
                return .ram(memory.read(), report(by: .memory))
            case .gpu:
                var d = gpu.lastSample ?? GPUDetail()
                d.temperature = sensors.gpuTemperature()
                return .gpu(d)
            case .temperature:
                return .sensors(sensors.read(cpu: temperature.lastValues))
            }
        }
    }
}

// MARK: - CPU (Stats: Modules/CPU/readers.swift, LoadReader)

/// Total usage = system + user ticks over all ticks since the previous read.
final class CPUReader {
    private var previous: host_cpu_load_info?
    /// The split of the last reading.
    private(set) var lastUser: Double = 0
    private(set) var lastSystem: Double = 0

    func read() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        defer { previous = info }
        guard let prev = previous else { return nil }
        let user = Double(info.cpu_ticks.0 &- prev.cpu_ticks.0)
        let system = Double(info.cpu_ticks.1 &- prev.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- prev.cpu_ticks.2)
        let nice = Double(info.cpu_ticks.3 &- prev.cpu_ticks.3)
        let total = user + system + idle + nice
        guard total > 0 else { return nil }
        lastUser = (user + nice) / total
        lastSystem = system / total
        return min(1, (system + user) / total)
    }
}

// MARK: - RAM (Stats: Modules/RAM/readers.swift, UsageReader)

/// used = active + inactive + speculative + wired + compressed − purgeable − external; usage = used / total.
final class RAMReader {
    private lazy var total: Double = {
        var info = host_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_info(mach_host_self(), HOST_BASIC_INFO, $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.max_mem) : 0
    }()

    func read() -> Double? {
        guard total > 0 else { return nil }
        var stats = vm_statistics64()
        var count = UInt32(MemoryLayout<vm_statistics64_data_t>.offset(of: \.swapped_count)! / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        let used = (Double(stats.active_count) + Double(stats.inactive_count) + Double(stats.speculative_count)
                    + Double(stats.wire_count) + Double(stats.compressor_page_count)
                    - Double(stats.purgeable_count) - Double(stats.external_page_count)) * page
        return min(1, max(0, used / total))
    }
}

// MARK: - GPU (Stats: Modules/GPU/reader.swift)

/// The accelerator's own "Device Utilization %" (or "GPU Activity(%)") performance statistic.
/// The driver reports use since the previous read, so this is the only reader: the detail view
/// reuses the same sample (`lastSample`) instead of reading again a moment later (which sees ~0).
final class GPUReader {
    private(set) var lastSample: GPUDetail?

    func read() -> Double? {
        lastSample = GPUDetail.sample()
        return lastSample?.utilization
    }
}

// MARK: - CPU temperature (Stats: Sensors "Hottest CPU" + SMC/smc.swift)

/// The hottest of the CPU core temperature sensors the SMC reports for this chip generation.
final class TemperatureReader {
    private let smc = SMC()
    private lazy var keys: [String] = Self.cpuKeys(for: Self.chipName())

    /// The core temperatures of the last read (the Temperature view reuses them).
    private(set) var lastValues: [Double] = []

    private var lastRead: UInt64 = 0

    /// Every `seconds` (each key is a ~1 ms round trip to the SMC, and temperatures change
    /// slowly); in between, the last reading.
    func read(every seconds: TimeInterval = 1.9) -> Double? {
        let now = mach_absolute_time()
        if lastRead == 0 || ProcessSampler.seconds(now - lastRead) >= seconds {
            lastValues = keys.compactMap { smc.value($0) }.filter { $0 > 0 && $0 < 130 }
            lastRead = now
        }
        return lastValues.max()
    }

    static func chipName() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var chars = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &chars, &size, nil, 0)
        return String(cString: chars).lowercased()
    }

    /// Stats' `average: true` CPU temperature keys per Apple silicon generation (values.swift).
    static func cpuKeys(for chip: String) -> [String] {
        if chip.contains("m1") { return ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"] }
        if chip.contains("m2") { return ["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"] }
        if chip.contains("m3") { return ["Te05", "Te0L", "Te0P", "Te0S", "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E", "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"] }
        if chip.contains("m4") { return ["Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"] }
        if chip.contains("m5") { return ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"] }
        if chip.contains("m6") { return ["Tp0j", "Tp0g", "Tp09", "Tp07", "Tp0m", "Tp0L", "Tp0I", "Tp0d", "Tp0E", "Tp0G", "Tp0b", "Tp05", "Te07", "Te08", "Te09", "Te0c", "Te0h", "Te0i"] }
        if chip.contains("a18") { return ["Te05", "Te0S", "Tp05", "Tp0D"] }
        return ["TC0P", "TC0D", "TCAD", "TCAC", "TCBC"] // Intel
    }
}

/// Minimal read-only AppleSMC client (Stats: SMC/smc.swift).
final class SMC {
    private struct KeyData {
        struct Vers { var major: CUnsignedChar = 0, minor: CUnsignedChar = 0, build: CUnsignedChar = 0, reserved: CUnsignedChar = 0, release: CUnsignedShort = 0 }
        struct PLimit { var version: UInt16 = 0, length: UInt16 = 0, cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0 }
        struct KeyInfo { var dataSize: IOByteCount32 = 0, dataType: UInt32 = 0, dataAttributes: UInt8 = 0 }
        var key: UInt32 = 0
        var vers = Vers()
        var pLimitData = PLimit()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
            = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private var conn: io_connect_t = 0
    private var infoCache: [UInt32: KeyData.KeyInfo] = [:]
    /// Keys this Mac doesn't have (the key lists cover several chips): not asked again.
    private var missing: Set<UInt32> = []

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        IOServiceOpen(service, mach_task_self_, 0, &conn)
        IOObjectRelease(service)
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private func call(_ input: inout KeyData, _ output: inout KeyData) -> kern_return_t {
        var size = MemoryLayout<KeyData>.stride
        return IOConnectCallStructMethod(conn, 2 /* kernelIndex */, &input, MemoryLayout<KeyData>.stride, &output, &size)
    }

    /// A key's value as a number (temperature keys are `flt ` on Apple silicon, `sp78` on Intel).
    func value(_ key: String) -> Double? {
        guard conn != 0, key.utf8.count == 4 else { return nil }
        var input = KeyData(), output = KeyData()
        input.key = Self.fourCC(key)
        let info: KeyData.KeyInfo
        if let cached = infoCache[input.key] {
            info = cached
        } else {
            guard !missing.contains(input.key) else { return nil }
            input.data8 = 9 // readKeyInfo
            let status = call(&input, &output)
            guard status == kIOReturnSuccess, output.result == 0, output.keyInfo.dataSize > 0 else {
                if status == kIOReturnSuccess { missing.insert(input.key) } // the SMC said no such key
                return nil
            }
            info = output.keyInfo
            infoCache[input.key] = info
        }
        input.keyInfo.dataSize = info.dataSize
        input.data8 = 5 // readBytes
        output = KeyData()
        guard call(&input, &output) == kIOReturnSuccess, output.result == 0 else { return nil }
        let b = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(info.dataSize))) }
        guard b.contains(where: { $0 != 0 }) else { return nil }
        switch info.dataType {
        case Self.fourCC("flt "):
            guard b.count >= 4 else { return nil }
            return Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case Self.fourCC("sp78"):
            guard b.count >= 2 else { return nil }
            return Double(Int(b[0]) * 256 + Int(b[1])) / 256
        case Self.fourCC("ui8 "): return Double(b[0])
        default: return nil
        }
    }
}
