// TuckFanHelper: a tiny root daemon that sets fan speeds for Tuck (writing to the SMC needs
// root). It accepts connections only from Tuck itself (code-signing requirement), clamps every
// speed to the fan's own range, and hands the fans back to macOS whenever Tuck disconnects
// (quits or crashes) and when it starts, so a fan can never be left stuck at a manual speed.
//
// SMC writes and the Apple silicon unlock sequence are adapted from Stats
// (https://github.com/exelban/stats, SMC/smc.swift), MIT License,
// Copyright (c) 2019 Serhiy Mytrovtsiy.

import Foundation
import IOKit
import FanHelperShared

// MARK: - SMC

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

    struct Value {
        var size: Int
        var type: String
        var bytes: [UInt8]
    }

    private var conn: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return nil }
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
    private static func string(_ code: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, encoding: .ascii) ?? ""
    }

    private func call(_ input: inout KeyData, _ output: inout KeyData) -> kern_return_t {
        var size = MemoryLayout<KeyData>.stride
        return IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<KeyData>.stride, &output, &size)
    }

    func read(_ key: String) -> Value? {
        guard key.utf8.count == 4 else { return nil }
        var input = KeyData(), output = KeyData()
        input.key = Self.fourCC(key)
        input.data8 = 9 // readKeyInfo
        guard call(&input, &output) == kIOReturnSuccess, output.result == 0, output.keyInfo.dataSize > 0 else { return nil }
        let info = output.keyInfo
        input.keyInfo.dataSize = info.dataSize
        input.data8 = 5 // readBytes
        output = KeyData()
        guard call(&input, &output) == kIOReturnSuccess, output.result == 0 else { return nil }
        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(info.dataSize))) }
        return Value(size: Int(info.dataSize), type: Self.string(info.dataType), bytes: bytes)
    }

    func write(_ key: String, _ value: Value) -> Bool {
        guard key.utf8.count == 4 else { return false }
        var input = KeyData(), output = KeyData()
        input.key = Self.fourCC(key)
        input.data8 = 6 // writeBytes
        input.keyInfo.dataSize = IOByteCount32(value.size)
        withUnsafeMutableBytes(of: &input.bytes) { buf in
            for (i, b) in value.bytes.prefix(32).enumerated() { buf[i] = b }
        }
        // IOKit can succeed while the SMC firmware still rejects the write.
        return call(&input, &output) == kIOReturnSuccess && output.result == 0
    }

    func number(_ key: String) -> Double? {
        guard let v = read(key) else { return nil }
        switch v.type {
        case "flt ": return v.bytes.count >= 4 ? Double(v.bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }) : nil
        case "fpe2": return v.bytes.count >= 2 ? Double((Int(v.bytes[0]) << 6) + (Int(v.bytes[1]) >> 2)) : nil
        case "ui8 ": return Double(v.bytes.first ?? 0)
        default: return nil
        }
    }

    func writeRetrying(_ key: String, _ value: Value, attempts: Int = 10, delay: useconds_t = 50_000) -> Bool {
        for i in 0..<attempts {
            if write(key, value) { return true }
            if i < attempts - 1 { usleep(delay) }
        }
        return false
    }
}

// MARK: - Fans

final class Fans {
    private let smc: SMC
    init(smc: SMC) { self.smc = smc }

    var count: Int { Int(smc.number("FNum") ?? 0) }

    private lazy var lowerModeKey: Bool = smc.read("F0md") != nil
    private func modeKey(_ id: Int) -> String { lowerModeKey ? "F\(id)md" : "F\(id)Md" }

    private func isManual(_ id: Int) -> Bool { (smc.read(modeKey(id))?.bytes.first ?? 0) != 0 }

    private func setMode(_ id: Int, manual: Bool, attempts: Int = 10, delay: useconds_t = 50_000) -> Bool {
        guard var v = smc.read(modeKey(id)) else { return false }
        v.bytes[0] = manual ? 1 : 0
        return smc.writeRetrying(modeKey(id), v, attempts: attempts, delay: delay)
    }

    /// Takes the fan from macOS: a direct mode write works on newer chips; M1–M4 first need
    /// the "Ftst" unlock, after which thermalmonitord takes a few seconds to let go.
    private func unlock(_ id: Int) -> Bool {
        if setMode(id, manual: true, attempts: 1) { return true }
        guard var test = smc.read("Ftst") else { return false }
        if test.bytes[0] == 1 { return setMode(id, manual: true, attempts: 20, delay: 100_000) }
        test.bytes[0] = 1
        guard smc.writeRetrying("Ftst", test, attempts: 100) else { return false }
        usleep(3_000_000)
        return setMode(id, manual: true, attempts: 300, delay: 100_000)
    }

    private func setTarget(_ id: Int, rpm: Double) -> Bool {
        let key = "F\(id)Tg"
        guard var v = smc.read(key) else { return false }
        switch v.type {
        case "flt ":
            withUnsafeBytes(of: Float(rpm)) { for i in 0..<4 { v.bytes[i] = $0[i] } }
        case "fpe2":
            let s = Int(rpm)
            v.bytes[0] = UInt8((s >> 6) & 0xff)
            v.bytes[1] = UInt8((s << 2) & 0xff)
        default:
            return false
        }
        return smc.writeRetrying(key, v)
    }

    func setSpeed(_ id: Int, rpm: Int) -> String? {
        guard (0..<count).contains(id) else { return "No fan \(id + 1)" }
        let lo = smc.number("F\(id)Mn") ?? 0
        let hi = smc.number("F\(id)Mx") ?? Double(rpm)
        let target = min(max(Double(rpm), lo), hi)
        if !isManual(id), !unlock(id) { return "macOS didn't hand over fan \(id + 1)" }
        return setTarget(id, rpm: target) ? nil : "Couldn't set fan \(id + 1)"
    }

    func setAutomatic(_ id: Int) -> String? {
        guard (0..<count).contains(id) else { return "No fan \(id + 1)" }
        if isManual(id) {
            guard setMode(id, manual: false) else { return "Couldn't give fan \(id + 1) back to macOS" }
            _ = setTarget(id, rpm: 0)
        }
        if !(0..<count).contains(where: isManual) { releaseUnlock() }
        return nil
    }

    func resetAll() -> String? {
        var failed = false
        for id in 0..<count where isManual(id) {
            if !setMode(id, manual: false) { failed = true }
            _ = setTarget(id, rpm: 0)
        }
        releaseUnlock()
        return failed ? "Couldn't give every fan back to macOS" : nil
    }

    private func releaseUnlock() {
        guard var test = smc.read("Ftst"), test.bytes[0] != 0 else { return }
        test.bytes[0] = 0
        _ = smc.writeRetrying("Ftst", test)
    }
}

// MARK: - Service

final class Service: NSObject, FanHelperProtocol, NSXPCListenerDelegate {
    private let fans: Fans?
    /// All SMC work, one request at a time.
    private let queue = DispatchQueue(label: "tuck.fanhelper")
    private var connections = 0
    private var idleExit: DispatchWorkItem?

    init(fans: Fans?) { self.fans = fans }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(FanHelper.clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: FanHelperProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self] in self?.disconnected() }
        queue.async {
            self.connections += 1
            self.idleExit?.cancel()
        }
        connection.resume()
        return true
    }

    /// Tuck went away: give the fans back to macOS, then exit (launchd restarts us on demand).
    private func disconnected() {
        queue.async {
            self.connections = max(0, self.connections - 1)
            guard self.connections == 0 else { return }
            if let e = self.fans?.resetAll() { NSLog("TuckFanHelper: \(e)") }
            let work = DispatchWorkItem { exit(0) }
            self.idleExit = work
            self.queue.asyncAfter(deadline: .now() + 10, execute: work)
        }
    }

    func version(reply: @escaping (String) -> Void) { reply(FanHelper.version) }

    /// Runs `work` on the SMC queue and replies with its error (nil = done).
    /// Not `fans?.x() ?? "No SMC"`: x returns nil on success, which ?? would turn into an error.
    private func run(_ reply: @escaping (String?) -> Void, _ work: @escaping (Fans) -> String?) {
        queue.async {
            guard let fans = self.fans else { reply("No SMC"); return }
            reply(work(fans))
        }
    }

    func setSpeed(fan: Int, rpm: Int, reply: @escaping (String?) -> Void) { run(reply) { $0.setSpeed(fan, rpm: rpm) } }
    func setAutomatic(fan: Int, reply: @escaping (String?) -> Void) { run(reply) { $0.setAutomatic(fan) } }
    func resetAll(reply: @escaping (String?) -> Void) { run(reply) { $0.resetAll() } }

    func uninstall(reply: @escaping (String?) -> Void) {
        queue.async {
            if let e = self.fans?.resetAll() { NSLog("TuckFanHelper: \(e)") }
            try? FileManager.default.removeItem(atPath: FanHelper.launchdPlist)
            try? FileManager.default.removeItem(atPath: FanHelper.installedPath)
            reply(nil)
            // Unload ourselves (this ends the process) once the reply is out.
            self.queue.asyncAfter(deadline: .now() + 0.5) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                p.arguments = ["bootout", "system/\(FanHelper.label)"]
                try? p.run()
                p.waitUntilExit()
                exit(0)
            }
        }
    }
}

let fans = SMC().map(Fans.init)
// A previous run may have ended with a fan in manual mode (crash, reboot of Tuck): start clean.
_ = fans?.resetAll()
let service = Service(fans: fans)
let listener = NSXPCListener(machServiceName: FanHelper.label)
listener.delegate = service
listener.resume()
RunLoop.main.run()
