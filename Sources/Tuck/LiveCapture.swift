import AppKit
import CoreImage
import CoreMedia
import CryptoKit
import ScreenCaptureKit

/// Turns a crop of the (translucent) menu bar into a clean glyph on a transparent background:
/// the background colour is estimated from the crop's border, and pixels are kept in proportion
/// to how much they differ from it (in brightness or in colour, so a green dot on a blue sky
/// isn't lost). Each kept pixel's own colour is recovered by un-blending the background; nearly
/// grey ones become white so they read on the black notch. Colourful ones keep their true colour,
/// and IconPalette decides at display time which colours are shown.
enum GlyphExtractor {
    /// - Parameter rejectTruncated: return nil when the glyph touches the crop's left or right
    ///   edge, i.e. the crop cut through an icon (it moved since its position was read).
    static func extract(_ image: CGImage, rejectTruncated: Bool = false) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 2, h > 2 else { return nil }
        let bytesPerRow = w * 4
        var src = [UInt8](repeating: 0, count: h * bytesPerRow)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &src, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: cs, bitmapInfo: info) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var border: [[Float]] = [[], [], []]
        func addBorder(_ i: Int) { for c in 0..<3 { border[c].append(Float(src[i + c]) / 255) } }
        for x in 0..<w { addBorder(x * 4); addBorder((h - 1) * bytesPerRow + x * 4) }
        for y in 0..<h { addBorder(y * bytesPerRow); addBorder(y * bytesPerRow + (w - 1) * 4) }
        let bgc = border.map { $0.sorted()[$0.count / 2] } // per-channel median
        let bg = 0.2126 * bgc[0] + 0.7152 * bgc[1] + 0.0722 * bgc[2]

        var out = [UInt8](repeating: 0, count: h * bytesPerRow)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = y * bytesPerRow + x * 4
                let r = Float(src[i]) / 255, g = Float(src[i + 1]) / 255, b = Float(src[i + 2]) / 255
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let dr = r - bgc[0], dg = g - bgc[1], db = b - bgc[2]
                let colourDistance = (dr * dr + dg * dg + db * db).squareRoot() / 1.732
                let d = max(abs(l - bg), colourDistance)
                let t = min(max((d - 0.08) / 0.30, 0), 1)
                let a = t * t * (3 - 2 * t)
                guard a > 0.02 else { continue }
                // Un-blend: pixel = a·fg + (1−a)·bg.
                let fr = min(max((r - (1 - a) * bgc[0]) / a, 0), 1)
                let fg = min(max((g - (1 - a) * bgc[1]) / a, 0), 1)
                let fb = min(max((b - (1 - a) * bgc[2]) / a, 0), 1)
                let mx = max(fr, fg, fb), mn = min(fr, fg, fb)
                let sat = mx > 0 ? (mx - mn) / mx : 0
                let (cr, cg, cb): (Float, Float, Float) = sat > 0.35 && mx > 0.2 ? (fr, fg, fb) : (1, 1, 1)
                out[i] = UInt8(cr * a * 255); out[i + 1] = UInt8(cg * a * 255)
                out[i + 2] = UInt8(cb * a * 255); out[i + 3] = UInt8(a * 255)
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        guard let outCtx = CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: cs, bitmapInfo: info),
              let full = outCtx.makeImage() else { return nil }
        if rejectTruncated, minX == 0 || maxX == w - 1 { return nil }
        // Trim only horizontally: every glyph keeps the full icon band's height, so tiles draw
        // them all at the same scale and a changing value ("62°" → "45%") never changes size.
        let crop = CGRect(x: max(0, minX - 1), y: 0, width: min(w, maxX - minX + 3), height: h)
        return full.cropping(to: crop) ?? full
    }
}

/// Glyph cache: in-memory plus a small PNG per item on disk, so the notch has real icons
/// immediately after launch even before anything has been revealed.
@MainActor
final class GlyphStore {
    private var memory: [String: NSImage] = [:]
    private let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("Tuck/Glyphs2", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func file(_ id: String) -> URL {
        let h = SHA256.hash(data: Data(id.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(h + ".png")
    }

    /// Menu bar icons are at least ~10 pt in each direction; anything thinner is a bad grab
    /// (an edge of the chevron, a half-drawn icon) and the tile's fallback symbol is better.
    static func plausible(_ img: NSImage) -> Bool { img.size.width >= 6 && img.size.height >= 8 }

    func glyph(_ id: String) -> NSImage? {
        if let m = memory[id] { return m }
        guard let img = NSImage(contentsOf: file(id)) else { return nil }
        guard Self.plausible(img) else { try? FileManager.default.removeItem(at: file(id)); return nil }
        memory[id] = img
        return img
    }

    func store(_ img: NSImage, for id: String, persist: Bool) {
        guard Self.plausible(img) else { return }
        memory[id] = img
        guard persist, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: file(id))
    }
}

/// Streams the menu bar strip where tucked items are (temporarily) drawn, and slices it per item.
/// Only runs while the notch is open; our own windows are excluded from the capture.
final class LiveMenuBarStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Target: Sendable { let id: String; let frame: CGRect } // AX/global coords (points)

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "tuck.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var targets: [Target] = []
    private var sourceRect: CGRect = .zero // in display-local points
    private var displayOrigin: CGPoint = .zero
    private var lastEmit: [String: Int] = [:]
    var onGlyphs: (@Sendable ([String: CGImage]) -> Void)?

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Icons move while streaming (a value changes width and MenuBarAgent re-lays out the strip),
    /// so the caller keeps the crop positions current from the slot layout.
    func update(targets: [Target]) { lock.withLock { self.targets = targets } }

    /// - Parameter region: the area to stream (AX coords): the whole overflow strip plus room to
    ///   grow, so moving icons never need a restart.
    func start(targets: [Target], region: CGRect, fps: Int = 10) async {
        await stop()
        guard Self.hasPermission, !targets.isEmpty else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let union = region
            guard let display = content.displays.first(where: { $0.frame.intersects(union) }) ?? content.displays.first else { return }
            let mine = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingWindows: mine)

            let local = union.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY).insetBy(dx: -2, dy: -2)
            let scale = CGFloat(filter.pointPixelScale)
            let config = SCStreamConfiguration()
            config.sourceRect = local
            config.width = Int(local.width * scale)
            config.height = Int(local.height * scale)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.queueDepth = 3
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.capturesAudio = false

            lock.withLock {
                self.targets = targets
                self.sourceRect = local
                self.displayOrigin = display.frame.origin
                self.lastEmit = [:]
            }
            let s = SCStream(filter: filter, configuration: config, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            stream = s
        } catch {
            NSLog("Tuck: capture start failed: \(error)")
        }
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Tuck: capture stopped: \(error)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }

        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        guard let frame = Self.ciContext.createCGImage(ci, from: ci.extent) else { return }

        let (targets, rect, origin) = lock.withLock { (self.targets, self.sourceRect, self.displayOrigin) }
        let sx = CGFloat(frame.width) / rect.width
        let sy = CGFloat(frame.height) / rect.height
        var out: [String: CGImage] = [:]
        for t in targets {
            let local = t.frame.offsetBy(dx: -origin.x - rect.minX, dy: -origin.y - rect.minY)
            let px = CGRect(x: local.minX * sx, y: local.minY * sy, width: local.width * sx, height: local.height * sy).integral
            guard px.minX >= 0, px.maxX <= CGFloat(frame.width), let crop = frame.cropping(to: px) else { continue }
            // Skip work when the pixels didn't change since the last frame.
            let sig = Self.signature(crop)
            if lock.withLock({ lastEmit[t.id] }) == sig { continue }
            // A crop that cuts through an icon (it moved after its position was read) is
            // skipped; the tile keeps its last good image until the next frame.
            guard let g = GlyphExtractor.extract(crop, rejectTruncated: true) else { continue }
            lock.withLock { lastEmit[t.id] = sig }
            out[t.id] = g
        }
        if !out.isEmpty { onGlyphs?(out) }
    }

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Cheap content hash of a small image (sampled pixels).
    private static func signature(_ img: CGImage) -> Int {
        guard let data = img.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return 0 }
        let n = CFDataGetLength(data)
        var h = Hasher()
        var i = 0
        let step = max(4, n / 512)
        while i < n { h.combine(p[i]); i += step }
        return h.finalize()
    }
}

extension NSImage {
    convenience init(glyph: CGImage, scale: CGFloat) {
        self.init(cgImage: glyph, size: NSSize(width: CGFloat(glyph.width) / scale, height: CGFloat(glyph.height) / scale))
    }
}
