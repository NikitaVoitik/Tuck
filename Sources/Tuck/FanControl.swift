import AppKit
import ServiceManagement
import FanHelperShared

/// Manual fan speeds, through TuckFanHelper (a root daemon: writing fan settings to the SMC
/// needs root). Nothing is installed until you press "Enable fan control"; macOS then asks for
/// your password once (SMJobBless, as Stats does) and the helper is installed and allowed. The
/// helper gives every fan back to macOS when Tuck quits or crashes, so manual speeds only last
/// while Tuck runs.
@MainActor
final class FanControl: ObservableObject {
    /// off: not installed. outdated: installed, but from another Tuck build. installing: the
    /// password prompt is up.
    enum State: Equatable { case off, installing, outdated, ready }

    @Published private(set) var state: State = .off
    /// Fans set by hand: their target in rpm. A fan that isn't here is automatic.
    @Published private(set) var manual: [Int: Int] = [:]
    /// While you drag a slider: the speed under your finger (applied on release).
    @Published private(set) var dragging: [Int: Int] = [:]
    @Published private(set) var busy: Set<Int> = []
    @Published private(set) var error: String?

    private var connection: NSXPCConnection?
    /// The installed helper's version was asked for on this connection.
    private var versionChecked = false

    init() {
        Self.dropSMAppServiceRegistration()
        refreshState()
    }

    /// You cancelled the password prompt or removed fan control: Tuck stops asking on its own
    /// (the Enable button still works).
    private var declined: Bool {
        get { UserDefaults.standard.bool(forKey: "fanControlDeclined") }
        set { UserDefaults.standard.set(newValue, forKey: "fanControlDeclined") }
    }

    /// At launch: installs the helper (or updates it after a Tuck update) without a click; macOS
    /// still asks for your password, which root needs.
    func installAutomatically() {
        guard !declined else { return }
        refreshState()
        switch state {
        case .off: enable()
        case .ready:
            // The version answer arrives asynchronously; update if it says .outdated.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.state == .outdated, !self.declined else { return }
                self.enable()
            }
        case .outdated: enable()
        case .installing: break
        }
    }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: FanHelper.installedPath) }

    func refreshState() {
        guard state != .installing else { return }
        guard isInstalled else { state = .off; return }
        if state == .off { state = .ready }
        checkVersion()
    }

    /// An installed helper from another build is offered as "Update" instead of being used.
    private func checkVersion() {
        guard !versionChecked else { return }
        versionChecked = true
        guard let proxy = helper(onError: { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.versionChecked = false } }
        }) else { return }
        proxy.version { [weak self] v in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.state != .installing else { return }
                    self.state = v == FanHelper.version ? .ready : .outdated
                    dlog("fan helper: installed version \(v), want \(FanHelper.version)")
                }
            }
        }
    }

    /// Installs (or updates) the helper: macOS asks for an administrator password once.
    func enable() {
        guard state != .installing else { return }
        error = nil
        state = .installing
        connection?.invalidate()
        connection = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.bless()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.state = .off
                    self.versionChecked = false
                    switch result {
                    case .installed: dlog("fan helper: installed"); self.declined = false
                    case .cancelled: dlog("fan helper: install cancelled"); self.declined = true
                    case .failed(let message):
                        dlog("fan helper: install failed: \(message)")
                        self.error = message
                    }
                    self.refreshState()
                }
            }
        }
    }

    private enum BlessResult: Sendable { case installed, cancelled, failed(String) }

    /// SMJobBless: copies the helper from Contents/Library/LaunchServices to
    /// /Library/PrivilegedHelperTools and loads it, after checking both code signatures.
    /// Deprecated in favour of SMAppService, which instead makes you find and switch the helper
    /// on in System Settings yourself; this is one password prompt.
    private nonisolated static func bless() -> BlessResult {
        var auth: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else {
            return .failed("Couldn't ask macOS for permission")
        }
        defer { AuthorizationFree(auth, []) }
        let status: OSStatus = kSMRightBlessPrivilegedHelper.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { items in
                var rights = AuthorizationRights(count: 1, items: items)
                return AuthorizationCopyRights(auth, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
            }
        }
        if status == errAuthorizationCanceled { return .cancelled }
        guard status == errAuthorizationSuccess else { return .failed("macOS didn't allow installing the fan helper (\(status))") }
        var cfError: Unmanaged<CFError>?
        if SMJobBless(kSMDomainSystemLaunchd, FanHelper.label as CFString, auth, &cfError) { return .installed }
        let e = cfError?.takeRetainedValue()
        return .failed("Couldn't install the fan helper: \(e.map { CFErrorCopyDescription($0) as String } ?? "unknown error")")
    }

    /// Tuck first registered the helper with SMAppService (approval in System Settings); that
    /// registration is dropped so it doesn't linger in Login Items.
    private static func dropSMAppServiceRegistration() {
        let old = SMAppService.daemon(plistName: "com.talialabs.tuck.FanHelper.plist")
        guard old.status != .notRegistered else { return }
        let status = old.status.rawValue
        old.unregister { e in dlog("fan helper: dropping old registration (status \(status)): \(e.map { "\($0)" } ?? "done")") }
    }

    /// Fans back to automatic and the helper removed from the system.
    func disable() {
        declined = true
        guard isInstalled else { return }
        guard let proxy = helper(onError: { _ in }) else { return }
        proxy.uninstall { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.connection?.invalidate()
                    self.connection = nil
                    self.versionChecked = false
                    self.manual = [:]
                    self.refreshState()
                }
            }
        }
    }

    /// While dragging: only shows the speed.
    func preview(fan: Int, rpm: Int) { dragging[fan] = rpm }

    func setSpeed(fan: Int, rpm: Int) {
        dragging[fan] = nil
        call(fan) { proxy, reply in proxy.setSpeed(fan: fan, rpm: rpm, reply: reply) } done: { [weak self] in
            self?.manual[fan] = rpm
        }
    }

    func setAutomatic(fan: Int) {
        dragging[fan] = nil
        call(fan) { proxy, reply in proxy.setAutomatic(fan: fan, reply: reply) } done: { [weak self] in
            self?.manual[fan] = nil
        }
    }

    func resetAll() {
        guard state == .ready, !manual.isEmpty else { return }
        call(nil) { proxy, reply in proxy.resetAll(reply: reply) } done: { [weak self] in
            self?.manual = [:]
        }
    }

    private func call(_ fan: Int?, _ send: (FanHelperProtocol, @escaping (String?) -> Void) -> Void, done: @escaping () -> Void) {
        guard state == .ready else { return }
        if let fan { busy.insert(fan) }
        error = nil
        let finish: (String?) -> Void = { [weak self] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let fan { self.busy.remove(fan) }
                    if let message { self.error = message; dlog("fan helper: \(message)") } else { done() }
                }
            }
        }
        guard let proxy = helper(onError: { finish("Fan helper not reachable: \($0.localizedDescription)") }) else {
            finish("Fan helper not reachable")
            return
        }
        send(proxy, finish)
    }

    /// One connection, kept while Tuck runs: when it goes away (Tuck quits or crashes) the
    /// helper gives the fans back to macOS.
    private func helper(onError: @escaping (Error) -> Void) -> FanHelperProtocol? {
        if connection == nil {
            let c = NSXPCConnection(machServiceName: FanHelper.label, options: .privileged)
            c.remoteObjectInterface = NSXPCInterface(with: FanHelperProtocol.self)
            c.invalidationHandler = { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // The helper resets the fans when its client goes away.
                        self?.connection = nil
                        self?.versionChecked = false
                        self?.manual = [:]
                    }
                }
            }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? FanHelperProtocol
    }
}
