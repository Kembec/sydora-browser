import AppKit
import SydoraLocalization
import CommonCrypto
import SQLite3

/// Checks the import from other browsers with made-up profiles: Chrome's
/// Bookmarks JSON and History, Firefox's places.sqlite, a bookmarks HTML
/// file, password CSV files, the merge of logins and cookies, the Arc
/// backup, and the full Arc import with several profiles. Nothing of the
/// user's real browsers is read.
/// `--selftest --import-test` runs only these.
extension SelfTest {
    /// A home folder with fixture browsers, under the self-test's data.
    static var importFixtures: URL { AppPaths.support.appendingPathComponent("import-fixtures", isDirectory: true) }

    func browserImport(then done: @escaping () -> Void) {
        let home = Self.importFixtures.appendingPathComponent("home", isDirectory: true)
        try? FileManager.default.removeItem(at: Self.importFixtures)
        makeChromeFixture(home: home)
        makeFirefoxFixture(home: home)

        importDetection(home: home)
        importStructureAndIdempotence(home: home)
        bookmarksFileImport()
        passwordFiles()
        loginMerge()
        arcBackupTest()
        arcSourceFolder()
        arcProfilesImport()
        chromeSessionFiles()
        if CommandLine.arguments.contains("--import-test") {
            importThroughModel(home: home, then: done)
        } else {
            done()
        }
    }

    // MARK: Fixtures

    private func makeChromeFixture(home: URL) {
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: chrome.appendingPathComponent("Default"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: chrome.appendingPathComponent("Profile 1"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: chrome.appendingPathComponent("Guest Profile"), withIntermediateDirectories: true)
        let localState: [String: Any] = ["profile": [
            "info_cache": [
                "Default": ["name": "Person 1", "is_using_default_name": true],
                "Profile 1": ["name": "Kunden", "is_using_default_name": false, "profile_highlight_color": -16744320],
            ],
            "profiles_order": ["Default", "Profile 1"],
        ]]
        try? JSONSerialization.data(withJSONObject: localState).write(to: chrome.appendingPathComponent("Local State"))
        writeChromeBookmarks(chrome.appendingPathComponent("Default/Bookmarks"), extra: false)
        let work: [String: Any] = ["roots": [
            "bookmark_bar": ["children": [["type": "url", "guid": "w1", "name": "Wiki", "url": "https://example.com/wiki"]]],
            "other": ["children": []],
        ]]
        try? JSONSerialization.data(withJSONObject: work).write(to: chrome.appendingPathComponent("Profile 1/Bookmarks"))
        try? JSONSerialization.data(withJSONObject: work).write(to: chrome.appendingPathComponent("Guest Profile/Bookmarks"))
        // Chromium's History: urls with times in microseconds since 1601.
        sqlite(chrome.appendingPathComponent("Default/History"), """
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, typed_count INTEGER,
                               last_visit_time INTEGER, hidden INTEGER);
            INSERT INTO urls VALUES (1, 'https://example.com/chrome-history', 'Aus Chrome', 7, 0, 13380000000000000, 0);
            INSERT INTO urls VALUES (2, 'chrome://settings', 'Einstellungen', 1, 0, 13380000000000000, 0);
            """)
    }

    /// The bookmarks bar with a tab and a folder whose two bookmarks share
    /// one GUID (a hand-edited file), a bookmarklet, and "Other bookmarks".
    /// |extra| adds a bookmark to the folder, as if made after an import.
    private func writeChromeBookmarks(_ url: URL, extra: Bool) {
        var folderChildren: [[String: Any]] = [
            ["type": "url", "guid": "dup", "name": "Erster", "url": "https://example.com/first"],
            ["type": "url", "guid": "dup", "name": "Zweiter", "url": "https://example.com/second"],
            ["type": "url", "guid": "js", "name": "Bookmarklet", "url": "javascript:alert(1)"],
        ]
        if extra {
            folderChildren.append(["type": "url", "guid": "new", "name": "Neu", "url": "https://example.com/new"])
        }
        let bookmarks: [String: Any] = ["roots": [
            "bookmark_bar": ["name": "Lesezeichenleiste", "children": [
                ["type": "url", "guid": "a", "name": "Start", "url": "https://example.com/start"],
                ["type": "folder", "guid": "f", "name": "Projekte", "children": folderChildren],
            ]],
            "other": ["name": "Weitere Lesezeichen", "children": [
                ["type": "url", "guid": "o", "name": "Später", "url": "https://example.com/later"],
            ]],
            "synced": ["children": []],
        ]]
        try? JSONSerialization.data(withJSONObject: bookmarks).write(to: url)
    }

    private func makeFirefoxFixture(home: URL) {
        let firefox = home.appendingPathComponent("Library/Application Support/Firefox", isDirectory: true)
        let profile = firefox.appendingPathComponent("Profiles/test.default-release", isDirectory: true)
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try? """
            [Install4F96D1932A9F858E]
            Default=Profiles/test.default-release

            [Profile0]
            Name=default-release
            IsRelative=1
            Path=Profiles/test.default-release
            """.write(to: firefox.appendingPathComponent("profiles.ini"), atomically: true, encoding: .utf8)
        // Firefox's places: the roots by GUID, a bookmark and a folder on the
        // toolbar, one in "Other Bookmarks"; times in microseconds since 1970.
        sqlite(profile.appendingPathComponent("places.sqlite"), """
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, hidden INTEGER,
                                     typed INTEGER, last_visit_date INTEGER);
            CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, parent INTEGER, position INTEGER,
                                        title TEXT, guid TEXT);
            INSERT INTO moz_places VALUES (1, 'https://example.org/fx', 'Fx', 3, 0, 0, 1762000000000000);
            INSERT INTO moz_places VALUES (2, 'https://example.org/fx-folder', 'In Ordner', 0, 0, 0, NULL);
            INSERT INTO moz_places VALUES (3, 'https://example.org/fx-other', 'Anderes', 0, 0, 0, NULL);
            INSERT INTO moz_bookmarks VALUES (1, 2, NULL, 0, 0, '', 'root________');
            INSERT INTO moz_bookmarks VALUES (2, 2, NULL, 1, 0, 'menu', 'menu________');
            INSERT INTO moz_bookmarks VALUES (3, 2, NULL, 1, 1, 'toolbar', 'toolbar_____');
            INSERT INTO moz_bookmarks VALUES (5, 2, NULL, 1, 3, 'unfiled', 'unfiled_____');
            INSERT INTO moz_bookmarks VALUES (10, 1, 1, 3, 0, 'Fx-Seite', 'fxbookmark01');
            INSERT INTO moz_bookmarks VALUES (11, 2, NULL, 3, 1, 'Fx-Ordner', 'fxfolder0001');
            INSERT INTO moz_bookmarks VALUES (12, 1, 2, 11, 0, 'Im Ordner', 'fxbookmark02');
            INSERT INTO moz_bookmarks VALUES (13, 3, NULL, 3, 2, NULL, 'fxseparator1');
            INSERT INTO moz_bookmarks VALUES (14, 1, 3, 5, 0, 'Anderes', 'fxbookmark03');
            """)
    }

    private func sqlite(_ url: URL, _ sql: String) {
        var db: OpaquePointer?
        try? FileManager.default.removeItem(at: url)
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, sql, nil, nil, nil)
        sqlite3_close(db)
    }

    private func count(_ url: URL, _ sql: String) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return -1 }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
    }

    // MARK: Checks

    private func importDetection(home: URL) {
        let installs = BrowserImporter.detect(home: home)
        let chrome = installs.first { $0.id == "chrome" }
        let firefox = installs.first { $0.id == "firefox" }
        expect(chrome?.profiles.map(\.name) == ["Chrome", "Kunden"] && chrome?.profiles.last?.color == "#008080",
               "other browsers: Chrome's profiles from Local State, a default name becomes the browser's, the color comes along (\(chrome?.profiles.map(\.name) ?? []))")
        expect(firefox?.profiles.count == 1 && firefox?.profiles.first?.name == "Firefox" && firefox?.profiles.first?.isDefault == true,
               "other browsers: Firefox's profile from profiles.ini")
        expect(!installs.contains { $0.kind == .safari }, "other browsers: no Safari in a home without one")
    }

    private func importStructureAndIdempotence(home: URL) {
        guard let app = NSApp.delegate as? AppDelegate,
              let chrome = BrowserImporter.detect(home: home).first(where: { $0.id == "chrome" }),
              let firefox = BrowserImporter.detect(home: home).first(where: { $0.id == "firefox" }) else {
            return expect(false, "other browsers: fixtures found")
        }
        let spacesBefore = library.spaces.count
        let profilesBefore = library.profiles.count
        let read = BrowserImporter.read(chrome, profiles: chrome.profiles, bookmarks: true, history: true)
            + BrowserImporter.read(firefox, profiles: firefox.profiles, bookmarks: true, history: true)
        let first = BrowserImportApplier.apply(read, to: library, history: app.history)
        let created = library.spaces.suffix(library.spaces.count - spacesBefore)
        let chromeSpace = created.first { $0.name == "Chrome" }
        let pinned = chromeSpace?.pinned.items ?? []
        let projects = pinned.first { $0.kind == .folder && $0.customTitle == "Projekte" }
        let other = pinned.first { $0.kind == .folder && $0.customTitle == L("Weitere Lesezeichen") }
        expect(created.map(\.name) == ["Chrome", "Kunden", "Firefox"] && library.profiles.count == profilesBefore + 3
               && Set(created.map(\.profileID)).count == 3,
               "other browsers: each profile becomes a profile and a space with its name (\(created.map(\.name)))")
        expect(pinned.first?.savedURL == "https://example.com/start" && projects?.children.count == 2
               && other?.children.first?.savedURL == "https://example.com/later",
               "other browsers: the bookmarks bar becomes pinned tabs and folders, „Weitere Lesezeichen“ a folder of its own")
        expect(Set(projects?.children.map(\.savedURL) ?? []) == ["https://example.com/first", "https://example.com/second"],
               "other browsers: two bookmarks with one ID in the source stay two")
        expect(first.report.skips.bookmarklets == 1 && first.report.bookmarks == 8 && first.report.folders == 4,
               "other browsers: the result counts bookmarks, folders and the bookmarklet left out (\(first.report.bookmarks), \(first.report.folders), \(first.report.skips.bookmarklets))")
        let firefoxSpace = created.first { $0.name == "Firefox" }
        let fxItems = firefoxSpace?.pinned.items ?? []
        expect(fxItems.first?.savedURL == "https://example.org/fx" && fxItems.dropFirst().first?.children.first?.savedURL == "https://example.org/fx-folder"
               && fxItems.last?.customTitle == L("Weitere Lesezeichen"),
               "other browsers: Firefox's toolbar from places.sqlite, its folders, and „Weitere Lesezeichen“")
        // Sydora: each source profile's pages go to the profile made for it, and no other.
        let chromeProfile = chromeSpace?.profileID ?? "?"
        let firefoxProfile = created.first { $0.name == "Firefox" }?.profileID ?? "?"
        expect(app.history.entry(for: "https://example.com/chrome-history", profile: chromeProfile)?.visitCount == 7
               && app.history.entry(for: "https://example.org/fx", profile: firefoxProfile) != nil
               && app.history.entry(for: "https://example.org/fx", profile: chromeProfile) == nil
               && app.history.entry(for: "https://example.com/chrome-history", profile: firefoxProfile) == nil
               && app.history.entry(for: "chrome://settings", profile: chromeProfile) == nil,
               "other browsers: Chrome's and Firefox's history goes to the command bar of its own profile")

        // Again: nothing new. Then with one bookmark more in the folder.
        let again = BrowserImportApplier.apply(BrowserImporter.read(chrome, profiles: chrome.profiles, bookmarks: true, history: true),
                                               to: library, history: app.history)
        expect(again.report.bookmarks == 0 && again.report.spaces == 0 && again.report.profiles == 0
               && library.spaces.count == spacesBefore + 3 && projects?.children.count == 2,
               "other browsers: importing again adds nothing twice (\(again.report.bookmarks) new, \(again.report.alreadyThere) there)")
        let chromeDefault = chrome.profiles[0].folder.appendingPathComponent("Bookmarks")
        writeChromeBookmarks(chromeDefault, extra: true)
        let third = BrowserImportApplier.apply(BrowserImporter.read(chrome, profiles: [chrome.profiles[0]], bookmarks: true, history: false),
                                               to: library, history: nil)
        expect(third.report.bookmarks == 1 && projects?.children.count == 3 && projects?.children.last?.savedURL == "https://example.com/new",
               "other browsers: a bookmark added since goes into the folder already imported")
        writeChromeBookmarks(chromeDefault, extra: false)
        for space in created { library.removeSpace(space) }
    }

    private func bookmarksFileImport() {
        let file = Self.importFixtures.appendingPathComponent("bookmarks.html")
        try? """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
            <TITLE>Bookmarks</TITLE>
            <H1>Bookmarks</H1>
            <DL><p>
                <DT><H3 ADD_DATE="1" PERSONAL_TOOLBAR_FOLDER="true">Lesezeichenleiste</H3>
                <DL><p>
                    <DT><A HREF="https://example.com/html-bar" ICON="data:image/png;base64,AAAA">Bar &amp; mehr</A>
                    <DT><H3>Ordner</H3>
                    <DL><p>
                        <DT><A HREF="https://example.com/html-inner">Innen</A>
                        <DT><A HREF="https://example.com/html-inner">Innen</A>
                    </DL><p>
                </DL><p>
                <DT><A HREF="https://example.com/html-loose">Lose</A>
            </DL><p>
            """.write(to: file, atomically: true, encoding: .utf8)
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let spacesBefore = library.spaces.count
        let first = BrowserImportModel.shared.importBookmarksFile(file, app: app)
        let space = library.spaces.count > spacesBefore ? library.spaces.last : nil
        let items = space?.pinned.items ?? []
        expect(space?.name == L("Lesezeichen") && space?.profileID == browser.state.space.profileID
               && items.first?.savedTitle == "Bar & mehr" && items.dropFirst().first?.children.count == 2
               && items.last?.customTitle == L("Weitere Lesezeichen") && first?.bookmarks == 4,
               "bookmarks HTML: the toolbar folder becomes pinned tabs, folders stay folders, loose bookmarks a folder")
        let again = BrowserImportModel.shared.importBookmarksFile(file, app: app)
        expect(again?.bookmarks == 0 && library.spaces.count == spacesBefore + 1 && space?.pinned.allTabs.count == 4,
               "bookmarks HTML: the same file again adds nothing")
        BrowserImportModel.shared.phase = .idle
        if let space { library.removeSpace(space) }
    }

    private func passwordFiles() {
        let files: [(PasswordFile.Format, String)] = [
            (.chrome, "name,url,username,password,note\nEx,https://example.com/login,anna,geheim1,\nEx,https://example.com/login,anna,geheim1,\nOhne,https://example.com/x,bob,,\n"),
            (.firefox, "\"url\",\"username\",\"password\",\"httpRealm\",\"formActionOrigin\",\"guid\",\"timeCreated\"\n\"https://example.org\",\"carl\",\"p,w\"\"1\",,\"https://example.org\",\"{x}\",\"1\"\n"),
            (.onePassword, "Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes\nBank,example.net,dora,pw2,,false,false,,\n"),
            (.bitwarden, "folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp\n,,login,Site,,,0,https://example.com:443/a?b=c,eve,pw3,\n,,note,Notiz,text,,0,,,,\n,,login,App,,,0,androidapp://com.example,fritz,pw4,\n"),
        ]
        var results: [String] = []
        var ok = true
        for (format, text) in files {
            guard let file = try? PasswordFile.parse(Data(text.utf8)) else {
                ok = false
                continue
            }
            results.append("\(file.format.rawValue): \(file.logins.count)")
            ok = ok && file.format == format
            switch format {
            case .chrome: ok = ok && file.logins.count == 1 && file.duplicates == 1 && file.incomplete == 1
            case .firefox: ok = ok && file.logins.first?.password == "p,w\"1" && file.logins.first?.signonRealm == "https://example.org/"
            case .onePassword: ok = ok && file.logins.first?.origin == "https://example.net/"
            case .bitwarden: ok = ok && file.logins.count == 1 && file.logins.first?.origin == "https://example.com/a" && file.notWebsite == 2
            default: break
            }
        }
        expect(ok, "passwords CSV: Chrome, Firefox, 1Password and Bitwarden columns are recognized (\(results))")
        expect((try? PasswordFile.parse(Data("a,b\n1,2\n".utf8))) == nil, "passwords CSV: a file without address and password columns is refused")

        // Into a profile's Login Data, made from the Default profile's schema;
        // a second time adds nothing.
        let folder = Self.importFixtures.appendingPathComponent("logins", isDirectory: true)
        let template = folder.appendingPathComponent("Default", isDirectory: true)
        let target = folder.appendingPathComponent("Profile 9", isDirectory: true)
        try? FileManager.default.createDirectory(at: template, withIntermediateDirectories: true)
        sqlite(template.appendingPathComponent("Login Data"), Self.loginSchema + "INSERT INTO logins (origin_url, username_value, password_value, signon_realm, date_created) VALUES ('https://old.example/', 'x', x'00', 'https://old.example/', 1);")
        let logins = (try? PasswordFile.parse(Data(files[0].1.utf8)))?.logins ?? []
        let (added, _) = CredentialImport.insertLogins(logins, into: target, template: template)
        let (again, existing) = CredentialImport.insertLogins(logins, into: target, template: template)
        let database = target.appendingPathComponent("Login Data")
        let stored = storedPassword(database)
        expect(added == 1 && again == 0 && existing == 1 && count(database, "SELECT count(*) FROM logins") == 1
               && count(database, "SELECT count(*) FROM meta") == 1 && stored == "geheim1",
               "passwords CSV: into Login Data, encrypted with Sydora's key, not twice (\(added), \(again))")
    }

    static let loginSchema = """
        CREATE TABLE meta (key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
        INSERT INTO meta VALUES ('version', '43');
        CREATE TABLE logins (origin_url VARCHAR NOT NULL, action_url VARCHAR, username_element VARCHAR, username_value VARCHAR,
          password_element VARCHAR, password_value BLOB, submit_element VARCHAR, signon_realm VARCHAR NOT NULL,
          date_created INTEGER NOT NULL, blacklisted_by_user INTEGER NOT NULL DEFAULT 0, scheme INTEGER NOT NULL DEFAULT 0,
          password_type INTEGER, times_used INTEGER, form_data BLOB, display_name VARCHAR, icon_url VARCHAR,
          federation_url VARCHAR, skip_zero_click INTEGER, generation_upload_status INTEGER, possible_username_pairs BLOB,
          id INTEGER PRIMARY KEY AUTOINCREMENT, date_last_used INTEGER NOT NULL DEFAULT 0, moving_blocked_for BLOB,
          date_password_modified INTEGER NOT NULL DEFAULT 0, sender_email VARCHAR, sender_name VARCHAR,
          date_received INTEGER, sharing_notification_displayed INTEGER NOT NULL DEFAULT 0, keychain_identifier BLOB,
          sender_profile_image_url VARCHAR, date_last_filled INTEGER NOT NULL DEFAULT 0, actor_login_approved INTEGER NOT NULL,
          UNIQUE (origin_url, username_element, username_value, password_element, signon_realm));
        """

    private func storedPassword(_ database: URL) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open(database.path, &db) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT password_value FROM logins LIMIT 1", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        let value = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        let key = SafeStorage.key
        guard value.starts(with: Data("v10".utf8)),
              let plain = ArcProfileImport.aes(CCOperation(kCCDecrypt), value.dropFirst(3), key: key) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// A Chromium browser's logins and cookies, encrypted with its key, go
    /// into a Sydora profile with Sydora's key; a second time adds no
    /// second copy.
    private func loginMerge() {
        let folder = Self.importFixtures.appendingPathComponent("merge", isDirectory: true)
        let source = folder.appendingPathComponent("Chrome Default", isDirectory: true)
        let target = folder.appendingPathComponent("Profile 8", isDirectory: true)
        let template = folder.appendingPathComponent("Default", isDirectory: true)
        try? FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: template, withIntermediateDirectories: true)
        let browserKey = ArcProfileImport.derivedKey(password: Data("chrome-test-password".utf8))
        guard let encrypted = ArcProfileImport.aes(CCOperation(kCCEncrypt), Data("pw-aus-chrome".utf8), key: browserKey),
              let cookie = ArcProfileImport.aes(CCOperation(kCCEncrypt), Data("sid=1".utf8), key: browserKey) else {
            return expect(false, "login merge: test values encrypt")
        }
        let hexPassword = (Data("v10".utf8) + encrypted).map { String(format: "%02x", $0) }.joined()
        let hexCookie = (Data("v10".utf8) + cookie).map { String(format: "%02x", $0) }.joined()
        let cookieSchema = """
            CREATE TABLE meta (key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
            INSERT INTO meta VALUES ('version', '24');
            CREATE TABLE cookies (creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL,
              path TEXT NOT NULL, encrypted_value BLOB NOT NULL, UNIQUE (host_key, name, path));
            """
        sqlite(template.appendingPathComponent("Login Data"), Self.loginSchema)
        sqlite(template.appendingPathComponent("Cookies"), cookieSchema)
        // The other browser's schema has a column Sydora's does not.
        sqlite(source.appendingPathComponent("Login Data"), Self.loginSchema.replacingOccurrences(of: "actor_login_approved INTEGER NOT NULL,", with: "actor_login_approved INTEGER NOT NULL, newer_column INTEGER,")
            + "INSERT INTO logins (origin_url, username_value, password_value, signon_realm, date_created, actor_login_approved) VALUES ('https://example.com/', 'anna', x'\(hexPassword)', 'https://example.com/', 1, 0);")
        sqlite(source.appendingPathComponent("Cookies"), cookieSchema
            + "INSERT INTO cookies VALUES (1, '.example.com', 'sid', '', '/', x'\(hexCookie)');")
        let first = CredentialImport.mergeProfile(from: source, key: browserKey, into: target, template: template)
        let second = CredentialImport.mergeProfile(from: source, key: browserKey, into: target, template: template)
        let logins = target.appendingPathComponent("Login Data")
        expect(first.passwords == 1 && first.cookies == 1 && first.undecryptable == 0 && second.passwords == 0
               && count(logins, "SELECT count(*) FROM logins") == 1
               && count(target.appendingPathComponent("Cookies"), "SELECT count(*) FROM cookies") == 1
               && storedPassword(logins) == "pw-aus-chrome",
               "browser logins: re-encrypted with Sydora's key into Sydora's schema, not twice (\(first), \(second))")
        expect(count(source.appendingPathComponent("Login Data"), "SELECT count(*) FROM logins") == 1
               && storedPassword(source.appendingPathComponent("Login Data")) == nil,
               "browser logins: the other browser's database stays as it was")
    }

    private func arcBackupTest() {
        let arc = Self.importFixtures.appendingPathComponent("Arc", isDirectory: true)
        let documents = Self.importFixtures.appendingPathComponent("Documents", isDirectory: true)
        try? FileManager.default.createDirectory(at: arc.appendingPathComponent("User Data"), withIntermediateDirectories: true)
        try? "{\"sidebar\": {}}".write(to: arc.appendingPathComponent("StorableSidebar.json"), atomically: true, encoding: .utf8)
        try? "{}".write(to: arc.appendingPathComponent("StorableSpaces.json"), atomically: true, encoding: .utf8)
        try? "{}".write(to: arc.appendingPathComponent("User Data/Local State"), atomically: true, encoding: .utf8)
        try? "x".write(to: arc.appendingPathComponent("Cache.bin"), atomically: true, encoding: .utf8)
        do {
            let zip = try ArcBackup.make(from: arc, into: documents)
            let list = Process()
            let pipe = Pipe()
            list.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            list.arguments = ["-Z1", zip.path]
            list.standardOutput = pipe
            try list.run()
            list.waitUntilExit()
            let names = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").map(String.init).sorted()
            expect(names == ["StorableSidebar.json", "StorableSpaces.json", "User Data/Local State"]
                   && zip.lastPathComponent.hasPrefix("Arc-Sicherung "),
                   "Arc backup: Arc's JSON files and Local State in a zip (\(names))")
        } catch {
            expect(false, "Arc backup: \(error.localizedDescription)")
        }
    }

    // MARK: Arc with several profiles

    /// SYDORA_ARC_SOURCE moves every reader of Arc's files to another folder.
    private func arcSourceFolder() {
        let readers = [ArcImporter.sidebarURL, ArcImporter.userData, ArcProfileImport.arcProfile,
                       ArcFavicons.databaseURL, ArcBackup.arcFolder]
        let root = ProcessInfo.processInfo.environment["SYDORA_ARC_SOURCE"].map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Arc").path
        expect(ArcImporter.folder.path == root && readers.allSatisfy { $0.path.hasPrefix(root) },
               "Arc import: every reader of Arc's files uses one folder (SYDORA_ARC_SOURCE \(ProcessInfo.processInfo.environment["SYDORA_ARC_SOURCE"] == nil ? "not set" : "set"))")
    }

    /// Arc's folder with three spaces on two profiles (Default and
    /// "Profile 4"), Arc's hidden profile, favorites of another Mac's
    /// profile, archived tabs, link routing and window settings; each
    /// profile with a cookie under Arc's key.
    private func writeArcProfilesFixture(key: Data) -> URL {
        let folder = Self.importFixtures.appendingPathComponent("ArcProfiles", isDirectory: true)
        let userData = folder.appendingPathComponent("User Data", isDirectory: true)
        let fm = FileManager.default
        for profile in ["Default", "Profile 3", "Profile 4"] {
            try? fm.createDirectory(at: userData.appendingPathComponent(profile), withIntermediateDirectories: true)
            try? Data("{}".utf8).write(to: userData.appendingPathComponent(profile).appendingPathComponent("Preferences"))
        }
        let localState: [String: Any] = ["profile": ["info_cache": [
            "Default": ["name": "Zuhause-Profil"], "Profile 3": ["name": ArcImporter.systemProfileName],
            "Profile 4": ["name": "Gast-Profil"], "Profile 1": ["name": "Anderer Mac"],
        ]]]
        try? JSONSerialization.data(withJSONObject: localState).write(to: userData.appendingPathComponent("Local State"))
        func hex(_ plain: String) -> String {
            (Data("v10".utf8) + (ArcProfileImport.aes(CCOperation(kCCEncrypt), Data(plain.utf8), key: key) ?? Data()))
                .map { String(format: "%02x", $0) }.joined()
        }
        for (profile, value) in [("Default", "SID=zuhause"), ("Profile 4", "SID=gast")] {
            let dir = userData.appendingPathComponent(profile)
            sqlite(dir.appendingPathComponent("Cookies"), """
                CREATE TABLE cookies (host_key TEXT, encrypted_value BLOB);
                INSERT INTO cookies VALUES ('.example.com', x'\(hex(value))');
                """)
            // Protected preferences as Chromium writes them: hashes, and
            // hashes encrypted with the profile's key.
            let encryptedHash = (Data("v10".utf8) + (ArcProfileImport.aes(CCOperation(kCCEncrypt), Data("HASH-\(profile)".utf8), key: key) ?? Data()))
                .base64EncodedString()
            try? Data(#"{"extensions": {"settings": {"abc": {"state": 1, "ratio": 1.0}}}, "protection": {"macs": {"extensions": {"settings": {"abc": "0A1B"}, "settings_encrypted_hash": {"abc": "\#(encryptedHash)"}}}, "super_encrypted_hash": "\#(encryptedHash)", "super_mac": "FFEE"}}"#.utf8)
                .write(to: dir.appendingPathComponent("Secure Preferences"))
            // A table and column the import never named: every value moves.
            sqlite(dir.appendingPathComponent("Web Data"), """
                CREATE TABLE token_service (service TEXT, encrypted_token BLOB);
                INSERT INTO token_service VALUES ('t', x'\(hex("token-\(profile)"))');
                """)
        }
        let s1 = "5A1D2F3E-0000-4000-8000-0000000000A1", s2 = "5A1D2F3E-0000-4000-8000-0000000000A2"
        let s3 = "5A1D2F3E-0000-4000-8000-0000000000A3"
        let guest = #"{"custom": {"_0": {"machineID": "M-HIER", "directoryBasename": "Profile 4"}}}"#
        let other = #"{"custom": {"_0": {"machineID": "M-ANDERS", "directoryBasename": "Profile 1"}}}"#
        func tab(_ id: String, _ url: String) -> String {
            #""\#(id)", {"id": "\#(id)", "data": {"tab": {"savedURL": "\#(url)", "savedTitle": "T"}}}"#
        }
        func container(_ id: String, _ children: [String]) -> String {
            #""\#(id)", {"id": "\#(id)", "data": {}, "childrenIds": [\#(children.map { "\"\($0)\"" }.joined(separator: ", "))]}"#
        }
        let items = [container("fa", ["f1"]), tab("f1", "https://example.com/fav-zuhause"),
                     container("fb", ["f2"]), tab("f2", "https://example.com/fav-gast"),
                     container("fc", ["f3"]), tab("f3", "https://example.com/fav-anderer-mac"),
                     container("p1", ["t1"]), tab("t1", "https://example.com/pinned"), container("u1", []),
                     container("p2", []), container("u2", []), container("p3", []), container("u3", [])]
        let sidebar = #"""
            {"sidebar": {"containers": [{"global": {}}, {
              "items": [\#(items.joined(separator: ",\n"))],
              "spaces": [
                "a", {"id": "\#(s1)", "title": "Eins", "containerIDs": ["pinned", "p1", "unpinned", "u1"], "profile": {"default": true}},
                "b", {"id": "\#(s2)", "title": "Zwei", "containerIDs": ["pinned", "p2", "unpinned", "u2"], "profile": \#(guest)},
                "c", {"id": "\#(s3)", "title": "Drei", "containerIDs": ["pinned", "p3", "unpinned", "u3"], "profile": \#(guest)}],
              "topAppsContainerIDs": [\#(guest), "fb", \#(other), "fc", {"default": true}, "fa"]}]}}
            """#
        try? Data(sidebar.utf8).write(to: folder.appendingPathComponent("StorableSidebar.json"))
        // Archived tabs: seconds since 2001, out of order; one from Little
        // Arc, one that is no tab (an easel).
        let archive = #"""
            {"version": 1, "items": [
              "x1", {"reason": "auto", "archivedAt": 780000000.25, "source": {"space": {"_0": "\#(s1)"}},
                     "sidebarItem": {"id": "x1", "title": null, "childrenIds": [], "data": {"tab": {"savedURL": "https://example.com/alt", "savedTitle": "Alt"}}}},
              "x2", {"reason": "manual", "archivedAt": 790000000.75, "source": {"space": {"_0": "\#(s2)"}},
                     "sidebarItem": {"id": "x2", "title": "Eigener Titel", "childrenIds": [], "data": {"tab": {"savedURL": "https://example.com/neu", "savedTitle": "Neu"}}}},
              "x3", {"reason": "manual", "archivedAt": 785000000.5, "source": {"littleArc": {}},
                     "sidebarItem": {"id": "x3", "title": null, "childrenIds": [], "data": {"tab": {"savedURL": "https://example.com/little", "savedTitle": "Little"}}}},
              "x4", {"reason": "manual", "archivedAt": 786000000, "source": {"unknown": {}},
                     "sidebarItem": {"id": "x4", "title": null, "childrenIds": [], "data": {"easel": {}}}}]}
            """#
        try? Data(archive.utf8).write(to: folder.appendingPathComponent("StorableArchiveItems.json"))
        try? Data(#"{"version": 1, "rules": [], "defaultDestination": {"littleArc": {"_0": {"mostRecent": {}}}}}"#.utf8)
            .write(to: folder.appendingPathComponent("StorableLinkRouting.json"))
        try? Data(#"{"version": 1, "sidebarViewPreferences": {"sidebarWidth": 268, "sidebarMode": "x"}, "windows": [], "lastFocusedSpaceID": "\#(s2)"}"#.utf8)
            .write(to: folder.appendingPathComponent("StorableWindows.json"))
        return folder
    }

    /// Sydora: Chromium's session files go before it starts, only in profile
    /// folders; everything else stays.
    private func chromeSessionFiles() {
        let fm = FileManager.default
        let data = Self.importFixtures.appendingPathComponent("session-files", isDirectory: true)
        let profile = data.appendingPathComponent("Profile 3", isDirectory: true)
        let other = data.appendingPathComponent("Crashpad", isDirectory: true)
        try? fm.createDirectory(at: profile.appendingPathComponent("Sessions"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: other.appendingPathComponent("Sessions"), withIntermediateDirectories: true)
        try? Data("{}".utf8).write(to: profile.appendingPathComponent("Preferences"))
        try? Data("x".utf8).write(to: profile.appendingPathComponent("Sessions/Session_1"))
        try? Data("x".utf8).write(to: profile.appendingPathComponent("Current Tabs"))
        try? Data("x".utf8).write(to: profile.appendingPathComponent("Cookies"))
        let removed = ChromeSessionFiles.clear(in: data)
        expect(removed == 2 && !fm.fileExists(atPath: profile.appendingPathComponent("Sessions").path)
               && !fm.fileExists(atPath: profile.appendingPathComponent("Current Tabs").path)
               && fm.fileExists(atPath: profile.appendingPathComponent("Cookies").path)
               && fm.fileExists(atPath: profile.appendingPathComponent("Preferences").path)
               && fm.fileExists(atPath: other.appendingPathComponent("Sessions").path),
               "Chromium's session files are cleared in profile folders only (\(removed) removed)")
    }

    private func arcProfilesImport() {
        let key = ArcProfileImport.derivedKey(password: Data("arc-profiles-fixture".utf8))
        let folder = writeArcProfilesFixture(key: key)
        let sidebar = folder.appendingPathComponent("StorableSidebar.json")
        let userData = folder.appendingPathComponent("User Data")
        let chromium = Self.importFixtures.appendingPathComponent("Chromium", isDirectory: true)
        guard let (data, summary) = try? ArcImporter.load(from: sidebar, known: ["Profile 4": "Profile 6"],
                                                          defaultDirectory: "Profile 5") else {
            return expect(false, "Arc profiles: the fixture loads")
        }
        let guest = data.profiles.first { $0.id == "Profile 6" }
        expect(data.profiles.map(\.name) == ["Zuhause-Profil", "Gast-Profil"] && data.spaces.map(\.profileID) == ["Profile 5", "Profile 6", "Profile 6"]
               && summary.profileDirectories == ["default": "Profile 5", "Profile 4": "Profile 6"],
               "Arc profiles: named as in Arc, each in the directory kept for it (\(data.profiles.map(\.id)))")
        expect(summary.favorites == 2 && guest?.favorites.first?.url == "https://example.com/fav-gast"
               && !data.profiles.contains { $0.favorites.contains { $0.url == "https://example.com/fav-anderer-mac" } },
               "Arc profiles: no empty profile for another Mac's favorites (\(data.profiles.count) profiles, \(summary.favorites) favorites)")
        let archive = data.archive ?? []
        expect(archive.map(\.url) == ["https://example.com/neu", "https://example.com/little", "https://example.com/alt"]
               && archive.map(\.spaceID) == [data.spaces[1].id, nil, data.spaces[0].id] && archive.first?.title == "Eigener Titel"
               && archive.first?.date == Date(timeIntervalSinceReferenceDate: 790000000) && summary.archived == 3,
               "Arc profiles: archived tabs newest first, with their spaces, in whole seconds (\(archive.count))")
        var settings = Settings()
        summary.apply(to: &settings)
        expect(settings.linksInLittleSydora && settings.sidebarWidth == 268 && data.selectedSpaceID == data.spaces[1].id
               && settings.arcProfiles == summary.profileDirectories,
               "Arc profiles: link routing, sidebar width, last space and the profile directories come along")

        // Arc's hidden profile, a profile of another Mac and one without a
        // folder are never imported.
        let profiles = ArcProfileImport.profiles(for: summary.profileDirectories.merging(
            ["Profile 3": "Profile 8", "Profile 1": "Profile 9"]) { $1 }, userData: userData)
        expect(profiles == ["Default": "Profile 5", "Profile 4": "Profile 6"],
               "Arc profiles: every local profile but Arc's own is imported (\(profiles.keys.sorted()))")

        // The full import, into a Chromium folder of its own.
        try? FileManager.default.removeItem(at: chromium)
        let first = try? ArcProfileImport.run(profiles, from: userData, into: chromium, key: key, history: { _ in 0 })
        let home = chromium.appendingPathComponent("Profile 5"), visitor = chromium.appendingPathComponent("Profile 6")
        expect(first?.cookies == 2 && first?.cards == 2 && first?.undecryptable == 0
               && cookie(home.appendingPathComponent("Cookies")) == "SID=zuhause"
               && cookie(visitor.appendingPathComponent("Cookies")) == "SID=gast"
               && cookie(visitor.appendingPathComponent("Web Data"), "SELECT encrypted_token FROM token_service") == "token-Profile 4",
               "Arc profiles: each profile's logins in its own directory, every encrypted column with Sydora's key (\(first.map { "\($0)" } ?? "failed"))")

        // The protected preferences' encrypted hashes now open with
        // Sydora's key, and nothing else in the file changed.
        let securePreferences = (try? String(contentsOf: visitor.appendingPathComponent("Secure Preferences"), encoding: .utf8)) ?? ""
        let hashes = (try? JSONSerialization.jsonObject(with: Data(securePreferences.utf8)) as? [String: Any])
            .flatMap { $0["protection"] as? [String: Any] }
        func open(_ value: Any?) -> String? {
            (value as? String).flatMap { Data(base64Encoded: $0) }
                .flatMap { ArcProfileImport.aes(CCOperation(kCCDecrypt), $0.dropFirst(3), key: SafeStorage.key) }
                .map { String(decoding: $0, as: UTF8.self) }
        }
        let extensionHash = ((hashes?["macs"] as? [String: Any])?["extensions"] as? [String: Any])
            .flatMap { $0["settings_encrypted_hash"] as? [String: Any] }?["abc"]
        expect(open(hashes?["super_encrypted_hash"]) == "HASH-Profile 4" && open(extensionHash) == "HASH-Profile 4"
               && securePreferences.contains(#""ratio": 1.0"#) && securePreferences.contains(#""super_mac": "FFEE""#),
               "Arc profiles: the protected preferences' encrypted hashes move to Sydora's key, the rest stays byte for byte (extensions are not reset)")

        // Again: what each directory had since goes aside under its name.
        try? Data("neu".utf8).write(to: visitor.appendingPathComponent("Seit dem Import"))
        let again = try? ArcProfileImport.run(profiles, from: userData, into: chromium, key: key, history: { _ in 0 })
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: chromium.path)) ?? []
        let aside = entries.filter { $0.hasPrefix("Profile 6 (vor Arc-Import ") }
        expect(again?.cookies == 2 && aside.count == 1 && entries.filter { $0.hasPrefix("Profile 5 (vor Arc-Import ") }.count == 1
               && FileManager.default.fileExists(atPath: chromium.appendingPathComponent(aside.first ?? "-").appendingPathComponent("Seit dem Import").path)
               && cookie(visitor.appendingPathComponent("Cookies")) == "SID=gast",
               "Arc profiles: importing again keeps the newer data aside, named after its directory (\(entries.sorted()))")

        // A second import maps to the same directories and adds nothing twice.
        guard let (second, secondSummary) = try? ArcImporter.load(from: sidebar, known: settings.arcProfiles ?? [:],
                                                                  defaultDirectory: "Profile 5") else {
            return expect(false, "Arc profiles: the fixture loads again")
        }
        expect(secondSummary.profileDirectories == summary.profileDirectories && second.spaces.map(\.id) == data.spaces.map(\.id),
               "Arc profiles: importing again maps each Arc profile to the same directory")
        let closed = ArchivedTab(title: "Hier geschlossen", url: "https://example.com/hier", date: Date(), sessionID: UUID())
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        // As Library.json has them after the first import.
        let saved = (try? encoder.encode(Library.mergedArchive([closed], archive)))
            .flatMap { try? decoder.decode([ArchivedTab].self, from: $0) } ?? []
        let merged = Library.mergedArchive(saved, second.archive ?? [])
        expect(saved.count == 4 && merged.count == 4 && merged.first?.sessionID == closed.sessionID && merged.first?.sessionID != nil,
               "Arc profiles: the archive merges, an import done again adds no archived tab twice (\(saved.count) → \(merged.count))")
        let many = (0..<600).map { ArchivedTab(title: "", url: "https://example.com/\($0)", date: Date(timeIntervalSinceReferenceDate: Double($0))) }
        let capped = Library.mergedArchive(merged, many)
        expect(capped.count == Library.archiveLimit && capped.first?.sessionID == closed.sessionID
               && zip(capped, capped.dropFirst()).allSatisfy { $0.date >= $1.date },
               "Arc profiles: the merged archive stays newest first and within \(Library.archiveLimit) tabs")
    }

    /// The first value of |sql| in |database|, decrypted with Sydora's key.
    private func cookie(_ database: URL, _ sql: String = "SELECT encrypted_value FROM cookies") -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        let value = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        guard value.starts(with: Data("v10".utf8)),
              let plain = ArcProfileImport.aes(CCOperation(kCCDecrypt), value.dropFirst(3), key: SafeStorage.key) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// Settings › Import's model: finds the fixtures, imports the ticked
    /// profiles, shows the numbers.
    private func importThroughModel(home: URL, then done: @escaping () -> Void) {
        guard let app = NSApp.delegate as? AppDelegate else { return done() }
        let model = BrowserImportModel.shared
        model.home = home
        model.detect()
        eventually({ model.hasDetected }, timeout: 5) { found in
            guard found, let firefox = model.installs.first(where: { $0.id == "firefox" }) else {
                self.expect(false, "import model: finds the fixture browsers")
                return done()
            }
            let spacesBefore = self.library.spaces.count
            model.setSelected(firefox, firefox.profiles[0], true)
            model.set(.history, for: firefox, false)
            var result: BrowserImportReport?
            model.run(app: app, askBeforeRelaunch: false) { result = $0 }
            self.eventually({ result != nil }, timeout: 5) { _ in
                let added = self.library.spaces.count > spacesBefore ? self.library.spaces.last : nil
                self.expect(added?.name == "Firefox" && result?.bookmarks == 3 && model.phase == .done(result ?? BrowserImportReport()),
                            "import model: the ticked profile becomes a space, the result view has its numbers (\(result?.lines ?? []))")
                if let added { self.library.removeSpace(added) }
                model.phase = .idle
                model.selectedProfiles = []
                model.home = FileManager.default.homeDirectoryForCurrentUser
                done()
            }
        }
    }
}
