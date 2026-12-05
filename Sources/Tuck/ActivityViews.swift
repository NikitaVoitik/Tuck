import SwiftUI

/// The right side of the CPU and Memory views: what the processes are doing, grouped into
/// activities (see ProcessActivity), now or over the last 10 minutes, or the plain process list.
/// An activity an agent of T3 Code started links its thread (click to open it in T3 Code); click
/// an activity for its processes (and, as in the process list, select one to force-quit it).
struct ActivityPanel: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var threads: T3Threads
    let report: ProcessReport
    let recent: [ActivitySummary]
    /// Seconds `recent` covers.
    let span: TimeInterval
    let sort: ProcessReport.Sort

    enum Tab: String { case now, recent, processes }
    @AppStorage("tuck.stats.processTab") private var tabRaw = Tab.now.rawValue
    @State private var expanded: String?

    private var tab: Tab { Tab(rawValue: tabRaw) ?? .now }
    /// Rows a list shows at most (it scrolls past what fits).
    static let maxRows = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            tabs
            // Scrolls when the rows don't fit (an activity with its thread link is two lines).
            NotchScrollList(model: model) {
                switch tab {
                case .now: nowList
                case .recent: recentList
                case .processes:
                    ProcessList(model: model, title: "", processes: report.top) { value(cpu: $0.cpu, memory: $0.memory) }
                }
            }
            .id(tab) // each tab starts at its top
        }
        .onAppear(perform: lookUpThreads)
        .onChange(of: threadIDs) { lookUpThreads() }
    }

    private var threadIDs: [String] {
        (report.activities.prefix(Self.maxRows).compactMap(\.thread) + recent.prefix(Self.maxRows).compactMap(\.activity.thread)).sorted()
    }
    private func lookUpThreads() { threads.want(threadIDs) }

    // MARK: Tabs

    private var tabs: some View {
        HStack(spacing: 4) {
            tabButton(.now, "Now")
            tabButton(.recent, recentTitle)
            tabButton(.processes, "Processes")
        }
    }

    private var recentTitle: String {
        let minutes = Int((span / 60).rounded())
        return span >= SystemStats.historyWindow - 30 ? "Last 10 min" : minutes >= 1 ? "Last \(minutes) min" : "Last minute"
    }

    private func tabButton(_ t: Tab, _ title: String) -> some View {
        NotchButton(id: "ptab-\(t.rawValue)", model: model, action: { tabRaw = t.rawValue; expanded = nil }) { hover in
            Text(title.uppercased())
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.white.opacity(tab == t ? 0.85 : hover ? 0.6 : 0.35))
                .padding(.horizontal, 6).padding(.vertical, 2.5)
                .background(Capsule().fill(.white.opacity(tab == t ? 0.12 : hover ? 0.06 : 0)))
        }
    }

    // MARK: Lists

    private var nowList: some View {
        let shown = report.activities.filter { sort == .cpu ? $0.cpu >= 0.005 : $0.kind != .kernel }.prefix(Self.maxRows)
        return VStack(alignment: .leading, spacing: 3) {
            if shown.isEmpty { placeholder(report.activities.isEmpty ? "Measuring…" : "Nothing busy") }
            ForEach(Array(shown)) { a in
                VStack(alignment: .leading, spacing: 2) {
                    activityRow(a, trailing: value(cpu: a.cpu, memory: a.memory), note: nil)
                    if expanded == a.id {
                        ProcessList(model: model, title: "", processes: Array(a.members.prefix(12))) { value(cpu: $0.cpu, memory: $0.memory) }
                            .padding(.leading, 20)
                    }
                }
            }
        }
    }

    private var recentList: some View {
        let now = Date.timeIntervalSinceReferenceDate
        let rows = (sort == .cpu ? recent.filter { $0.average >= 0.005 }
                    : recent.filter { $0.activity.kind != .kernel }.sorted { $0.peakMemory > $1.peakMemory }).prefix(Self.maxRows)
        return VStack(alignment: .leading, spacing: 3) {
            if rows.isEmpty { placeholder(span == 0 ? "Recording… (Record in Background is off?)" : "Nothing busy") }
            ForEach(Array(rows)) { s in
                let ago = now - s.lastSeen
                activityRow(s.activity,
                            trailing: sort == .cpu ? pct(s.average) : bytes(s.peakMemory),
                            note: [s.runs > 1 ? "\(s.runs) runs" : nil,
                                   ago > 20 ? "\(Self.ago(ago)) ago" : sort == .cpu && s.peak > s.average * 1.5 && s.peak > 0.2 ? "peak \(pct(s.peak))" : nil]
                                .compactMap { $0 }.joined(separator: " · ").nonEmptyOrNil,
                            expandable: false)
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.35))
    }

    // MARK: Rows

    private func activityRow(_ a: Activity, trailing: String, note: String?, expandable: Bool = true) -> some View {
        let isExpanded = expanded == a.id
        return VStack(alignment: .leading, spacing: 1) {
            NotchButton(id: "act-\(tab.rawValue)-\(a.id)", model: model, action: {
                guard expandable else { return }
                expanded = isExpanded ? nil : a.id
            }) { hover in
                HStack(spacing: 6) {
                    ActivityIcon(activity: a)
                    (Text(a.title).foregroundStyle(.white.opacity(0.88))
                     + Text(a.subject.map { " · \($0)" } ?? "").foregroundStyle(.white.opacity(0.45)))
                        .lineLimit(1).truncationMode(.tail)
                    if a.processCount > 1, expandable {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.white.opacity(hover || isExpanded ? 0.5 : 0))
                    }
                    Spacer(minLength: 4)
                    if let note {
                        Text(note).foregroundStyle(.white.opacity(0.35)).lineLimit(1).fixedSize()
                    }
                    Text(trailing).foregroundStyle(.white.opacity(0.6)).fixedSize()
                }
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .frame(height: 17)
                .padding(.horizontal, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(.white.opacity(isExpanded ? 0.1 : hover ? 0.06 : 0)))
                .padding(.horizontal, -4)
            }
            if let thread = a.thread {
                threadLink(thread, for: a)
            }
        }
    }

    /// "↳ <thread title>": opens the thread in T3 Code.
    private func threadLink(_ id: String, for a: Activity) -> some View {
        let info = threads.info[id]
        let finished = ["completed", "settled", "archived", "error", "failed", "stopped"].contains(info?.status ?? "")
        // A long-lived program started from a thread long done (Docker from a shell an agent
        // opened): the thread started it, it isn't working for it.
        let prefix = !a.threadIsDirect && finished && a.kind != .simulator ? "started from " : ""
        let title = info?.title ?? "T3 thread"
        let tint = Color(IconColor.purple.nsColor)
        return NotchButton(id: "thread-\(tab.rawValue)-\(a.id)", model: model, action: { [threads] in threads.open(id) }) { hover in
            HStack(spacing: 4) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 7.5, weight: .bold))
                (Text(prefix).foregroundStyle(.white.opacity(0.35)) + Text(title))
                    .lineLimit(1).truncationMode(.tail)
                if info?.status == "running" {
                    Circle().fill(tint).frame(width: 4, height: 4)
                }
                if hover {
                    Image(systemName: "arrow.up.forward").font(.system(size: 7.5, weight: .bold))
                }
            }
            .font(.system(size: 9.5, weight: .medium, design: .rounded))
            .foregroundStyle(tint.opacity(finished && !a.threadIsDirect ? 0.55 : hover ? 1 : 0.85))
            .padding(.leading, 20)
            .frame(height: 12)
        }
        .help("Open in T3 Code")
    }

    // MARK: Formatting

    private func value(cpu: Double, memory: Double) -> String { sort == .cpu ? pct(cpu) : bytes(memory) }
    private func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    private func bytes(_ v: Double) -> String {
        let gb = v / 1_073_741_824
        return gb >= 1 ? String(format: gb >= 10 ? "%.0f GB" : "%.1f GB", gb) : String(format: "%.0f MB", v / 1_048_576)
    }
    static func ago(_ s: TimeInterval) -> String { s < 60 ? "\(Int(s))s" : "\(Int(s / 60))m" }
}

/// The app's icon, or a symbol for what kind of work it is.
private struct ActivityIcon: View {
    let activity: Activity

    var body: some View {
        if let pid = activity.iconPID, activity.kind == .app {
            ProcessIcon(pid: pid)
        } else {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: 14, height: 14)
        }
    }

    private var symbol: String {
        switch activity.kind {
        case .build: "hammer.fill"
        case .agent: "sparkle"
        case .tool: "terminal.fill"
        case .simulator: "iphone"
        case .app, .system: "gearshape.fill"
        case .kernel: "cpu"
        }
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}
