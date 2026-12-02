import AppKit
import ApplicationServices

/// Thin, typed helpers over the Accessibility C API.
/// All coordinates are AX/CG global coordinates (origin top-left of the primary display).
enum AX {
    static let systemWide: AXUIElement = {
        let e = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(e, 0.25)
        return e
    }()

    static func app(_ pid: pid_t, timeout: Float = 0.2) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, timeout)
        return e
    }

    static func raw(_ e: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    static func copy(_ e: AXUIElement, _ attribute: String) -> (value: CFTypeRef?, error: AXError) {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e, attribute as CFString, &value)
        return (err == .success ? value : nil, err)
    }

    static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = raw(e, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(v, to: AXUIElement.self)
    }

    static func children(_ e: AXUIElement) -> [AXUIElement] {
        (raw(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    static func string(_ e: AXUIElement, _ attribute: String) -> String? {
        guard let s = raw(e, attribute) as? String, !s.isEmpty else { return nil }
        return s
    }

    static func role(_ e: AXUIElement) -> String? { string(e, kAXRoleAttribute) }

    static func frame(_ e: AXUIElement) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        if let v = raw(e, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() {
            AXValueGetValue(unsafeBitCast(v, to: AXValue.self), .cgPoint, &origin)
        }
        if let v = raw(e, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() {
            AXValueGetValue(unsafeBitCast(v, to: AXValue.self), .cgSize, &size)
        }
        return CGRect(origin: origin, size: size)
    }

    static func pid(_ e: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        return pid
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(e, &names)
        return (names as? [String]) ?? []
    }

    static func hitTest(_ point: CGPoint) -> AXUIElement? {
        var e: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &e) == .success else { return nil }
        return e
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
}

extension NSScreen {
    /// Height of the primary display — needed to flip between Cocoa and AX/CG coordinates.
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Converts a Cocoa (bottom-left) global rect to AX/CG (top-left) global coordinates.
    static func toAX(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
}

/// Debug log to ~/Library/Logs/Tuck.log (NSLog output is easy to lose in the unified log).
func dlog(_ s: @autoclosure () -> String) {
    #if DEBUG_LOG
    #endif
    let line = "\(Date().timeIntervalSince1970) \(s())\n"
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Tuck.log")
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}
