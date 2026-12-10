import Foundation
import SQLite3
import SydoraIntegrations

/// Pages visited, for the command bar. Chromium keeps its own full history
/// per profile (chrome://history); this is a small index Sydora can search
/// instantly.
///
/// Sydora: one index per profile (sydora/docs/IDENTITY-ISOLATION.md). A
/// page is recorded under the profile (Chromium directory) whose tab
/// visited it, and every read names the profile it reads for; reading
/// across profiles is a separate, explicit scope (`.allProfiles`), used
/// only when the user turned it on. Private windows record nothing and
/// read nothing. The index that existed before was shared by every
/// profile: its pages are moved to the profile whose Chromium history
/// has them (attributeLegacyVisits); pages no profile can be shown to
/// have visited stay apart, unread, until the user adopts or deletes them.
@MainActor
final class History {
    struct Entry: Hashable {
        var url: String
        var title: String
        var visitCount: Int
        var lastVisit: Date
        /// The profile (Chromium directory name) the page was visited in.
        var profile: String
    }

    /// Whose pages a read sees.
    enum Scope: Hashable {
        /// One profile's pages; "" (a private window) sees none.
        case profile(String)
        /// Every profile's pages: only when the user chose it.
        case allProfiles
    }

    /// 1: pages are kept per profile; the old shared table is
    /// legacy_visits. 2: legacy pages were attributed (what could be).
    static let schemaVersion = 2

    nonisolated(unsafe) private var db: OpaquePointer?
    /// Recent search results by scope and query, so the command bar does
    /// not run the same full LIKE twice (once per keystroke, again when the
    /// search suggestions arrive). Any write empties it; it is keyed by
    /// scope, so one profile never gets another's cached rows.
    private var searchCache: [String: [Entry]] = [:]

    /// Pages seen once and not for this long are dropped from the index at
    /// launch, as Chrome's omnibox ignores them (its in-memory index keeps
    /// ~72 days). Chromium's own history (chrome://history) keeps them. An
    /// imported Arc history is mostly such pages, long tracking URLs, and
    /// made every search scan ~10x more text.
    static let pruneAfterDays = 90

    init(url: URL = AppPaths.support.appendingPathComponent("History.sqlite")) {
        // URI filenames: attributeLegacyVisits attaches profiles read-only.
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            log("could not open history database")
            return
        }
        exec("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            """)
        migrateSchema()
        prune()
    }

    deinit {
        sqlite3_close(db)
    }

    /// Version 0 had one table for every profile. Its rows are kept, apart
    /// and unread, as legacy_visits; nothing is assigned here.
    private func migrateSchema() {
        let version = userVersion
        guard version < 1 else { return }
        exec("BEGIN")
        if tableExists("visits") {
            exec("ALTER TABLE visits RENAME TO legacy_visits")
            exec("DROP INDEX IF EXISTS visits_last_visit")
        }
        exec("""
            CREATE TABLE IF NOT EXISTS profile_visits (
              profile TEXT NOT NULL,
              url TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '',
              visit_count INTEGER NOT NULL DEFAULT 0,
              last_visit REAL NOT NULL,
              PRIMARY KEY (profile, url)
            );
            CREATE INDEX IF NOT EXISTS profile_visits_last_visit ON profile_visits(profile, last_visit);
            """)
        // Nothing to attribute: a new index is final at once.
        exec("PRAGMA user_version = \(tableExists("legacy_visits") ? 1 : Self.schemaVersion)")
        exec("COMMIT")
    }

    /// Drops pages visited once, longer than |pruneAfterDays| ago.
    private func prune() {
        let cutoff = Date().timeIntervalSince1970 - Double(Self.pruneAfterDays) * 86400
        run("DELETE FROM profile_visits WHERE visit_count <= 1 AND last_visit < ?1", [cutoff])
        var removed = Int(sqlite3_changes(db))
        if tableExists("legacy_visits") {
            run("DELETE FROM legacy_visits WHERE visit_count <= 1 AND last_visit < ?1", [cutoff])
            removed += Int(sqlite3_changes(db))
        }
        if removed > 0 { log("history index: pruned \(removed) pages visited once before \(Self.pruneAfterDays) days") }
    }

    // MARK: Writing

    /// Records a visit of |url| in |profile|. A private window ("") and
    /// addresses that are not web pages are not recorded; a prompt in a
    /// chat's address is not kept (ServiceRegistry.persistableURL).
    func recordVisit(url: String, title: String?, profile: String) {
        guard !profile.isEmpty, Self.isRecordable(url) else { return }
        run("""
            INSERT INTO profile_visits (profile, url, title, visit_count, last_visit) VALUES (?1, ?2, coalesce(?3, ''), 1, ?4)
            ON CONFLICT(profile, url) DO UPDATE SET visit_count = visit_count + 1, last_visit = ?4,
              title = CASE WHEN ?3 IS NULL OR ?3 = '' THEN title ELSE ?3 END
            """, [profile, ServiceRegistry.persistableURL(url), title as Any, Date().timeIntervalSince1970])
    }

    func updateTitle(url: String, title: String, profile: String) {
        guard !profile.isEmpty, Self.isRecordable(url), !title.isEmpty else { return }
        run("UPDATE profile_visits SET title = ?3 WHERE profile = ?1 AND url = ?2",
            [profile, ServiceRegistry.persistableURL(url), title])
    }

    // MARK: Reading

    private static let columns = "url, title, visit_count, last_visit, profile"

    /// "profile = ?n" for one profile; nil for every profile. A private
    /// window's scope matches nothing.
    private func filter(_ scope: Scope, parameter: Int) -> (sql: String, value: [Any]) {
        switch scope {
        case .profile(let id): ("profile = ?\(parameter)", [id])
        case .allProfiles: ("1", [])
        }
    }

    /// Entries whose URL or title contains every word of |query|, best
    /// first, in |scope|. Across profiles a page visited in several of them
    /// comes once, with the profile that visited it most.
    func search(_ query: String, in scope: Scope, limit: Int = 8) -> [Entry] {
        if case .profile(let id) = scope, id.isEmpty { return [] }
        let words = query.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        let key = "\(scope)|\(limit)|" + words.joined(separator: " ")
        if let cached = searchCache[key] { return cached }
        // LIKE is case-insensitive for ASCII, as lower() is: no lower() per row.
        let conditions = words.indices.map { "(url LIKE ?\($0 + 1) OR title LIKE ?\($0 + 1))" }
        let where_ = filter(scope, parameter: words.count + 1)
        let sql = """
            SELECT \(Self.columns) FROM profile_visits
            WHERE \(where_.sql) AND \(conditions.joined(separator: " AND "))
            ORDER BY (visit_count * 2 + (last_visit - strftime('%s','now') + 2592000) / 86400.0) DESC
            LIMIT \(scope == .allProfiles ? limit * 3 : limit)
            """
        var entries = fetch(sql, words.map { "%\($0)%" } + where_.value)
        if scope == .allProfiles { entries = Array(Self.uniqueByURL(entries).prefix(limit)) }
        if searchCache.count >= 64 { searchCache.removeAll(keepingCapacity: true) }
        searchCache[key] = entries
        return entries
    }

    private static func uniqueByURL(_ entries: [Entry]) -> [Entry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.url).inserted }
    }

    /// Chrome's inline autocompletion: the address the command bar fills in
    /// as you type, from |profile|'s pages only. Until a "/" it is the most
    /// visited site whose name starts with |typed|; after it, the most
    /// visited page. Addresses are compared without "https://" and "www.".
    func inlineCompletion(for typed: String, profile: String) -> (text: String, url: String)? {
        let typed = typed.lowercased()
        guard !profile.isEmpty, !typed.isEmpty, !typed.contains(" "), !typed.contains("://") else { return nil }
        let candidates = fetch("""
            SELECT \(Self.columns) FROM profile_visits
            WHERE profile = ?2 AND url LIKE ?1 ORDER BY visit_count DESC, last_visit DESC LIMIT 400
            """, ["%\(typed)%", profile])
        if !typed.contains("/") {
            var visits: [String: (count: Int, url: String)] = [:]
            for entry in candidates {
                guard let components = URLComponents(string: entry.url), let host = components.host?.lowercased() else { continue }
                let name = Self.withoutWWW(host) + (components.port.map { ":\($0)" } ?? "")
                guard name.hasPrefix(typed), name != typed else { continue }
                let site = "\(components.scheme ?? "https")://\(host)\(components.port.map { ":\($0)" } ?? "")/"
                visits[name, default: (0, site)].count += entry.visitCount
            }
            return visits.max { $0.value.count < $1.value.count }.map { ($0.key, $0.value.url) }
        }
        for entry in candidates {
            let text = Self.display(entry.url)
            if text.lowercased().hasPrefix(typed), text.count > typed.count {
                return (text, entry.url)
            }
        }
        return nil
    }

    /// An address as the command bar completes it: no scheme, no "www.",
    /// no "/" after the site alone.
    static func display(_ url: String) -> String {
        var text = url
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text.removeFirst(scheme.count)
        }
        text = withoutWWW(text)
        if text.hasSuffix("/"), text.firstIndex(of: "/") == text.index(before: text.endIndex) {
            text.removeLast()
        }
        return text
    }

    private static func withoutWWW(_ text: String) -> String {
        text.lowercased().hasPrefix("www.") ? String(text.dropFirst(4)) : text
    }

    func recent(in scope: Scope, limit: Int = 8) -> [Entry] {
        if case .profile(let id) = scope, id.isEmpty { return [] }
        let where_ = filter(scope, parameter: 1)
        return fetch("SELECT \(Self.columns) FROM profile_visits WHERE \(where_.sql) ORDER BY last_visit DESC LIMIT \(limit)",
                     where_.value)
    }

    /// One page as |profile|'s index knows it, or nil.
    func entry(for url: String, profile: String) -> Entry? {
        fetch("SELECT \(Self.columns) FROM profile_visits WHERE profile = ?1 AND url = ?2", [profile, url]).first
    }

    // MARK: Imports

    /// Adds a Chromium history database (e.g. Arc's) to |profile|'s index.
    /// Returns how many pages were added or updated.
    func importChromiumHistory(from url: URL, profile: String) -> Int {
        guard !profile.isEmpty else { return 0 }
        var source: OpaquePointer?
        guard sqlite3_open_v2(url.path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_close(source) }
        var statement: OpaquePointer?
        let sql = "SELECT url, title, visit_count, last_visit_time FROM urls WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT 50000"
        guard sqlite3_prepare_v2(source, sql, -1, &statement, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(statement) }
        exec("BEGIN")
        var count = 0
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let urlText = sqlite3_column_text(statement, 0) else { continue }
            let page = String(cString: urlText)
            guard Self.isRecordable(page) else { continue }
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let visits = Int(sqlite3_column_int64(statement, 2))
            let lastVisit = Self.unixTime(chromium: sqlite3_column_int64(statement, 3))
            upsert(profile: profile, url: page, title: title, visits: visits, lastVisit: lastVisit)
            count += 1
        }
        exec("COMMIT")
        return count
    }

    /// Pages from another browser's history (BrowserImport) for |profile|.
    /// A page already known keeps the higher count and the later visit, so
    /// importing again adds nothing twice. Returns how many pages were added
    /// or updated.
    @discardableResult
    func importVisits(_ visits: [ImportedVisit], profile: String) -> Int {
        guard !profile.isEmpty else { return 0 }
        exec("BEGIN")
        var count = 0
        for visit in visits where Self.isRecordable(visit.url) {
            upsert(profile: profile, url: visit.url, title: visit.title, visits: visit.visitCount,
                   lastVisit: visit.lastVisit.timeIntervalSince1970)
            count += 1
        }
        exec("COMMIT")
        return count
    }

    private func upsert(profile: String, url: String, title: String, visits: Int, lastVisit: Double) {
        run("""
            INSERT INTO profile_visits (profile, url, title, visit_count, last_visit) VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(profile, url) DO UPDATE SET visit_count = max(visit_count, ?4),
              last_visit = max(last_visit, ?5), title = CASE WHEN title = '' THEN ?3 ELSE title END
            """, [profile, ServiceRegistry.persistableURL(url), title, max(1, visits), lastVisit])
    }

    /// Chromium counts microseconds since 1601.
    private static func unixTime(chromium: Int64) -> Double {
        Double(chromium) / 1_000_000 - 11_644_473_600
    }

    static func isRecordable(_ url: String) -> Bool {
        url.hasPrefix("http://") || url.hasPrefix("https://")
    }

    // MARK: The shared index of earlier versions

    struct Attribution: Equatable {
        /// Pages moved to a profile (a page several profiles visited counts
        /// once per profile).
        var attributed = 0
        /// Pages left apart: no profile's own history has them.
        var unattributed = 0
        /// Profiles whose history could not be read; tried again next launch.
        var unreadable: [String] = []
    }

    /// Moves the pages of the old shared index to the profiles that visited
    /// them, with certainty only:
    /// - a single profile with a history: every page is its own (private
    ///   windows never recorded pages, and no other profile opened any);
    /// - several: a page goes to each profile whose own Chromium history
    ///   (|chromiumData|/<profile>/History) has it.
    /// Pages no profile has stay in legacy_visits, never shown, until the
    /// user adopts them into a profile or deletes them. Run before Chromium
    /// opens its profiles (main.swift), so their databases are not in use.
    /// Idempotent; done once all profiles could be read.
    @discardableResult
    func attributeLegacyVisits(chromiumData: URL) -> Attribution {
        var report = Attribution()
        guard userVersion < Self.schemaVersion, tableExists("legacy_visits") else {
            report.unattributed = unattributedCount
            return report
        }
        let profiles = Self.profileDirectories(in: chromiumData)
        if profiles.count == 1, let only = profiles.first {
            exec("BEGIN")
            run("""
                INSERT INTO profile_visits (profile, url, title, visit_count, last_visit)
                  SELECT ?1, url, title, visit_count, last_visit FROM legacy_visits WHERE true
                ON CONFLICT(profile, url) DO UPDATE SET visit_count = max(visit_count, excluded.visit_count),
                  last_visit = max(last_visit, excluded.last_visit)
                """, [only])
            report.attributed = Int(sqlite3_changes(db))
            exec("DELETE FROM legacy_visits")
            exec("PRAGMA user_version = \(Self.schemaVersion)")
            exec("COMMIT")
        } else {
            // ATTACH is not allowed inside a transaction: one per profile.
            exec("CREATE TEMP TABLE IF NOT EXISTS attributed (url TEXT PRIMARY KEY)")
            for profile in profiles {
                let database = chromiumData.appendingPathComponent(profile).appendingPathComponent("History")
                // Read-only and immutable: nothing is written to, or locks,
                // the profile's own database.
                var source = URLComponents()
                source.scheme = "file"
                source.path = database.path
                source.queryItems = [URLQueryItem(name: "mode", value: "ro"), URLQueryItem(name: "immutable", value: "1")]
                guard let uri = source.string, runChecked("ATTACH DATABASE ?1 AS src", [uri]) else {
                    report.unreadable.append(profile)
                    continue
                }
                exec("BEGIN")
                let copied = runChecked("""
                    INSERT INTO profile_visits (profile, url, title, visit_count, last_visit)
                      SELECT ?1, l.url, CASE WHEN l.title = '' THEN coalesce(u.title, '') ELSE l.title END,
                             max(1, u.visit_count), l.last_visit
                      FROM legacy_visits l JOIN src.urls u ON u.url = l.url WHERE true
                    ON CONFLICT(profile, url) DO UPDATE SET visit_count = max(visit_count, excluded.visit_count),
                      last_visit = max(last_visit, excluded.last_visit)
                    """, [profile])
                let changes = Int(sqlite3_changes(db))
                let marked = copied && runChecked("""
                    INSERT OR IGNORE INTO temp.attributed (url)
                      SELECT l.url FROM legacy_visits l JOIN src.urls u ON u.url = l.url
                    """, [])
                if copied && marked {
                    exec("COMMIT")
                    report.attributed += changes
                } else {
                    exec("ROLLBACK")
                    report.unreadable.append(profile)
                }
                exec("DETACH DATABASE src")
            }
            exec("BEGIN")
            // Only pages a profile's own history has leave the shared table.
            exec("DELETE FROM legacy_visits WHERE url IN (SELECT url FROM temp.attributed)")
            if report.unreadable.isEmpty { exec("PRAGMA user_version = \(Self.schemaVersion)") }
            exec("COMMIT")
            exec("DROP TABLE temp.attributed")
        }
        cachedUnattributed = nil
        report.unattributed = unattributedCount
        log("history index: attributed \(report.attributed) pages to \(profiles.count) profile(s), "
            + "\(report.unattributed) kept apart, \(report.unreadable.count) profile(s) unreadable")
        return report
    }

    /// Chromium profile directories that have a history of their own.
    static func profileDirectories(in chromiumData: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: chromiumData.path)) ?? []
        return names.filter { name in
            (name == "Default" || name.hasPrefix("Profile "))
                && FileManager.default.fileExists(atPath: chromiumData.appendingPathComponent(name).appendingPathComponent("History").path)
        }.sorted()
    }

    /// Pages of the old shared index that no profile could be shown to own.
    /// Cached: the command bar asks on every keystroke.
    var unattributedCount: Int {
        if let cachedUnattributed { return cachedUnattributed }
        let value = tableExists("legacy_visits") ? count("SELECT count(*) FROM legacy_visits") : 0
        cachedUnattributed = value
        return value
    }
    private var cachedUnattributed: Int?

    /// The user's choice: the pages kept apart become |profile|'s.
    @discardableResult
    func adoptUnattributed(into profile: String) -> Int {
        guard !profile.isEmpty, tableExists("legacy_visits") else { return 0 }
        exec("BEGIN")
        run("""
            INSERT INTO profile_visits (profile, url, title, visit_count, last_visit)
              SELECT ?1, url, title, visit_count, last_visit FROM legacy_visits WHERE true
            ON CONFLICT(profile, url) DO UPDATE SET visit_count = max(visit_count, excluded.visit_count),
              last_visit = max(last_visit, excluded.last_visit)
            """, [profile])
        let moved = Int(sqlite3_changes(db))
        exec("DELETE FROM legacy_visits")
        exec("COMMIT")
        cachedUnattributed = 0
        return moved
    }

    /// The user's choice: the pages kept apart are deleted.
    func discardUnattributed() {
        guard tableExists("legacy_visits") else { return }
        exec("DELETE FROM legacy_visits")
        cachedUnattributed = 0
    }

    // MARK: SQLite

    private var userVersion: Int { count("PRAGMA user_version") }

    private func tableExists(_ name: String) -> Bool {
        count("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?1", [name]) > 0
    }

    private func count(_ sql: String, _ values: [Any] = []) -> Int {
        guard let statement = prepare(sql, values) else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    private func exec(_ sql: String) {
        searchCache.removeAll(keepingCapacity: true)
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func prepare(_ sql: String, _ values: [Any]) -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case let string as String: sqlite3_bind_text(statement, position, string, -1, transient)
            case let double as Double: sqlite3_bind_double(statement, position, double)
            case let int as Int: sqlite3_bind_int64(statement, position, Int64(int))
            default: sqlite3_bind_null(statement, position)
            }
        }
        return statement
    }

    private func run(_ sql: String, _ values: [Any]) {
        _ = runChecked(sql, values)
    }

    /// Runs one statement; false when it could not be prepared or failed.
    @discardableResult
    private func runChecked(_ sql: String, _ values: [Any]) -> Bool {
        searchCache.removeAll(keepingCapacity: true)
        guard let statement = prepare(sql, values) else { return false }
        let result = sqlite3_step(statement)
        sqlite3_finalize(statement)
        return result == SQLITE_DONE || result == SQLITE_ROW
    }

    private func fetch(_ sql: String, _ values: [Any]) -> [Entry] {
        guard let statement = prepare(sql, values) else { return [] }
        defer { sqlite3_finalize(statement) }
        var entries: [Entry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            entries.append(Entry(
                url: String(cString: sqlite3_column_text(statement, 0)),
                title: String(cString: sqlite3_column_text(statement, 1)),
                visitCount: Int(sqlite3_column_int64(statement, 2)),
                lastVisit: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                profile: String(cString: sqlite3_column_text(statement, 4))))
        }
        return entries
    }
}
