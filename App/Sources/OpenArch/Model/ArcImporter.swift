import Foundation
import OpenArchLocalization

/// Reads Arc's sidebar (StorableSidebar.json: spaces, favorites, pinned
/// folders, today tabs, split views) into OpenArch's library format. This is
/// the user's own data in a plain JSON file; nothing of Arc itself is used.
enum ArcImporter {
    /// Arc's folder, or SYDORA_ARC_SOURCE: a copy of it elsewhere (a backup,
    /// or Arc's folder from another Mac), with StorableSidebar.json and
    /// "User Data" in it. Every reader of Arc's files goes through this.
    static let folder: URL = {
        if let custom = ProcessInfo.processInfo.environment["SYDORA_ARC_SOURCE"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Arc", isDirectory: true)
    }()
    static let sidebarURL = folder.appendingPathComponent("StorableSidebar.json")
    static let userData = folder.appendingPathComponent("User Data", isDirectory: true)
    /// The name Arc gives the hidden profile of its own (info_cache).
    static let systemProfileName = "__ARC_SYSTEM_PROFILE"

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: sidebarURL.path)
    }

    struct Summary {
        var spaces = 0
        var favorites = 0
        var pinned = 0
        var folders = 0
        var today = 0
        var archived = 0
        /// Each Arc profile's OpenArch directory, by Arc's key ("default" or
        /// its directory). Kept in the settings, so the next import puts the
        /// profile in the same place, and used for the full import.
        var profileDirectories: [String: String] = [:]
        /// Arc's choices that have a setting here (nil: Arc did not say).
        var linksInLittleArc: Bool?
        var sidebarWidth: Double?

        /// Carries the profile directories and Arc's choices over.
        func apply(to settings: inout Settings) {
            settings.arcProfiles = (settings.arcProfiles ?? [:]).merging(profileDirectories) { $1 }
            if let linksInLittleArc { settings.linksInLittleOpenArch = linksInLittleArc }
            if let sidebarWidth { settings.sidebarWidth = sidebarWidth }
        }
    }

    enum ImportError: LocalizedError {
        case unreadable, unexpectedFormat
        var errorDescription: String? {
            switch self {
            case .unreadable: "Arcs Sidebar-Datei konnte nicht gelesen werden."
            case .unexpectedFormat: "Arcs Sidebar-Datei hat ein unbekanntes Format."
            }
        }
    }

    /// |known|: the directory of each Arc profile imported before, by Arc's
    /// key (Settings.arcProfiles); it keeps it, and its logins. Libraries
    /// from before that was kept are matched by the old profile name
    /// ("Arc – Profile 4") in |currentProfiles|, OpenArch's profiles now,
    /// directory by name. Any other Arc profile gets a directory no profile
    /// has used. Arc's own profile goes into |defaultDirectory| ("Default",
    /// or a fresh one the onboarding fills with Arc's logins while Chromium
    /// runs). Profiles are named as in Arc (Local State). Arc's other files
    /// are read from beside |url|: its archive, link routing and windows.
    static func load(from url: URL = sidebarURL, known: [String: String] = [:], currentProfiles: [String: String] = [:],
                     defaultDirectory: String = "Default") throws -> (LibraryData, Summary) {
        guard let raw = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else { throw ImportError.unreadable }
        guard let sidebar = root["sidebar"] as? [String: Any],
              let containers = sidebar["containers"] as? [Any],
              let main = containers.compactMap({ $0 as? [String: Any] }).first(where: { $0["items"] != nil })
        else { throw ImportError.unexpectedFormat }

        // Arc encodes dictionaries as flat [key, value, key, value] arrays.
        let items = pairs(main["items"]).compactMap { $0.value as? [String: Any] }
        var byID: [String: [String: Any]] = [:]
        for item in items {
            if let id = item["id"] as? String { byID[id] = item }
        }
        let spaceObjects = pairs(main["spaces"]).compactMap { $0.value as? [String: Any] }
        let topApps = pairs(main["topAppsContainerIDs"])

        let folder = url.deletingLastPathComponent()
        let arcNames = profileNames(userData: folder.appendingPathComponent("User Data"))
        var summary = Summary()
        var profiles: [ProfileData] = []

        func profileID(for arcProfile: Any?) -> String {
            let key = profileKey(arcProfile)
            if let existing = summary.profileDirectories[key] { return existing }
            let legacyName = key == "default" ? L("Persönlich") : L("Arc – %@", key)
            let name = arcNames[key == "default" ? "Default" : key] ?? legacyName
            let taken = Set(profiles.map(\.id)).union([defaultDirectory])
            let kept = known[key] ?? currentProfiles[legacyName]
            let id = if key == "default" {
                defaultDirectory
            } else if let kept, kept != "Default", !taken.contains(kept) {
                kept
            } else {
                AppPaths.unusedProfileDirectory(besides: taken.union(currentProfiles.values).union(known.values))
            }
            profiles.append(ProfileData(id: id, name: name, favorites: []))
            summary.profileDirectories[key] = id
            return id
        }

        func convert(_ id: String) -> ItemData? {
            guard let item = byID[id], let data = item["data"] as? [String: Any] else { return nil }
            let childIDs = item["childrenIds"] as? [String] ?? []
            let title = item["title"] as? String
            let uuid = UUID(uuidString: id) ?? UUID()
            if let tab = data["tab"] as? [String: Any] {
                guard let url = tab["savedURL"] as? String, !url.isEmpty else { return nil }
                let lastActive = (tab["timeLastActiveAt"] as? Double).map(Date.init(timeIntervalSinceReferenceDate:))
                return ItemData(id: uuid, kind: .tab, title: tab["savedTitle"] as? String ?? "", url: url,
                                customTitle: title, lastActiveAt: lastActive)
            }
            if let list = data["list"] as? [String: Any] {
                summary.folders += 1
                let iconType = (list["customInfo"] as? [String: Any])?["iconType"]
                let folderIcon = iconType.map { icon(from: $0) }.flatMap { $0 == "circle.fill" ? nil : $0 }
                return ItemData(id: uuid, kind: .folder, customTitle: title ?? "Ordner",
                                children: childIDs.compactMap { convert($0) }, isExpanded: false, icon: folderIcon)
            }
            if let split = data["splitView"] as? [String: Any] {
                let children = childIDs.compactMap { convert($0) }.filter { $0.kind == .tab }
                guard children.count > 1 else { return children.first }
                let factors = pairs(split["itemWidthFactors"])
                var fractions = children.map { child in
                    factors.first { ($0.key as? String) == child.id.uuidString }?.value as? Double ?? 1
                }
                let total = fractions.reduce(0, +)
                fractions = fractions.map { $0 / max(total, 0.01) }
                // Arc's "vertical" layout puts the tabs one above the other.
                return ItemData(id: uuid, kind: .split, customTitle: title, children: children,
                                splitFractions: fractions,
                                splitStacked: split["layoutOrientation"] as? String == "vertical" ? true : nil)
            }
            return nil
        }

        var spaces: [SpaceData] = []
        // The Macs Arc's spaces are on; favorites of another Mac's profile
        // (Arc syncs the favorites) have nothing here.
        var machines = Set<String>()
        for space in spaceObjects {
            if let profile = space["profile"], let machine = findString(in: profile, key: "machineID") { machines.insert(machine) }
            guard let id = space["id"] as? String else { continue }
            let containerIDs = pairs(space["containerIDs"])
            let pinnedID = containerIDs.first { ($0.key as? String) == "pinned" }?.value as? String
            let todayID = containerIDs.first { ($0.key as? String) == "unpinned" }?.value as? String
            let pinned = (pinnedID.flatMap { byID[$0]?["childrenIds"] as? [String] } ?? []).compactMap { convert($0) }
            // Today tabs count as just used, or auto-archiving would take
            // them away on first launch.
            let today = (todayID.flatMap { byID[$0]?["childrenIds"] as? [String] } ?? []).compactMap { convert($0) }
                .map(markActive)
            let info = space["customInfo"] as? [String: Any]
            // No theme in Arc is Arc's default: neutral, following the Mac.
            let theme = theme(from: info?["windowTheme"]) ?? ArcImporter.neutralTheme
            spaces.append(SpaceData(
                id: UUID(uuidString: id) ?? UUID(),
                name: space["title"] as? String ?? "Space",
                icon: icon(from: info?["iconType"]),
                colorHex: theme.colors[0],
                profileID: profileID(for: space["profile"]),
                pinned: pinned,
                today: today,
                theme: theme))
            summary.spaces += 1
            summary.pinned += pinned.reduce(0) { $0 + tabCount($1) }
            summary.today += today.reduce(0) { $0 + tabCount($1) }
        }
        guard !spaces.isEmpty else { throw ImportError.unexpectedFormat }

        for (arcProfile, containerID) in topApps {
            guard let containerID = containerID as? String,
                  let childIDs = byID[containerID]?["childrenIds"] as? [String],
                  // Only profiles a space uses: no empty profile for
                  // favorites alone.
                  let id = summary.profileDirectories[profileKey(arcProfile)] else { continue }
            if let machine = findString(in: arcProfile, key: "machineID"), !machines.isEmpty, !machines.contains(machine) {
                continue
            }
            let favorites = childIDs.compactMap { convert($0) }.filter { $0.kind == .tab }
            if let index = profiles.firstIndex(where: { $0.id == id }) {
                profiles[index].favorites = favorites
                summary.favorites += favorites.count
            }
        }

        var data = LibraryData(profiles: profiles, spaces: spaces)
        data.archive = archive(in: folder.appendingPathComponent("StorableArchiveItems.json"),
                               spaces: Set(spaces.map(\.id)))
        summary.archived = data.archive?.count ?? 0
        summary.linksInLittleArc = linksInLittleArc(folder.appendingPathComponent("StorableLinkRouting.json"))
        let windows = self.windows(folder.appendingPathComponent("StorableWindows.json"))
        summary.sidebarWidth = windows.sidebarWidth
        if let focused = windows.focusedSpace, spaces.contains(where: { $0.id == focused }) {
            data.selectedSpaceID = focused
        }
        return (data, summary)
    }

    // MARK: Arc's other files

    /// Arc's profiles by directory, with the names Arc shows (Local State's
    /// info_cache); its own hidden profile is "__ARC_SYSTEM_PROFILE".
    static func profileNames(userData: URL = userData) -> [String: String] {
        guard let raw = try? Data(contentsOf: userData.appendingPathComponent("Local State")),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let cache = (root["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [:] }
        var names: [String: String] = [:]
        for (directory, info) in cache {
            if let name = (info as? [String: Any])?["name"] as? String, !name.isEmpty { names[directory] = name }
        }
        return names
    }

    /// The newest of Arc's archived tabs (StorableArchiveItems.json, items
    /// as [id, item, …]; archivedAt in seconds since 2001), newest first, as
    /// many as OpenArch's archive keeps. A tab keeps its space if it came.
    /// Whole seconds, as Library.json keeps them, so a second import finds
    /// the same entries (Library.replace merges by address and time).
    static func archive(in url: URL, spaces: Set<UUID>) -> [ArchivedTab] {
        guard let raw = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return [] }
        let tabs: [ArchivedTab] = pairs(root["items"]).compactMap { pair in
            guard let entry = pair.value as? [String: Any], let archivedAt = number(entry["archivedAt"]),
                  let item = entry["sidebarItem"] as? [String: Any],
                  let tab = (item["data"] as? [String: Any])?["tab"] as? [String: Any],
                  let url = tab["savedURL"] as? String, !url.isEmpty else { return nil }
            let space = ((entry["source"] as? [String: Any])?["space"] as? [String: Any])?["_0"] as? String
            let title = item["title"] as? String ?? tab["savedTitle"] as? String ?? ""
            return ArchivedTab(title: title, url: url, date: Date(timeIntervalSinceReferenceDate: archivedAt.rounded(.down)),
                               spaceID: space.flatMap(UUID.init(uuidString:)).flatMap { spaces.contains($0) ? $0 : nil })
        }
        return Array(tabs.sorted { $0.date > $1.date }.prefix(Library.archiveLimit))
    }

    /// Where Arc sends links from other apps when no rule matches
    /// (StorableLinkRouting.json): Little Arc, or a space.
    private static func linksInLittleArc(_ url: URL) -> Bool? {
        guard let raw = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let destination = root["defaultDestination"] as? [String: Any] else { return nil }
        if destination["littleArc"] != nil { return true }
        if destination["space"] != nil { return false }
        return nil
    }

    /// The sidebar's width and the space shown last (StorableWindows.json).
    private static func windows(_ url: URL) -> (sidebarWidth: Double?, focusedSpace: UUID?) {
        guard let raw = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return (nil, nil) }
        let window = (root["windows"] as? [Any])?.first as? [String: Any]
        let width = number((root["sidebarViewPreferences"] as? [String: Any])?["sidebarWidth"]) ?? number(window?["sidebarWidth"])
        let focused = (root["lastFocusedSpaceID"] as? String ?? window?["focusedSpaceID"] as? String).flatMap(UUID.init(uuidString:))
        // The widths OpenArch's sidebar can be dragged to.
        return (width.map { min(max($0, 200), 440) }, focused)
    }

    // MARK: Helpers

    private static func pairs(_ value: Any?) -> [(key: Any, value: Any)] {
        guard let array = value as? [Any] else { return [] }
        return stride(from: 0, to: array.count - 1, by: 2).map { (array[$0], array[$0 + 1]) }
    }

    private static func profileKey(_ profile: Any?) -> String {
        guard let dict = profile as? [String: Any] else { return "default" }
        if dict["default"] != nil { return "default" }
        if let name = findString(in: dict, key: "directoryBasename") { return name }
        return "custom"
    }

    private static func findString(in value: Any, key: String) -> String? {
        if let dict = value as? [String: Any] {
            if let string = dict[key] as? String { return string }
            for nested in dict.values {
                if let found = findString(in: nested, key: key) { return found }
            }
        } else if let array = value as? [Any] {
            for nested in array {
                if let found = findString(in: nested, key: key) { return found }
            }
        }
        return nil
    }

    private static func markActive(_ item: ItemData) -> ItemData {
        var item = item
        item.lastActiveAt = Date()
        item.children = item.children?.map(markActive)
        return item
    }

    private static func tabCount(_ item: ItemData) -> Int {
        item.kind == .tab ? 1 : (item.children ?? []).reduce(0) { $0 + tabCount($1) }
    }

    /// Arc icons are either emoji or names from Arc's own icon set; the
    /// common ones map to SF Symbols.
    private static func icon(from iconType: Any?) -> String {
        guard let dict = iconType as? [String: Any] else { return "circle.fill" }
        for value in dict.values {
            if let string = value as? String, string.count == 1, string.unicodeScalars.first?.properties.isEmoji == true {
                return string
            }
        }
        let names: [String: String] = [
            "server": "server.rack", "flash": "bolt.fill", "star": "star.fill", "heart": "heart.fill",
            "home": "house.fill", "house": "house.fill", "briefcase": "briefcase.fill", "book": "book.fill",
            "code": "chevron.left.forwardslash.chevron.right", "music": "music.note", "bolt": "bolt.fill",
            "globe": "globe", "person": "person.fill", "gamecontroller": "gamecontroller.fill",
            "cart": "cart.fill", "folder": "folder.fill", "leaf": "leaf.fill", "flame": "flame.fill",
            "moon": "moon.fill", "sun": "sun.max.fill", "cloud": "cloud.fill", "camera": "camera.fill",
            "paintbrush": "paintbrush.fill", "terminal": "terminal.fill", "graduationcap": "graduationcap.fill",
        ]
        if let name = dict["icon"] as? String {
            return names[name] ?? "circle.fill"
        }
        return "circle.fill"
    }

    /// A space's theme as Arc keeps it (customInfo.windowTheme): under
    /// background.single, a `blendedSingleColor` (one color) or a
    /// `blendedGradient` (baseColors, then overlayColors), each with
    /// modifiers.intensityFactor and noiseFactor, and translucencyStyle light
    /// or dark. Arc wraps values in {"_0": …}. Older files only have
    /// primaryColorPalette.midTone, which becomes a single color.
    static func theme(from windowTheme: Any?) -> ThemeData? {
        guard let windowTheme = windowTheme as? [String: Any] else { return nil }
        if let (kind, style) = find(["blendedGradient", "blendedSingleColor"], in: windowTheme["background"]) {
            let node = unwrap(style)
            var colors: [String] = []
            if kind == "blendedGradient" {
                colors = list(node["baseColors"]).compactMap(hex) + list(node["overlayColors"]).compactMap(hex)
            } else if let single = hex(node["color"]) ?? hex(node) {
                colors = [single]
            }
            let modifiers = unwrap(node["modifiers"])
            if !colors.isEmpty {
                return ThemeData(colors: Array(colors.prefix(ThemeData.maxColors)),
                                 intensity: number(modifiers["intensityFactor"]) ?? ThemeData.defaultIntensity,
                                 grain: number(modifiers["noiseFactor"]) ?? 0,
                                 appearance: appearance(node["translucencyStyle"] ?? modifiers["translucencyStyle"]))
            }
        }
        let palette = unwrap(windowTheme["primaryColorPalette"])
        guard let mid = hex(palette["midTone"]) else { return nil }
        // A gray palette with no background color is Arc's gray/black theme:
        // near black in dark mode, light gray in light mode (its
        // semanticColorPalette backgrounds are 0 and 0.9), not a gray tint.
        if let rgb = RGB(hex: mid), max(rgb.r, rgb.g, rgb.b) - min(rgb.r, rgb.g, rgb.b) < 0.02 {
            return neutralTheme
        }
        return ThemeData(hex: mid)
    }

    /// Arc's neutral theme (no color, or the gray swatch): over black or
    /// white at a low intensity, so about #262626 in dark mode and #E4E4E4
    /// in light mode, following the Mac like Arc.
    static let neutralTheme = ThemeData(colors: ["#969696"], intensity: 0.1, grain: 0, appearance: .auto)

    /// {"_0": x} → x, however deep.
    private static func unwrap(_ value: Any?) -> [String: Any] {
        var dict = value as? [String: Any] ?? [:]
        while dict.count == 1, let inner = dict["_0"] as? [String: Any] { dict = inner }
        return dict
    }

    private static func list(_ value: Any?) -> [Any] {
        if let array = value as? [Any] { return array }
        return []
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    /// {red, green, blue} from 0 to 1 (extended sRGB may go beyond), or
    /// such a color under "color".
    private static func hex(_ value: Any?) -> String? {
        let dict = unwrap(value)
        if dict["red"] == nil, let inner = dict["color"] { return hex(inner) }
        guard let red = number(dict["red"]), let green = number(dict["green"]), let blue = number(dict["blue"]) else { return nil }
        return RGB(red, green, blue).hex
    }

    private static func appearance(_ value: Any?) -> ThemeAppearance {
        let label = (value as? String) ?? (value as? [String: Any])?.keys.first ?? ""
        if label.lowercased().contains("dark") { return .dark }
        if label.lowercased().contains("light") { return .light }
        return .auto
    }

    /// The first of |keys| found, depth first, with its value.
    private static func find(_ keys: [String], in value: Any?, depth: Int = 0) -> (String, Any)? {
        guard depth < 12 else { return nil }
        if let dict = value as? [String: Any] {
            for key in keys { if let found = dict[key] { return (key, found) } }
            for key in dict.keys.sorted() {
                if let found = find(keys, in: dict[key], depth: depth + 1) { return found }
            }
        } else if let array = value as? [Any] {
            for element in array {
                if let found = find(keys, in: element, depth: depth + 1) { return found }
            }
        }
        return nil
    }
}
