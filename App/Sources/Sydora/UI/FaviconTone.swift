import AppKit

/// Sydora: a favicon drawn as the site made it can vanish on the fill under
/// it (a white icon on the light theme's selected tile). FaviconTone reads
/// the color an icon shows (the average of its opaque pixels) once per
/// image, and says which plate it needs behind it to reach 3:1 (WCAG's
/// contrast for graphics) on every fill it is drawn on.
@MainActor
enum FaviconTone {
    /// WCAG 2.2, 1.4.11 Non-text Contrast.
    static let minimumContrast = 3.0
    private final class Tone { let rgb: RGB?; init(_ rgb: RGB?) { self.rgb = rgb } }
    /// Keyed by the image object: computed once per image, dropped with it.
    private static let tones = NSCache<NSImage, Tone>()

    /// The color |image| reads as, or nil when it is (almost) transparent.
    static func color(of image: NSImage) -> RGB? {
        if let tone = tones.object(forKey: image) { return tone.rgb }
        let rgb = measure(image)
        tones.setObject(Tone(rgb), forKey: image)
        return rgb
    }

    /// The plate |image| needs behind it on |fills|, or nil when it already
    /// reaches the minimum contrast on all of them.
    static func plate(for image: NSImage, on fills: [RGB]) -> RGB? {
        guard !fills.isEmpty, let icon = color(of: image) else { return nil }
        if fills.allSatisfy({ icon.contrast(with: $0) >= minimumContrast }) { return nil }
        let dark = RGB(0.13, 0.13, 0.14)
        return icon.contrast(with: dark) >= icon.contrast(with: .white) ? dark : .white
    }

    /// Alpha-weighted average color at 16 × 16 px: a few hundred
    /// multiplications, once per image.
    private static func measure(_ image: NSImage) -> RGB? {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var r = 0.0, g = 0.0, b = 0.0, a = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            r += Double(pixels[i]); g += Double(pixels[i + 1]); b += Double(pixels[i + 2]); a += Double(pixels[i + 3])
        }
        // Premultiplied: the sums of the color channels over the sum of alpha.
        guard a > 255 * Double(side * side) * 0.05 else { return nil }
        return RGB(r / a, g / a, b / a)
    }
}
