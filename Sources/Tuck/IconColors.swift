import AppKit

/// The colours a tile may show. Menu bar icons are mostly monochrome (drawn white in the notch);
/// colour in them usually *means* something (a green "connected" dot, a red warning, a yellow
/// battery). Allowed colour families are kept, snapped to Apple's dark-mode system tones so they
/// sit well on the black notch; any other colour (wallpaper tint, logos) is drawn white.
enum IconColor: String, CaseIterable {
    case red, orange, yellow, green, blue, purple, pink

    var title: String { rawValue.capitalized }

    /// Dark-appearance system colours (systemRed, systemOrange, …).
    var rgb: (r: Float, g: Float, b: Float) {
        switch self {
        case .red: (1.000, 0.271, 0.227)    // #FF453A
        case .orange: (1.000, 0.624, 0.039) // #FF9F0A
        case .yellow: (1.000, 0.839, 0.039) // #FFD60A
        case .green: (0.188, 0.820, 0.345)  // #30D158
        case .blue: (0.039, 0.518, 1.000)   // #0A84FF
        case .purple: (0.749, 0.353, 0.949) // #BF5AF2
        case .pink: (1.000, 0.216, 0.373)   // #FF375F
        }
    }

    var nsColor: NSColor { NSColor(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: 1) }

    /// Hue in degrees → colour family.
    static func family(hue h: Float) -> IconColor {
        switch h {
        case 15..<40: .orange
        case 40..<70: .yellow
        case 70..<170: .green
        case 170..<255: .blue
        case 255..<300: .purple
        case 300..<345: .pink
        default: .red
        }
    }
}

enum IconPalette {
    private static let key = "tuck.iconColors"
    static let defaultAllowed: Set<IconColor> = [.red, .orange, .yellow, .green]

    static var allowed: Set<IconColor> {
        get {
            guard let raw = UserDefaults.standard.stringArray(forKey: key) else { return defaultAllowed }
            return Set(raw.compactMap(IconColor.init(rawValue:)))
        }
        set { UserDefaults.standard.set(IconColor.allCases.filter(newValue.contains).map(\.rawValue), forKey: key) }
    }

    /// Recolours a glyph (white + true colours, as GlyphExtractor makes it): pixels of an allowed
    /// colour family take that family's system tone, everything else becomes white. Alpha is kept.
    static func apply(_ image: NSImage, allowed: Set<IconColor>) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let w = cg.width, h = cg.height, bpr = w * 4
        var px = [UInt8](repeating: 0, count: h * bpr)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info) else { return image }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var changed = false
        for i in stride(from: 0, to: px.count, by: 4) {
            let a8 = px[i + 3]
            guard a8 > 0 else { continue }
            let a = Float(a8) / 255
            let r = Float(px[i]) / 255 / a, g = Float(px[i + 1]) / 255 / a, b = Float(px[i + 2]) / 255 / a
            let mx = max(r, g, b), mn = min(r, g, b)
            var out: (r: Float, g: Float, b: Float) = (1, 1, 1)
            if mx > 0.2, (mx - mn) / mx > 0.35 {
                let d = mx - mn
                var hue: Float = mx == r ? (g - b) / d : mx == g ? 2 + (b - r) / d : 4 + (r - g) / d
                hue *= 60; if hue < 0 { hue += 360 }
                let family = IconColor.family(hue: hue)
                if allowed.contains(family) { out = family.rgb }
            }
            let nr = UInt8(min(255, out.r * a * 255)), ng = UInt8(min(255, out.g * a * 255)), nb = UInt8(min(255, out.b * a * 255))
            if nr != px[i] || ng != px[i + 1] || nb != px[i + 2] { changed = true }
            px[i] = nr; px[i + 1] = ng; px[i + 2] = nb
        }
        guard changed, let outCtx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info),
              let made = outCtx.makeImage() else { return image }
        return NSImage(cgImage: made, size: image.size)
    }
}
