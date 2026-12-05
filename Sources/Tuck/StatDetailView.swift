import SwiftUI

/// The detail view behind a system reading: shown in the notch in place of the grid when its
/// tile is clicked. Observes only the detail feed, which updates once a second.
struct StatDetailView: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var feed: StatDetailFeed
    @ObservedObject var fans: FanControl
    let kind: StatKind
    /// The graph's span: 1 or 10 minutes (click it to switch).
    @AppStorage("tuck.stats.graphMinutes") private var graphMinutes = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            topRow
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    NotchButton(id: "stat-graph", model: model, action: { graphMinutes = graphMinutes == 1 ? 10 : 1 }) { _ in
                        Sparkline(points: feed.history, kind: kind, window: TimeInterval(graphMinutes) * 60)
                    }
                    .frame(height: 50)
                    .help("Click for the last \(graphMinutes == 1 ? "10 minutes" : "minute")")
                    leftDetails
                }
                .frame(minWidth: 0, maxWidth: 300, alignment: .leading)
                rightDetails
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { fans.refreshState() }
        // Takes the panel's width at every moment while it grows (laid out, never clipped).
        .frame(maxWidth: NotchModel.detailContent.width, maxHeight: NotchModel.detailContent.height, alignment: .topLeading)
        .clipped()
    }

    // MARK: Top row

    private var topRow: some View {
        HStack(spacing: 8) {
            NotchButton(id: "stat-back", model: model, action: { [model] in
                withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { model.statDetail = nil }
            }) { hover in
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(hover ? 0.95 : 0.6))
                    .frame(width: 24, height: 22)
                    .background(Circle().fill(.white.opacity(hover ? 0.14 : 0.06)))
            }
            Image(systemName: kind.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(kind.tint)
            Text(kind.title)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
            Text(kind.format(feed.history.last?.v))
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(kind.tint)
            Spacer(minLength: 8)
            NotchButton(id: "stat-am", model: model, action: model.onOpenActivityMonitor) { hover in
                Label("Activity Monitor", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(hover ? 0.95 : 0.65))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill(.white.opacity(hover ? 0.14 : 0.06)))
            }
        }
        .frame(height: 24)
    }

    // MARK: Per kind

    @ViewBuilder private var leftDetails: some View {
        switch feed.info {
        case .cpu(let d, _):
            CoreBars(cores: d.cores, efficiency: d.efficiencyCores, tint: kind.tint)
                .frame(height: 38)
            Facts(rows: [
                ("User", pct(d.user)), ("System", pct(d.system)),
                ("Idle", pct(d.idle)), ("Processes", "\(d.processCount)"),
                ("E cores", d.efficiencyAverage.map(pct)), ("P cores", d.performanceAverage.map(pct)),
                ("Load", d.loadAverage.map { String(format: "%.2f", $0) }.joined(separator: " ")),
                ("Uptime", uptime(d.uptime)),
            ])
        case .ram(let d, _):
            MemoryBar(detail: d)
                .frame(height: 8)
            Facts(rows: [
                ("App", bytes(d.app)), ("Wired", bytes(d.wired)),
                ("Compressed", bytes(d.compressed)), ("Cached", bytes(d.cached)),
            ], swatches: [.blue, .orange, .purple, .gray])
            Facts(rows: [
                ("Free", bytes(d.free)),
                ("Holds", d.compressedHolds > 0 ? "\(bytes(d.compressedHolds)) packed" : nil),
                ("Swap", d.swapTotal > 0 ? "\(bytes(d.swapUsed)) of \(bytes(d.swapTotal))" : "none"),
                ("Swap in/out", pair(d.swapInRate, d.swapOutRate)),
                ("Page in/out", pair(d.pageInRate, d.pageOutRate)),
            ])
        case .gpu(let d):
            Facts(rows: [
                ("Model", d.name),
                ("Cores", d.cores.map(String.init)),
                ("In use", d.memoryInUse.map(bytes)),
                ("Allocated", d.memoryAllocated.map(bytes)),
                ("Temperature", d.temperature.map(degrees)),
                ("Resets", d.resets.map(String.init)),
            ])
        case .sensors(let d):
            Facts(rows: [
                ("CPU hottest", d.cpuHottest.map(degrees)), ("CPU average", d.cpuAverage.map(degrees)),
                ("GPU", d.gpu.map(degrees)), ("SSD", d.ssd.map(degrees)),
                ("Battery", d.battery.map(degrees)), ("Airflow", d.airflow.map(degrees)),
                ("Palm rest", d.palmRest.map(degrees)), ("Wi‑Fi", d.wifi.map(degrees)),
            ])
            if d.systemPower != nil || d.adapterPower != nil {
                SectionTitle("Power")
                Facts(rows: [("System", d.systemPower.map(watts)), ("Adapter", d.adapterPower.map(watts)),
                             ("Battery", d.batteryPower.map(watts))], columns: 3)
            }
        case nil:
            Text("Reading…").font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
        }
    }

    @ViewBuilder private var rightDetails: some View {
        switch feed.info {
        case .cpu(_, let report):
            ActivityPanel(model: model, threads: model.threads, report: report, recent: feed.recent, span: feed.recentSpan, sort: .cpu)
        case .ram(let d, let report):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    PressurePill(level: d.pressure)
                    Text("\(bytes(d.used)) of \(bytes(d.total))" + (d.available.map { " · \(pct($0)) available" } ?? ""))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
                ActivityPanel(model: model, threads: model.threads, report: report, recent: feed.recent, span: feed.recentSpan, sort: .memory)
            }
        case .gpu(let d):
            VStack(alignment: .leading, spacing: 9) {
                Meter(label: "Utilization", value: d.utilization, tint: kind.tint)
                Meter(label: "Renderer", value: d.renderer, tint: kind.tint)
                Meter(label: "Tiler", value: d.tiler, tint: kind.tint)
                if let used = d.memoryInUse, let alloc = d.memoryAllocated, alloc > 0 {
                    Meter(label: "Memory in use", value: used / alloc, text: "\(bytes(used)) of \(bytes(alloc))", tint: kind.tint)
                }
            }
            .padding(.top, 4)
        case .sensors(let d):
            NotchScrollList(model: model, spacing: 6) {
                if !d.fans.isEmpty {
                    HStack {
                        SectionTitle("Fans")
                        Spacer()
                        fanControlState
                    }
                    ForEach(Array(d.fans.enumerated()), id: \.offset) { i, fan in
                        fanRow(i, fan, count: d.fans.count)
                    }
                    if let e = fans.error {
                        Text(e).font(.system(size: 9.5)).foregroundStyle(Color(IconColor.orange.nsColor)).lineLimit(1)
                    }
                }
                if let b = d.batteryInfo {
                    SectionTitle("Battery")
                    Meter(label: batteryState(b), value: b.charge, text: pct(b.charge), tint: Color(IconColor.green.nsColor))
                    Facts(rows: [("Health", b.health.map(pct)), ("Cycles", b.cycles.map(String.init)),
                                 ("Charger", b.adapterWatts.map { "\($0) W" })], columns: 3)
                }
            }
        case nil:
            EmptyView()
        }
    }

    // MARK: Fans

    /// Enable / approve, or nothing once fan control is on.
    @ViewBuilder private var fanControlState: some View {
        switch fans.state {
        case .off:
            NotchButton(id: "fan-enable", model: model, action: { [fans] in fans.enable() }) { hover in
                Text("Enable fan control")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(.white.opacity(hover ? 0.18 : 0.08)))
                    .foregroundStyle(.white.opacity(0.9))
            }
        case .installing:
            Text("Waiting for your password…")
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.55))
        case .outdated:
            NotchButton(id: "fan-update", model: model, action: { [fans] in fans.enable() }) { hover in
                Text("Update fan helper")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(Color(IconColor.orange.nsColor).opacity(hover ? 0.35 : 0.2)))
                    .foregroundStyle(Color(IconColor.orange.nsColor))
            }
        case .ready:
            EmptyView()
        }
    }

    @ViewBuilder private func fanRow(_ i: Int, _ fan: FanReading, count: Int) -> some View {
        let lo = fan.min ?? 0, hi = fan.max ?? max(fan.rpm, 1)
        let isManual = fans.manual[i] != nil || fan.manual
        let shown = Double(fans.dragging[i] ?? fans.manual[i] ?? Int(isManual ? (fan.target ?? fan.rpm) : fan.rpm))
        let name = count > 1 ? "Fan \(i + 1)" : "Fan"
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(name).foregroundStyle(.white.opacity(0.5))
                Text(fan.rpm > 0 ? "\(Int(fan.rpm)) rpm" : "Off").foregroundStyle(.white.opacity(0.9))
                if isManual, let t = fans.dragging[i] ?? fans.manual[i] ?? fan.target.map(Int.init) {
                    Text("→ \(t)").foregroundStyle(kind.tint)
                }
                Spacer(minLength: 4)
                if fans.state == .ready {
                    if fans.busy.contains(i) { ProgressView().controlSize(.mini) }
                    fanButton("Auto", id: "fan-\(i)-auto", on: !isManual) { [fans] in fans.setAutomatic(fan: i) }
                    fanButton("Max", id: "fan-\(i)-max", on: isManual && Int(shown) >= Int(hi) - 1) { [fans] in fans.setSpeed(fan: i, rpm: Int(hi)) }
                }
            }
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            if fans.state == .ready {
                NotchSlider(id: "fan-\(i)-slider", model: model,
                            value: hi > lo ? (shown - lo) / (hi - lo) : 0, tint: kind.tint, dimmed: !isManual) { [fans] f, final in
                    let rpm = Int((lo + f * (hi - lo)) / 50) * 50
                    if final { fans.setSpeed(fan: i, rpm: rpm) } else { fans.preview(fan: i, rpm: rpm) }
                }
            } else {
                Meter(label: "", value: hi > 0 ? fan.rpm / hi : nil, text: "", tint: kind.tint)
            }
        }
    }

    private func fanButton(_ title: String, id: String, on: Bool, action: @escaping () -> Void) -> some View {
        NotchButton(id: id, model: model, action: action) { hover in
            Text(title)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .padding(.horizontal, 6).padding(.vertical, 1.5)
                .background(Capsule().fill(on ? kind.tint.opacity(0.35) : .white.opacity(hover ? 0.16 : 0.07)))
                .foregroundStyle(.white.opacity(on ? 1 : 0.75))
        }
    }

    // MARK: Formatting

    private func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    private func watts(_ v: Double) -> String { String(format: v < 10 ? "%.1f W" : "%.0f W", v) }
    /// "in / out" per second, or nil before the second sample.
    private func pair(_ a: Double?, _ b: Double?) -> String? {
        guard let a, let b else { return nil }
        return "\(rate(a)) / \(rate(b))"
    }
    private func rate(_ v: Double) -> String {
        v < 1_048_576 ? (v < 1024 ? "0" : String(format: "%.0f KB/s", v / 1024)) : String(format: "%.1f MB/s", v / 1_048_576)
    }
    private func range(_ f: FanReading) -> String {
        guard let lo = f.min, let hi = f.max, hi > 0 else { return "" }
        return " · \(Int(lo))–\(Int(hi))"
    }
    private func batteryState(_ b: BatteryInfo) -> String {
        let time = b.minutesRemaining.map { " · \($0 / 60):\(String(format: "%02d", $0 % 60))" } ?? ""
        if b.charging { return "Charging" + time }
        if b.onAdapter { return b.fullyCharged ? "Charged, on adapter" : "On adapter, not charging" }
        return "On battery" + time
    }
    private func degrees(_ v: Double) -> String { "\(Int(v.rounded()))°" }
    private func bytes(_ v: Double) -> String {
        let gb = v / 1_073_741_824
        return gb >= 1 ? String(format: gb >= 10 ? "%.0f GB" : "%.1f GB", gb) : String(format: "%.0f MB", v / 1_048_576)
    }
    private func uptime(_ t: TimeInterval) -> String {
        let m = Int(t) / 60, h = m / 60, d = h / 24
        return d > 0 ? "\(d)d \(h % 24)h" : h > 0 ? "\(h)h \(m % 60)m" : "\(m)m"
    }
}

extension StatKind {
    /// Apple's dark-mode system tones (see IconColor).
    var tint: Color {
        switch self {
        case .cpu: Color(IconColor.blue.nsColor)
        case .ram: Color(IconColor.green.nsColor)
        case .gpu: Color(IconColor.purple.nsColor)
        case .temperature: Color(IconColor.orange.nsColor)
        }
    }
}

// MARK: - Pieces

/// A reading over the last `window` seconds, placed by time. Percentages on a fixed 0–100
/// scale; temperatures scaled to their own range. Where nothing was recorded (background
/// recording off, the Mac asleep) the line breaks.
private struct Sparkline: View {
    let points: [StatPoint]
    let kind: StatKind
    let window: TimeInterval

    var body: some View {
        GeometryReader { geo in
            let shown = points.filter { (points.last?.t ?? 0) - $0.t <= window }
            let (lo, hi) = range(shown)
            let end = points.last?.t ?? 0
            let segments = Self.segments(shown).map { seg in
                seg.map { p in
                    CGPoint(x: geo.size.width * CGFloat(1 - (end - p.t) / window),
                            y: geo.size.height * (1 - CGFloat((min(max(p.v, lo), hi) - lo) / max(hi - lo, 0.0001))))
                }
            }
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.04))
                ForEach(Array(segments.enumerated()), id: \.offset) { _, pts in
                    if pts.count > 1 {
                        Path { p in
                            p.move(to: CGPoint(x: pts[0].x, y: geo.size.height))
                            pts.forEach { p.addLine(to: $0) }
                            p.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: geo.size.height))
                            p.closeSubpath()
                        }
                        .fill(LinearGradient(colors: [kind.tint.opacity(0.35), kind.tint.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                        Path { p in p.addLines(pts) }
                            .stroke(kind.tint, style: StrokeStyle(lineWidth: window > 120 ? 1.2 : 1.5, lineCap: .round, lineJoin: .round))
                    }
                }
                Text(window >= 120 ? "\(Int(window / 60)) min" : "\(Int(window)) s")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.3))
                    .padding(5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    /// Runs of points without a gap longer than the background interval allows.
    private static func segments(_ points: [StatPoint]) -> [[StatPoint]] {
        var out: [[StatPoint]] = []
        var cur: [StatPoint] = []
        for p in points {
            if let last = cur.last, p.t - last.t > SystemStats.backgroundInterval * 3 + 1 {
                out.append(cur)
                cur = []
            }
            cur.append(p)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private func range(_ shown: [StatPoint]) -> (Double, Double) {
        guard kind == .temperature, let lo = shown.map(\.v).min(), let hi = shown.map(\.v).max() else { return (0, 1) }
        return (max(0, lo - 5), hi + 5)
    }
}

/// One bar per core; efficiency cores dimmer.
private struct CoreBars: View {
    let cores: [Double]
    let efficiency: Int
    let tint: Color

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            if cores.isEmpty {
                Text("Per-core load in a moment…").font(.system(size: 10)).foregroundStyle(.white.opacity(0.35))
            }
            ForEach(Array(cores.enumerated()), id: \.offset) { i, load in
                VStack(spacing: 2) {
                    GeometryReader { g in
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.07))
                            RoundedRectangle(cornerRadius: 2).fill(tint.opacity(i < efficiency ? 0.55 : 1))
                                .frame(height: max(2, g.size.height * load))
                        }
                    }
                    Text(i < efficiency ? "E" : "P")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
        }
    }
}

/// Label / value rows in columns. Rows without a value (not reported on this Mac) are left out.
private struct Facts: View {
    let rows: [(String, String?)]
    var swatches: [Color] = []
    var columns = 2

    var body: some View {
        let shown = rows.enumerated().compactMap { i, r in r.1.map { (i, r.0, $0) } }
        let cols = Array(repeating: GridItem(.flexible(), alignment: .leading), count: columns)
        LazyVGrid(columns: cols, alignment: .leading, spacing: 5) {
            ForEach(shown, id: \.0) { i, label, value in
                HStack(spacing: 5) {
                    if i < swatches.count {
                        Circle().fill(swatches[i]).frame(width: 6, height: 6)
                    }
                    Text(label).foregroundStyle(.white.opacity(0.45))
                    Text(value).foregroundStyle(.white.opacity(0.9)).lineLimit(1).truncationMode(.tail)
                }
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
        }
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.35))
    }
}

/// App / wired / compressed / cached, as shares of all memory.
private struct MemoryBar: View {
    let detail: RAMDetail

    var body: some View {
        GeometryReader { g in
            let parts: [(Double, Color)] = [(detail.app, .blue), (detail.wired, .orange), (detail.compressed, .purple), (detail.cached, .gray)]
            HStack(spacing: 1) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Rectangle().fill(part.1).frame(width: max(0, g.size.width * CGFloat(part.0 / max(detail.total, 1)) - 1))
                }
                Spacer(minLength: 0)
            }
            .background(.white.opacity(0.07))
            .clipShape(Capsule())
        }
    }
}

private struct PressurePill: View {
    let level: Int
    var body: some View {
        let (text, color): (String, Color) = level >= 4 ? ("Critical", .red) : level >= 2 ? ("Warning", .yellow) : ("Pressure normal", .green)
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
    }
}

/// A labelled horizontal meter.
private struct Meter: View {
    let label: String
    let value: Double?
    var text: String? = nil
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !label.isEmpty || text?.isEmpty == false || text == nil {
                HStack {
                    Text(label).foregroundStyle(.white.opacity(0.5))
                    Spacer()
                    Text(text ?? value.map { "\(Int(($0 * 100).rounded()))%" } ?? "–").foregroundStyle(.white.opacity(0.9))
                }
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.07))
                    Capsule().fill(tint).frame(width: max(0, g.size.width * CGFloat(min(max(value ?? 0, 0), 1))))
                }
            }
            .frame(height: 4)
        }
    }
}

/// The busiest processes. As in Stats: click a row to select it — it stays where it is while
/// the others keep updating — and its icon turns into ×, which force-quits it (SIGKILL).
/// Click the row again to let it go.
struct ProcessList: View {
    @ObservedObject var model: NotchModel
    let title: String
    let processes: [ProcessUsage]
    let value: (ProcessUsage) -> String
    @State private var locked: (row: ProcessUsage, index: Int)?
    /// Killed here: hidden at once, although the reader's last list (cached ~3 s) still has them.
    @State private var killed: Set<pid_t> = []

    /// The list as shown: a selected process keeps its row (with its newest numbers while it runs).
    private var rows: [ProcessUsage] {
        var rows = processes.filter { !killed.contains($0.pid) }
        guard let (row, index) = locked else { return rows }
        let current = rows.first { $0.pid == row.pid } ?? row
        rows.removeAll { $0.pid == row.pid }
        rows.insert(current, at: min(index, rows.count))
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !title.isEmpty {
                Text(title.uppercased())
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.35))
            }
            if processes.isEmpty {
                Text("Measuring…").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.35))
            }
            ForEach(Array(rows.enumerated()), id: \.element.pid) { index, p in
                row(p, index: index)
            }
        }
        .onChange(of: processes) {
            // Forget what's gone: a killed pid once the reader stops listing it.
            killed = killed.filter { pid in processes.contains { $0.pid == pid } }
        }
    }

    private func row(_ p: ProcessUsage, index: Int) -> some View {
        let isLocked = locked?.row.pid == p.pid
        return NotchButton(id: "proc-\(p.pid)", model: model, action: {
            locked = isLocked ? nil : (p, index)
        }) { hover in
            HStack(spacing: 6) {
                if isLocked {
                    NotchButton(id: "kill-\(p.pid)", model: model, action: { kill(p) }) { hoverX in
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white.opacity(hoverX ? 1 : 0.8))
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(Color.red.opacity(hoverX ? 0.85 : 0.55)))
                    }
                    .help("Force quit \(p.name)")
                } else {
                    ProcessIcon(pid: p.pid)
                }
                Text(p.name).foregroundStyle(.white.opacity(0.85)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Text(value(p)).foregroundStyle(.white.opacity(0.6))
            }
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .frame(height: 17)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(.white.opacity(isLocked ? 0.12 : hover ? 0.06 : 0)))
            .padding(.horizontal, -4)
        }
    }

    private func kill(_ p: ProcessUsage) {
        guard ProcessKiller.kill(p.pid) else { return }
        killed.insert(p.pid)
        locked = nil
    }
}

/// Force-quits a process the way Stats does (`kill -9`), through the syscall rather than a shell.
/// Only the user's own processes are listed, so these are the ones it can end.
enum ProcessKiller {
    /// Processes whose end takes more than themselves with them: Tuck, and loginwindow (logs you out).
    private static func isProtected(_ pid: pid_t) -> Bool {
        if pid <= 1 || pid == ProcessInfo.processInfo.processIdentifier { return true }
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return String(cString: buf) == "loginwindow"
    }

    @discardableResult
    static func kill(_ pid: pid_t) -> Bool {
        guard !isProtected(pid) else { dlog("kill \(pid): protected"); return false }
        let ok = Darwin.kill(pid, SIGKILL) == 0 || errno == ESRCH // already gone counts
        dlog("kill \(pid): \(ok ? "ok" : String(cString: strerror(errno)))")
        return ok
    }
}

struct ProcessIcon: View {
    let pid: pid_t
    @MainActor private static var cache: [pid_t: NSImage?] = [:]

    var body: some View {
        if let icon = Self.icon(pid) {
            Image(nsImage: icon).resizable().frame(width: 14, height: 14)
        } else {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.35))
                .frame(width: 14, height: 14)
        }
    }

    @MainActor private static func icon(_ pid: pid_t) -> NSImage? {
        if let cached = cache[pid] { return cached }
        let icon = NSRunningApplication(processIdentifier: pid)?.icon
        if cache.count > 200 { cache.removeAll() }
        cache[pid] = icon
        return icon
    }
}

/// A slider driven by NotchWindowController's pointer handling (the panel never takes key focus):
/// it reports its frame, and the controller turns press / drag / release into `onChange`.
private struct NotchSlider: View {
    let id: String
    @ObservedObject var model: NotchModel
    let value: Double
    let tint: Color
    var dimmed = false
    let onChange: (Double, Bool) -> Void
    @Environment(\.notchClip) private var clip

    var body: some View {
        GeometryReader { g in
            let v = min(max(value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08)).frame(height: 4)
                Capsule().fill(tint.opacity(dimmed ? 0.45 : 1)).frame(width: max(4, g.size.width * v), height: 4)
                Circle().fill(.white.opacity(dimmed ? 0.6 : 1)).frame(width: 11, height: 11)
                    .offset(x: (g.size.width - 11) * v)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 13)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self, of: { [clip] in $0.frame(in: .global).visible(in: clip) }) { frame in
            model.sliders[id] = frame.isNull ? nil : NotchModel.Slider(frame: frame, onChange: onChange)
        }
        .onDisappear { model.sliders[id] = nil }
    }
}

