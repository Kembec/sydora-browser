import Foundation

/// Sydora: Chromium's own session files ("Sessions", "Current Session", …)
/// in each profile, cleared before Chromium starts.
///
/// Sydora keeps its tabs itself (the library); Chromium's session is never
/// read by it. But with --restore-last-session (kept for the session
/// cookies, main.swift) Chromium restores that session into a profile's
/// first window (SessionService::RestoreIfNecessary), and every tab it opens
/// by itself becomes a sidebar tab (OACPane.externalTabHandler): each launch
/// added the last session's tabs again. With no session files Chromium
/// restores nothing (SessionRestoreImpl: no windows, no new tab).
enum ChromeSessionFiles {
    static let names = ["Sessions", "Current Session", "Current Tabs", "Last Session", "Last Tabs"]

    /// Removes them from every profile folder (one with a Preferences file)
    /// under |userData|; returns how many entries were removed.
    @discardableResult
    static func clear(in userData: URL) -> Int {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: userData, includingPropertiesForKeys: [.isDirectoryKey]) else { return 0 }
        var removed = 0
        for folder in folders where fm.fileExists(atPath: folder.appendingPathComponent("Preferences").path) {
            for name in names {
                let entry = folder.appendingPathComponent(name)
                if fm.fileExists(atPath: entry.path), (try? fm.removeItem(at: entry)) != nil { removed += 1 }
            }
        }
        return removed
    }
}
