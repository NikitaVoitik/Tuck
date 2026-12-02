import AppKit
import CoreMedia
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Test hook: records the top of the screen (menu bar + notch panel) to numbered PNGs, with the
/// real cursor position logged per frame, so behaviour can be checked frame by frame.
/// Triggered via the debug distributed notification: `record <dir> <seconds>`.
final class DebugRecorder: NSObject, SCStreamOutput, @unchecked Sendable {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "tuck.debug.recorder")
    private var dir: URL = URL(fileURLWithPath: "/tmp")
    private var index = 0
    private var log: FileHandle?
    private var start = Date()

    static let region = CGRect(x: 0, y: 0, width: 1800, height: 260) // AX points

    func start(dir path: String, seconds: Double) async {
        await stop()
        dir = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("frames.csv").path, contents: Data("frame,t,epoch,cx,cy\n".utf8))
        log = try? FileHandle(forWritingTo: dir.appendingPathComponent("frames.csv"))
        log?.seekToEndOfFile()
        index = 0
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { dlog("record: \(error) (screen recording preflight=\(CGPreflightScreenCaptureAccess()))"); return }
        guard let display = content.displays.first else { dlog("record: no display"); return }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = Self.region
        config.width = Int(Self.region.width * 2)
        config.height = Int(Self.region.height * 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = true
        config.queueDepth = 8
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
        } catch { dlog("record: \(error)"); return }
        stream = s
        start = Date()
        dlog("record: started → \(path) for \(seconds)s")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            await self?.stop()
        }
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
        queue.sync { try? log?.close(); log = nil }
        dlog("record: stopped after \(index) frames")
        FileManager.default.createFile(atPath: dir.appendingPathComponent("done").path, contents: nil)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let cursor = CGEvent(source: nil)?.location ?? .zero
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = Self.ciContext.createCGImage(ci, from: ci.extent) else { return }
        let name = String(format: "f%05d.png", index)
        let url = dir.appendingPathComponent(name) as CFURL
        if let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
        let line = String(format: "%d,%.4f,%.4f,%.1f,%.1f\n", index, Date().timeIntervalSince(start), Date().timeIntervalSince1970, cursor.x, cursor.y)
        log?.write(Data(line.utf8))
        index += 1
    }

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
}
