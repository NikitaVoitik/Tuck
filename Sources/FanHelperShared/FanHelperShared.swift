import Foundation

/// What Tuck may ask its fan helper (a small root daemon; writing fan settings to the SMC needs
/// root). Every reply carries an error message, or nil on success.
@objc public protocol FanHelperProtocol {
    func version(reply: @escaping (String) -> Void)
    /// Manual mode at `rpm`, clamped to that fan's own minimum and maximum.
    func setSpeed(fan: Int, rpm: Int, reply: @escaping (String?) -> Void)
    /// Back to macOS's automatic control for this fan (and for all, once none is manual).
    func setAutomatic(fan: Int, reply: @escaping (String?) -> Void)
    /// Every fan back to automatic.
    func resetAll(reply: @escaping (String?) -> Void)
    /// Every fan back to automatic, then the helper removes itself from the system.
    func uninstall(reply: @escaping (String?) -> Void)
}

public enum FanHelper {
    public static let label = "com.talialabs.tuck.FanHelper"
    /// Bump with every helper change (and CFBundleVersion in Resources/FanHelper/Info.plist):
    /// Tuck offers to update an installed helper that reports another version.
    public static let version = "3"
    /// Where SMJobBless installs it.
    public static let installedPath = "/Library/PrivilegedHelperTools/com.talialabs.tuck.FanHelper"
    public static let launchdPlist = "/Library/LaunchDaemons/com.talialabs.tuck.FanHelper.plist"
    /// Only Tuck itself, signed by its team, may connect.
    public static let clientRequirement =
        #"anchor apple generic and identifier "com.talialabs.tuck" and certificate leaf[subject.OU] = "6TLGKG77M4""#
}
