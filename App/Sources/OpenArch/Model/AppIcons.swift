import AppKit
import OpenArchLocalization

/// Dock icons to choose from: the six themes of Sydora's Kinetic mark
/// (Kinetic is the app's own), one in the color of the space you are in,
/// and a different theme each day.
enum AppIconStyle: String, CaseIterable, Identifiable {
    case kinetic, ivory, aqua, citron, outline, prism, space, daily

    var id: String { rawValue }

    /// The standard icon, the one in the app bundle.
    static let standard = AppIconStyle.kinetic

    /// The fixed themes, in the order Settings shows them and "daily" counts
    /// them (sydora/brand/icons/manifest.json).
    static let themes: [AppIconStyle] = [.kinetic, .ivory, .aqua, .citron, .outline, .prism]

    var isTheme: Bool { Self.themes.contains(self) }

    var name: String {
        switch self {
        case .kinetic: "Kinetic"
        case .ivory: "Ivory"
        case .aqua: "Aqua"
        case .citron: "Citron"
        case .outline: "Outline"
        case .prism: "Prism"
        case .space: L("Space-Farbe")
        case .daily: L("Jeden Tag")
        }
    }

    /// The icons of earlier versions (twelve arches), retired for Sydora's
    /// own mark, and the theme each one becomes: the nearest in color and
    /// mood. They are only read from the old setting, which stays as it was,
    /// so an earlier build still finds its own choice (see AppIcons.style).
    static let retired: [String: AppIconStyle] = [
        "tunnel": .kinetic, "keystone": .kinetic, "orbit": .kinetic,
        "bands": .ivory, "bauhaus": .ivory, "sidebar": .ivory,
        "origami": .aqua, "moonGate": .citron,
        "neon": .outline, "pixel": .outline,
        "dusk": .prism, "candy": .prism,
        "space": .space, "daily": .daily,
    ]
}

@MainActor
enum AppIcons {
    /// The choice. Earlier versions kept theirs in `legacyKey`; it is read
    /// once, mapped to a theme, and left untouched.
    static let key = "appIconTheme"
    static let legacyKey = "appIcon"

    static var style: AppIconStyle {
        get {
            let defaults = UserDefaults.standard
            if let value = defaults.string(forKey: key), let style = AppIconStyle(rawValue: value) { return style }
            return migrated(from: defaults.string(forKey: legacyKey))
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// The theme an earlier choice becomes; anything unknown, the standard.
    static func migrated(from legacy: String?) -> AppIconStyle {
        legacy.flatMap { AppIconStyle(rawValue: $0) ?? AppIconStyle.retired[$0] } ?? .standard
    }

    /// Once, at launch: an earlier version's choice becomes the nearest
    /// theme, written to the new key. The old key is not touched, so going
    /// back to an earlier build brings its own icon back.
    static func migrateEarlierChoice() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: key) == nil, let legacy = defaults.string(forKey: legacyKey) else { return }
        let style = migrated(from: legacy)
        defaults.set(style.rawValue, forKey: key)
        log("app icon: the earlier icon “\(legacy)” is now the theme “\(style.rawValue)”; \(legacyKey) is kept for earlier builds")
    }

    private static var spaceHex = "#7B6CF6"

    /// Picks |style|: the Dock shows it at once, and keeps it while Sydora
    /// is closed (see saveForDock).
    static func choose(_ style: AppIconStyle) {
        self.style = style
        apply()
        saveForDock()
    }

    /// At launch: the Dock icon, and the icon the Dock keeps while Sydora
    /// is closed.
    static func applyAtLaunch(spaceHex: String) {
        migrateEarlierChoice()
        self.spaceHex = spaceHex
        apply()
        saveForDock()
        // "Every day" looks again when the app comes to the front: no timer.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { _ in
            MainActor.assumeIsolated { if style == .daily { apply() } }
        }
    }

    /// The window in front changed space.
    static func spaceDidChange(_ hex: String) {
        guard hex != spaceHex else { return }
        spaceHex = hex
        if style == .space { apply() }
    }

    /// Always the chosen image, the standard one too: with none set, macOS
    /// draws what its icon cache keeps for the app's path, which after an
    /// update can still be the previous build's icon (the Dock, the
    /// onboarding's and About's NSApp.applicationIconImage).
    private static func apply() {
        NSApp.applicationIconImage = image(for: style)
    }

    /// Where the Dock's plug-in (Sources/OpenArchDockTile) finds the icon to
    /// show while Sydora is closed. Written for the standard icon too: none
    /// would leave the Dock to the icon cache, as stale as above.
    static var dockIconFile: URL {
        AppPaths.support.appendingPathComponent("DockIcon.png")
    }

    /// For "Every day": every theme as <n>.png, numbered as design(for:)
    /// counts the days, so the plug-in shows the day's own while Sydora is
    /// closed, a new one each day.
    static var dailyDockIcons: URL {
        AppPaths.support.appendingPathComponent("DockIcons", isDirectory: true)
    }

    /// The icon the Dock shows last stays there after Sydora quits: the
    /// Dock's plug-in draws it. The app bundle itself is never changed, so
    /// its signature stays intact.
    static func saveForDock(_ style: AppIconStyle = style) {
        let files = FileManager.default
        if style == .daily {
            try? files.removeItem(at: dockIconFile)
            saveDailyDockIcons()
        } else {
            try? files.removeItem(at: dailyDockIcons)
            writePNG(of: style, pixels: 512, to: dockIconFile)
        }
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(Brand.dockIconChanged), object: nil, deliverImmediately: true)
    }

    /// Written once per build and set of themes, not at every quit.
    private static func saveDailyDockIcons() {
        let folder = dailyDockIcons
        let stampFile = folder.appendingPathComponent("designs")
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let stamp = build + " " + dailyDesigns.map(\.rawValue).joined(separator: ",")
        guard (try? String(contentsOf: stampFile, encoding: .utf8)) != stamp else { return }
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, design) in dailyDesigns.enumerated() {
            writePNG(of: design, pixels: 512, to: folder.appendingPathComponent("\(index).png"))
        }
        try? stamp.write(to: stampFile, atomically: true, encoding: .utf8)
    }

    /// Earlier versions put the chosen icon on the app in Finder. That adds
    /// a file and Finder information to the bundle and breaks its signature
    /// (1Password, for one, then no longer trusts the browser), so it comes
    /// off again.
    static func repairBundle() {
        let path = Bundle.main.bundlePath
        let iconFile = path + "/Icon\r"
        let hasFinderInfo = getxattr(path, "com.apple.FinderInfo", nil, 0, 0, 0) >= 0
        guard FileManager.default.fileExists(atPath: iconFile) || hasFinderInfo else { return }
        NSWorkspace.shared.setIcon(nil, forFile: path, options: [])
        try? FileManager.default.removeItem(atPath: iconFile)
        removexattr(path, "com.apple.FinderInfo", 0)
        log("removed the custom icon from the app bundle, which broke its signature")
    }

    /// The themes "Every day" goes through, one a day.
    static let dailyDesigns = AppIconStyle.themes

    /// Today's theme for "Every day". The Dock's plug-in counts the same
    /// way (OpenArchDockTile.m).
    static func design(for day: Date) -> AppIconStyle {
        let index = Calendar.current.ordinality(of: .day, in: .era, for: day) ?? 0
        return dailyDesigns[index % dailyDesigns.count]
    }

    static func image(for style: AppIconStyle, size: CGFloat = 512) -> NSImage {
        switch style {
        case .daily:
            return image(for: design(for: Date()), size: size)
        case .space:
            return spaceImage(hex: spaceHex)
        default:
            return themeImage(style) ?? NSImage()
        }
    }

    // MARK: - The themes, from the bundle

    /// Loaded once each (six at most). An .icns holds every size, 16 to
    /// 512 px, and macOS decodes only the one it draws.
    private static var themes: [AppIconStyle: NSImage] = [:]

    /// Kinetic is the app's own AppIcon.icns; the others are
    /// Resources/AppIcons/<id>.icns (scripts/make-icons.sh).
    static func themeImage(_ style: AppIconStyle) -> NSImage? {
        guard style.isTheme else { return nil }
        if let image = themes[style] { return image }
        let url = style == .standard
            ? Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            : Bundle.main.url(forResource: style.rawValue, withExtension: "icns", subdirectory: "AppIcons")
        guard let url, let image = NSImage(contentsOf: url) else { return nil }
        themes[style] = image
        return image
    }

    // MARK: - "Space color": the Kinetic mark on a tile in the space's color

    /// The last few spaces' icons, drawn when a space's color first shows up.
    private static var spaceIcons: [(hex: String, image: NSImage)] = []
    static let spaceIconLimit = 4
    static var spaceIconCount: Int { spaceIcons.count }

    static func spaceImage(hex: String) -> NSImage {
        let key = hex.uppercased()
        if let index = spaceIcons.firstIndex(where: { $0.hex == key }) {
            let entry = spaceIcons.remove(at: index)
            spaceIcons.append(entry)
            return entry.image
        }
        let image = drawSpaceIcon(hex: key, pixels: 512)
        spaceIcons.append((key, image))
        if spaceIcons.count > spaceIconLimit { spaceIcons.removeFirst(spaceIcons.count - spaceIconLimit) }
        return image
    }

    /// The tile's two colors for a space color: its hue on Kinetic's dark
    /// tile (#651020 to #270006), dark enough that the mark's citron and
    /// aqua folds stand out from it by at least 3:1 (WCAG's contrast for
    /// graphics).
    static func spaceTile(hex: String) -> (top: NSColor, bottom: NSColor) {
        let base = (NSColor(hex: hex) ?? .systemPurple).usingColorSpace(.sRGB) ?? .systemPurple
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let tint = min(0.85, saturation)
        var top = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        for step in 0...40 {
            top = NSColor(hue: hue, saturation: tint, brightness: max(0.05, 0.40 - CGFloat(step) * 0.01), alpha: 1)
            if contrast(top, markLightest) >= 3 { break }
        }
        let bottom = NSColor(hue: hue, saturation: tint, brightness: 0.15, alpha: 1)
        return (top, bottom)
    }

    /// The mark's lighter folds: aqua (#7DD6D9) is the darker of the two.
    static let markLightest = NSColor(srgbRed: 0x7D / 255, green: 0xD6 / 255, blue: 0xD9 / 255, alpha: 1)

    /// WCAG contrast ratio of two colors (1 to 21).
    static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let la = relativeLuminance(a), lb = relativeLuminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func relativeLuminance(_ color: NSColor) -> CGFloat {
        let c = color.usingColorSpace(.sRGB) ?? color
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }

    /// The Kinetic icon's own geometry (sydora/brand/icons/svg/kinetic.svg,
    /// a 1024 grid): the tile, its rim, and the mark drawn once at build
    /// time (AppIcons/kinetic-mark.png, the same grid without the tile).
    private static func drawSpaceIcon(hex: String, pixels: Int) -> NSImage {
        let colors = spaceTile(hex: hex)
        let mark = Bundle.main.url(forResource: "kinetic-mark", withExtension: "png", subdirectory: "AppIcons")
            .flatMap { NSImage(contentsOf: $0) }
        let size = CGFloat(pixels)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let bitmap, let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return NSImage() }
        bitmap.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let scale = size / 1024
        // The SVG counts y downwards; AppKit upwards. The tile is symmetric.
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * scale, y: (1024 - y) * scale) }
        let tile = NSBezierPath(roundedRect: NSRect(x: 92 * scale, y: 92 * scale, width: 840 * scale, height: 840 * scale),
                                xRadius: 197 * scale, yRadius: 197 * scale)
        tile.addClip()
        NSGradient(starting: colors.top, ending: colors.bottom)?.draw(from: point(100, 100), to: point(920, 940), options: [])
        let rim = NSBezierPath(roundedRect: NSRect(x: 94 * scale, y: 94 * scale, width: 836 * scale, height: 836 * scale),
                               xRadius: 195 * scale, yRadius: 195 * scale)
        rim.lineWidth = 4 * scale
        NSColor.white.withAlphaComponent(0.12).setStroke()
        rim.stroke()
        mark?.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(bitmap)
        return image
    }

    // MARK: - Files

    /// The standard icon as an .iconset and a 512 px icon.png, from the
    /// bundle: `Sydora --export-icons <folder>`.
    static func exportIcons(to folder: URL) {
        let iconset = folder.appendingPathComponent("AppIcon.iconset")
        try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
                writePNG(of: .standard, pixels: points * scale, to: iconset.appendingPathComponent(name))
            }
        }
        writePNG(of: .standard, pixels: 512, to: folder.appendingPathComponent("icon.png"))
    }

    private static func writePNG(of style: AppIconStyle, pixels: Int, to url: URL) {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
        bitmap.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image(for: style, size: CGFloat(pixels)).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        // Whole or not at all: the Dock's plug-in may read it at any time.
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url, options: .atomic)
    }
}
