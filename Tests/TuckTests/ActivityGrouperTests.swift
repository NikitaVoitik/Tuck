import XCTest
@testable import Tuck

/// A fixed process tree. Pids start at 900 000 so none is a real running app (names are looked up
/// in Launch Services by pid).
final class FakeSource: ProcessSource {
    var rows: [pid_t: ProcessSampleRow] = [:]
    var unattributed: Double = 0
    var ghosts: [pid_t: ProcessSampleRow] = [:]
    var factsByPID: [pid_t: ProcessFacts] = [:]

    func facts(_ pid: pid_t) -> ProcessFacts? { factsByPID[pid] }

    @discardableResult
    func add(_ pid: pid_t, parent: pid_t, name: String, cpu: Double = 0, ended: Double = 0, heir: pid_t? = nil,
             memory: Double = 0, privileged: Bool = false, path: String? = nil, args: [String]? = nil,
             thread: String? = nil, cwd: String? = nil) -> pid_t {
        var row = ProcessSampleRow(pid: pid, ppid: parent, name: name, cpu: cpu, ended: ended, endedHeir: heir, memory: memory)
        row.privileged = privileged
        rows[pid] = row
        factsByPID[pid] = ProcessFacts(path: path ?? "/usr/bin/\(name)", args: args ?? [name], threadID: thread, cwd: cwd, responsible: nil)
        return pid
    }
}

final class ActivityGrouperTests: XCTestCase {
    let thread = "4013adc6-2118-4178-8220-0b14c6e08f55"

    /// T3 Code's server, under the app.
    private func t3(_ s: FakeSource) -> pid_t {
        s.add(900_001, parent: 1, name: "T3 Code", path: "/Applications/T3 Code.app/Contents/MacOS/T3 Code")
        return s.add(900_002, parent: 900_001, name: "T3 Code", path: "/Applications/T3 Code.app/Contents/MacOS/T3 Code")
    }

    private func activity(_ list: [Activity], _ title: String) -> Activity? { list.first { $0.title == title } }

    func testAgentBuildIsOneActivityLinkedToItsThread() {
        let s = FakeSource()
        let server = t3(s)
        let agent = s.add(900_010, parent: server, name: "2.1.334", cpu: 0.05, path: "/Users/x/.local/share/claude/versions/2.1.334",
                          args: ["claude", "--output-format", "stream-json"], thread: thread, cwd: "/Users/x/.t3/worktrees/Rise/t3-abc")
        let shell = s.add(900_011, parent: agent, name: "zsh", thread: thread)
        let build = s.add(900_012, parent: shell, name: "xcodebuild", cpu: 0.1,
                          args: ["xcodebuild", "-scheme", "Rise", "-destination", "platform=iOS Simulator,id=D1AD9C17-C0F2-4A97-AD23-C3DA74FC6016"],
                          cwd: "/Users/x/.t3/worktrees/Rise/t3-abc")
        let service = s.add(900_013, parent: build, name: "SWBBuildService", cpu: 0.3, ended: 1.5, thread: thread)
        s.add(900_014, parent: service, name: "swift-frontend", cpu: 2.0, thread: thread)

        let list = ActivityGrouper(sampler: s).activities()
        let ios = activity(list, "iOS build")
        XCTAssertEqual(ios?.subject, "Rise")
        XCTAssertEqual(ios?.thread, thread)
        XCTAssertEqual(ios?.threadIsDirect, true)
        XCTAssertEqual(ios?.cpu ?? 0, 0.1 + 0.3 + 1.5 + 2.0, accuracy: 1e-9)
        XCTAssertEqual(ios?.processCount, 3)
        // The agent itself is its own activity, with the project from its working directory.
        let claude = activity(list, "Claude agent")
        XCTAssertEqual(claude?.subject, "Rise")
        XCTAssertEqual(claude?.cpu ?? 0, 0.05, accuracy: 1e-9)
    }

    func testAgentHelpersStayWithTheAgent() {
        let s = FakeSource()
        let agent = s.add(900_010, parent: t3(s), name: "claude", cpu: 0.02, thread: thread)
        s.add(900_011, parent: agent, name: "node", cpu: 0.04, args: ["node", "/x/node_modules/@playwright/mcp/cli.js"], thread: thread)
        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.kind, .agent)
        XCTAssertEqual(list.first?.cpu ?? 0, 0.06, accuracy: 1e-9)
    }

    func testTerminalAgentDoesNotSwallowItsCommands() {
        let s = FakeSource()
        let term = s.add(900_100, parent: 1, name: "ghostty", path: "/Applications/Ghostty.app/Contents/MacOS/ghostty")
        let login = s.add(900_101, parent: term, name: "login")
        let zsh = s.add(900_102, parent: login, name: "-zsh")
        let claude = s.add(900_103, parent: zsh, name: "2.1.334", cpu: 0.1, args: ["claude"], cwd: "/tmp/nowhere")
        let inner = s.add(900_104, parent: claude, name: "zsh")
        let cargo = s.add(900_105, parent: inner, name: "cargo", cpu: 0.1, args: ["cargo", "build", "--release"])
        s.add(900_106, parent: cargo, name: "rustc", cpu: 3.0)

        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(activity(list, "Cargo build")?.cpu ?? 0, 3.1, accuracy: 1e-9)
        let agent = activity(list, "Claude agent")
        XCTAssertEqual(agent?.cpu ?? 0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(agent?.subject, "Ghostty") // no project: the app it runs in
        XCTAssertNil(agent?.thread)
    }

    func testDetachedProcessKeepsItsThreadButNotDirectly() {
        let s = FakeSource()
        // An agent's `nohup npm run dev &` after the agent's shell ended: reparented to launchd.
        let npm = s.add(900_200, parent: 1, name: "node", cpu: 0.02, args: ["npm", "run", "dev"], thread: thread)
        s.add(900_201, parent: npm, name: "sh")
        s.add(900_202, parent: 900_201, name: "node", cpu: 0.4, args: ["node", "/w/node_modules/vite/bin/vite.js"], thread: thread)
        let list = ActivityGrouper(sampler: s).activities()
        let dev = activity(list, "npm dev")
        XCTAssertNotNil(dev)
        XCTAssertEqual(dev?.thread, thread)
        XCTAssertEqual(dev?.threadIsDirect, false)
        XCTAssertEqual(dev?.cpu ?? 0, 0.42, accuracy: 1e-9)
    }

    func testAppHelpersGroupUnderTheApp() {
        let s = FakeSource()
        let app = s.add(900_300, parent: 1, name: "Helium", cpu: 0.1, path: "/Applications/Helium.app/Contents/MacOS/Helium")
        s.add(900_301, parent: app, name: "Helium Helper (Renderer)", cpu: 0.5,
              path: "/Applications/Helium.app/Contents/Frameworks/Helium Framework.framework/Helpers/Helium Helper (Renderer).app/Contents/MacOS/Helium Helper (Renderer)")
        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.title, "Helium")
        XCTAssertEqual(list.first?.kind, .app)
        XCTAssertEqual(list.first?.cpu ?? 0, 0.6, accuracy: 1e-9)
    }

    func testSystemDaemonsGroupByJobAndTheRestIsTheKernel() {
        let s = FakeSource()
        s.add(900_400, parent: 1, name: "mds_stores", cpu: 0.3, privileged: true)
        s.add(900_401, parent: 1, name: "mdworker_shared", cpu: 0.2)
        s.add(900_402, parent: 1, name: "WindowServer", cpu: 0.45, privileged: true)
        s.unattributed = 0.5
        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(activity(list, "Spotlight")?.cpu ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(activity(list, "WindowServer")?.subject, "drawing the screen")
        XCTAssertEqual(activity(list, "macOS kernel")?.cpu ?? 0, 0.5, accuracy: 1e-9)
        // Everything adds up to what the machine used.
        XCTAssertEqual(list.reduce(0) { $0 + $1.cpu }, 0.3 + 0.2 + 0.45 + 0.5, accuracy: 1e-9)
    }

    func testSimulatorProcessesGroupPerDevice() {
        let s = FakeSource()
        let udid = "11111111-2222-3333-4444-555555555555"
        let sim = s.add(900_500, parent: 1, name: "launchd_sim",
                        args: ["launchd_sim", "/Users/x/Library/Developer/CoreSimulator/Devices/\(udid)/data/var/run/launchd_bootstrap.plist"])
        s.add(900_501, parent: sim, name: "SpringBoard", cpu: 0.2)
        s.add(900_502, parent: sim, name: "Rise", cpu: 0.6,
              path: "/Users/x/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/AB/Rise.app/Rise")
        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.id, "sim:\(udid)")
        XCTAssertEqual(list.first?.subject?.hasSuffix("Rise"), true) // the app it's running
        XCTAssertEqual(list.first?.cpu ?? 0, 0.8, accuracy: 1e-9)
    }

    func testXcodeAppBuildIsItsOwnActivity() {
        let s = FakeSource()
        let xcode = s.add(900_600, parent: 1, name: "Xcode", cpu: 0.1, path: "/Applications/Xcode.app/Contents/MacOS/Xcode")
        let service = s.add(900_601, parent: xcode, name: "SWBBuildService", cpu: 0.2)
        s.add(900_602, parent: service, name: "clang", cpu: 1.0)
        s.add(900_603, parent: xcode, name: "SourceKitService", cpu: 0.3)
        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(activity(list, "Xcode build")?.cpu ?? 0, 1.2, accuracy: 1e-9)
        XCTAssertEqual(activity(list, "Xcode")?.cpu ?? 0, 0.4, accuracy: 1e-9)
    }

    /// A build that ended between two samples: its last moments arrive as its agent's "ended"
    /// time and go to the build, not the agent.
    func testEndedWorkIsCreditedToTheActivityThatDidIt() {
        let s = FakeSource()
        let agent = s.add(900_010, parent: t3(s), name: "claude", cpu: 0.01, thread: thread)
        let shell = s.add(900_011, parent: agent, name: "zsh")
        s.add(900_012, parent: shell, name: "swift-build", cpu: 2.0, args: ["swift-build"], cwd: "/x/.t3/worktrees/Tuck/t3-1")
        let grouper = ActivityGrouper(sampler: s)
        XCTAssertEqual(activity(grouper.activities(), "Swift build")?.cpu ?? 0, 2.0, accuracy: 1e-9)

        s.rows[900_011] = nil
        s.rows[900_012] = nil
        s.add(900_010, parent: 900_002, name: "claude", cpu: 0.01, ended: 0.7, heir: 900_012, thread: thread)
        let after = grouper.activities()
        XCTAssertEqual(activity(after, "Swift build")?.cpu ?? 0, 0.7, accuracy: 1e-9)
        XCTAssertEqual(activity(after, "Claude agent")?.cpu ?? 0, 0.01, accuracy: 1e-9)
    }

    /// A build that started and ended between two samples was never measured: its CPU arrives
    /// as the agent's "ended" time, and the ghost of it names it.
    func testUnseenBuildIsNamedFromItsGhost() {
        let s = FakeSource()
        s.add(900_010, parent: t3(s), name: "claude", cpu: 0.01, ended: 2.5, heir: 900_012, thread: thread)
        s.add(900_011, parent: 900_010, name: "zsh")
        s.add(900_012, parent: 900_011, name: "swift-build", args: ["swift-build"], cwd: "/x/.t3/worktrees/Tuck/t3-1")
        s.ghosts = [900_011: s.rows[900_011]!, 900_012: s.rows[900_012]!]
        s.rows[900_011] = nil
        s.rows[900_012] = nil
        let list = ActivityGrouper(sampler: s).activities()
        XCTAssertEqual(activity(list, "Swift build")?.cpu ?? 0, 2.5, accuracy: 1e-9)
        XCTAssertEqual(activity(list, "Swift build")?.thread, thread)
        XCTAssertEqual(activity(list, "Claude agent")?.cpu ?? 0, 0.01, accuracy: 1e-9)
    }

    // MARK: Naming commands

    func testDescribe() {
        func d(_ args: [String], project: String? = "P") -> String {
            let (_, title, subject) = ActivityGrouper.describe(exe: args[0], args: Array(args.dropFirst()), project: project, fallback: args[0])
            return [title, subject].compactMap { $0 }.joined(separator: " · ")
        }
        XCTAssertEqual(d(["xcodebuild", "-workspace", "App.xcworkspace", "-scheme", "App", "-sdk", "iphonesimulator", "test"]), "iOS test · App")
        XCTAssertEqual(d(["xcodebuild", "-project", "/a/Rise.xcodeproj", "build"]), "Xcode build · Rise")
        XCTAssertEqual(d(["xcodebuild", "test-without-building", "-destination", "platform=iOS Simulator,id=X"]), "iOS test · P")
        XCTAssertEqual(d(["xcodebuild", "-scheme", "Mac", "-destination", "platform=macOS", "archive"]), "macOS archive · Mac")
        XCTAssertEqual(d(["swift", "build", "-c", "release"]), "Swift build · P")
        XCTAssertEqual(d(["npm", "run", "dev"]), "npm dev · P")
        XCTAssertEqual(d(["pnpm", "test"]), "pnpm test · P")
        XCTAssertEqual(d(["node", "/w/node_modules/vite/bin/vite.js", "--port", "3000"]), "vite · P")
        XCTAssertEqual(d(["node", "/w/node_modules/typescript/bin/tsc", "-b"]), "tsc · P")
        XCTAssertEqual(d(["python3", "-m", "pytest", "-x"]), "Python pytest · P")
        XCTAssertEqual(d(["python3.12", "/w/evals/capture.py", "--udid", "X"]), "Python capture.py · P")
        XCTAssertEqual(d(["make", "-j8", "all"]), "make all · P")
        XCTAssertEqual(d(["cargo", "+nightly", "test"]), "Cargo test · P") // toolchain selectors aren't subcommands…
        XCTAssertEqual(d(["go", "test", "./..."]), "Go test · P")
    }

    func testPsTimes() {
        XCTAssertEqual(ProcessSampler.centiseconds("0:04.65"), 465)
        XCTAssertEqual(ProcessSampler.centiseconds("57:34.80"), 345_480)
        XCTAssertEqual(ProcessSampler.centiseconds("2:03:04.56"), 738_456)
        XCTAssertEqual(ProcessSampler.centiseconds("1-00:00:01.00"), 8_640_100)
        XCTAssertNil(ProcessSampler.centiseconds("x"))
    }

    @MainActor
    func testRepeatedRunsAreOneRowInTheLog() {
        func build(_ pid: Int, cpu: Double) -> Activity {
            Activity(id: "task:\(pid)", kind: .build, title: "Swift build", subject: "Tuck", thread: thread, threadIsDirect: true,
                     iconPID: nil, cpu: cpu, memory: 0, members: [], processCount: 1)
        }
        let log = ActivityLog()
        log.add([build(1, cpu: 2)], interval: 15, at: 1000)
        log.add([build(2, cpu: 4)], interval: 15, at: 1015)
        let s = log.summary(now: 1015)
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.runs, 2)
        XCTAssertEqual(s.first?.average ?? 0, (2 * 15 + 4 * 15) / 30, accuracy: 1e-9) // over the 30 s the log covers
        XCTAssertEqual(s.first?.peak, 4)
    }
}
