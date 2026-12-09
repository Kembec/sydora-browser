import AppKit
import Observation

/// Favicons by host: from loaded pages, cached on disk, and fetched from the
/// site itself (/favicon.ico) for pinned tabs that have not loaded yet.
@MainActor @Observable
final class FaviconStore {
    static let shared = FaviconStore()

    @ObservationIgnored private var images: [String: NSImage] = [:]
    @ObservationIgnored private var requested = Set<String>()
    /// Hosts with no icon file on disk, so a miss reads the disk once, not
    /// on every view update.
    @ObservationIgnored private var missing = Set<String>()
    /// PNG encoding and writing, off the main thread and in order.
    private static let writer = DispatchQueue(label: "FaviconStore.save", qos: .utility)
    /// Bumped whenever a host gets its first icon, so views re-read.
    private(set) var version = 0

    private let directory: URL = {
        let url = AppPaths.support.appendingPathComponent("Favicons", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func image(forURL url: String) -> NSImage? {
        guard let host = URL(string: url)?.host(), !host.isEmpty else { return nil }
        if let image = storedImage(host: host) { return image }
        fetch(host: host)
        return nil
    }

    /// Only what is already on this Mac: never a request. For icons of
    /// things the user is still typing (the command bar), so an address
    /// nobody confirmed reaches no server (PRIV-SEARCH-1).
    func localImage(forURL url: String) -> NSImage? {
        guard let host = URL(string: url)?.host(), !host.isEmpty else { return nil }
        return storedImage(host: host)
    }

    private func storedImage(host: String) -> NSImage? {
        _ = version
        if let image = images[host] {
            return image
        }
        if !missing.contains(host) {
            let file = directory.appendingPathComponent(host + ".png")
            if let image = NSImage(contentsOf: file) {
                images[host] = image
                return image
            }
            missing.insert(host)
        }
        return nil
    }

    func store(_ image: NSImage, forURL url: String) {
        guard let host = URL(string: url)?.host(), !host.isEmpty else { return }
        let known = images[host]
        guard known !== image else { return }
        images[host] = image
        missing.remove(host)
        // Open tabs show their own live favicon (Item.favicon); this store
        // serves the rest (pinned tabs not loaded yet, history rows). Only a
        // host's first icon makes every view re-read: a page that redraws
        // its icon (a badge, a counter) no longer invalidates the sidebar.
        if known == nil { version += 1 }
        save(image, host: host)
    }

    /// Encodes and writes the icon in the background; skips the write when
    /// the file already holds the same bytes.
    private func save(_ image: NSImage, host: String) {
        let file = directory.appendingPathComponent(host + ".png")
        Self.writer.async {
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { return }
            if let existing = try? Data(contentsOf: file), existing == png { return }
            try? png.write(to: file, options: .atomic)
        }
    }

    private func fetch(host: String) {
        guard !requested.contains(host) else { return }
        requested.insert(host)
        let candidates = ["https://\(host)/favicon.ico", "https://\(host)/apple-touch-icon.png"]
        Task {
            for candidate in candidates {
                guard let url = URL(string: candidate) else { continue }
                let (data, status) = await ChromiumFetch.publicResource(url)
                guard status == 200, let data, let image = NSImage(data: data), image.isValid, image.size.width > 0
                else { continue }
                images[host] = image
                missing.remove(host)
                version += 1
                save(image, host: host)
                return
            }
        }
    }
}
