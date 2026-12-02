import CoreGraphics
import ScreenCaptureKit

/// ScreenCaptureKit screenshots that can't crash Tuck. The async `SCScreenshotManager.captureImage`
/// methods force-unwrap the image, and on macOS 27 a capture occasionally completes with neither an
/// image nor an error (seen 2026-11-04: "Unexpectedly found nil while implicitly unwrapping" in the
/// completion handler), which brought the whole app down. These use the completion-handler forms,
/// whose image is optional, and return nil instead.
enum SafeCapture {
    static func image(filter: SCContentFilter, configuration: SCStreamConfiguration) async -> CGImage? {
        await withCheckedContinuation { (done: CheckedContinuation<CGImage?, Never>) in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, _ in
                done.resume(returning: image)
            }
        }
    }

    /// The display area `rect` (global, top-left origin), as composited on screen.
    static func image(in rect: CGRect) async -> CGImage? {
        await withCheckedContinuation { (done: CheckedContinuation<CGImage?, Never>) in
            SCScreenshotManager.captureImage(in: rect) { image, _ in
                done.resume(returning: image)
            }
        }
    }
}
