import AppKit
import CryptoKit
import Network
import SydoraCore
import SydoraPrivacy

/// The content blocker (PrivacyShield): what the app decides about sites
/// and exceptions, always; and on local test pages, what the engine then
/// does with ads in frames, redirects, WebSockets, late elements and
/// private windows. The pages part needs an engine with the filter: with
/// an older one it prints SKIP, never ok. The lists are two rules of the
/// test's own, so no build needs the real ones and nothing goes online.
/// `--selftest --blocker-test` runs only these.
extension SelfTest {
    func contentBlockerChecks(then done: @escaping () -> Void) {
        blockerDecisionChecks()
        guard let manifest = blockerTestLists() else {
            expect(false, "the blocker's test lists are written")
            return done()
        }
        expect(Int(sydora_privacy_load(manifest.path, nil)) == Int(kSydoraPrivacyLoadOK), "the blocker loads its lists")
        guard case .protected = PrivacyShield.state else {
            expect(PrivacyShield.state == .unsupportedEngine, "without a filter in the engine the blocker says so")
            Swift.print("[selftest] SKIP content blocker on pages: this engine has no request filter")
            return done()
        }
        let server = BlockerTestServer()
        server.start { port in
            guard let port else {
                self.expect(false, "the blocker's test pages are served")
                return done()
            }
            self.blockerPageChecks(server: server, port: port, then: done)
        }
    }

    private func blockerDecisionChecks() {
        typealias Blocking = SiteBlocking
        expect(Blocking.availability(state: .protected(lists: 2), isWebKit: false) == .available
               && Blocking.availability(state: .protected(lists: 2), isWebKit: true) == .webKitPage
               && Blocking.availability(state: .noLists, isWebKit: false) == .noLists
               && Blocking.availability(state: .unsupportedEngine, isWebKit: false) == .unsupportedEngine
               && Blocking.availability(state: .off, isWebKit: false) == .turnedOff,
               "the blocker only claims to block where it can")
        let page = "https://www.news.example/story?id=1"
        let excepted = Blocking.exceptions(["shop.example"], blocking: false, url: page)
        expect(excepted == ["shop.example", "news.example"], "an exception is the site's host")
        expect(Blocking.exceptions(excepted, blocking: false, url: page) == excepted, "a site is excepted once")
        expect(Blocking.exceptions(["news.example", "example"], blocking: true, url: page).isEmpty,
               "blocking again removes every entry that covers the site")
        expect(Blocking.exceptions([], blocking: false, url: "chrome://settings").isEmpty, "only web pages can be excepted")

        let saved = PrivacyShield.setBlocking(false, on: page, saved: [], isPrivate: true)
        expect(saved.isEmpty && PrivacyShield.isExcepted(page, saved: saved), "a private window's exception isn't saved")
        PrivacyShield.forgetPrivateBrowsing()
        expect(!PrivacyShield.isExcepted(page, saved: saved), "and is gone with the last private window")

        var settings = Settings()
        settings.contentBlocker = false
        settings.contentBlockerExceptions = ["news.example"]
        let decoded = (try? JSONEncoder().encode(settings)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        expect(decoded?.contentBlocker == false && decoded?.contentBlockerExceptions == ["news.example"],
               "the blocker's settings are saved")
        let older = try? JSONDecoder().decode(Settings.self, from: Data("{}".utf8))
        expect(older?.contentBlocker == true && older?.contentBlockerExceptions == [], "it is on in a library from before it")
    }

    /// lists.json and one list, in the self-test's own folder.
    private func blockerTestLists() -> URL? {
        let folder = AppPaths.support.appendingPathComponent("BlockerTest", isDirectory: true)
        let list = Data("""
        ||127.0.0.1^*/tracker/$third-party
        localhost##.known-ad
        ##.generic-ad

        """.utf8)
        let sha = SHA256.hash(data: list).map { String(format: "%02x", $0) }.joined()
        let manifest = ["lists": [["id": "easylist", "file": "test.txt", "sequence": 1, "sha256": sha, "bytes": list.count] as [String: Any]]]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try list.write(to: folder.appendingPathComponent("test.txt"))
            let url = folder.appendingPathComponent("lists.json")
            try JSONSerialization.data(withJSONObject: manifest).write(to: url)
            return url
        } catch {
            return nil
        }
    }
}

// MARK: On pages

extension SelfTest {
    /// The page is at "localhost"; "127.0.0.1", the same server, is the
    /// third party. What was blocked never reaches the server.
    private func blockerPageChecks(server: BlockerTestServer, port: UInt16, then done: @escaping () -> Void) {
        let settings = library.settings
        library.settings.contentBlocker = true
        library.settings.contentBlockerExceptions = []
        library.settings.applyToChromium()
        let url = "http://localhost:\(port)/page"
        let blocked = ["/tracker/script.js", "/tracker/frame", "/tracker/redirected.js", "/tracker/socket", "/tracker/late.js"]
        func finish() {
            library.settings = settings
            library.settings.applyToChromium()
            server.stop()
            done()
        }
        let tab = browser.openInNewTab(url)
        waitUntil({ server.received("/plain/late.js") }) {
            self.expect(server.received("/plain/script.js") && server.received("/plain/socket"),
                        "what no rule names loads (\(server.paths))")
            self.expect(server.received("/redirect"), "the redirect's first address is asked for")
            for path in blocked { self.expect(!server.received(path), "\(path) never reaches the network") }
            let count = PrivacyShield.blockedCount(on: url, isPrivate: false)
            self.expect(count >= blocked.count, "the page's blocked requests are counted (\(count))")
            // Time for the page's reports: the late ad comes after two seconds.
            after(6) {
                self.blockerShownElements(in: tab) { shown in
                    self.expect(shown == ["content"], "ads are hidden, late ones too, and the text stays (\(shown))")
                    self.blockerExceptionChecks(tab: tab, server: server, url: url) {
                        self.blockerPrivateChecks(server: server, url: url, then: finish)
                    }
                }
            }
        }
    }

    private func blockerExceptionChecks(tab: Item, server: BlockerTestServer, url: String, then done: @escaping () -> Void) {
        library.settings.contentBlockerExceptions = PrivacyShield.setBlocking(false, on: url, saved: [], isPrivate: false)
        library.settings.applyToChromium()
        server.forget()
        tab.pane?.reload()
        waitUntil({ server.received("/tracker/late.js") }) {
            self.expect(server.received("/tracker/script.js") && server.received("/tracker/redirected.js"),
                        "an excepted site loads everything")
            self.blockerShownElements(in: tab) { shown in
                self.expect(shown == ["known", "generic", "content", "late"], "and shows everything (\(shown))")
                self.library.settings.contentBlockerExceptions = []
                self.library.settings.applyToChromium()
                done()
            }
        }
    }

    private func blockerPrivateChecks(server: BlockerTestServer, url: String, then done: @escaping () -> Void) {
        guard let app = NSApp.delegate as? AppDelegate else { return done() }
        let normal = PrivacyShield.blockedCount(on: url, isPrivate: false)
        server.forget()
        let window = app.openWindow(isPrivate: true, showingCommandBar: false)
        _ = window.openInNewTab(url)
        waitUntil({ server.received("/plain/late.js") }) {
            self.expect(!server.received("/tracker/script.js") && !server.received("/tracker/late.js"),
                        "a private window blocks as well")
            self.expect(PrivacyShield.blockedCount(on: url, isPrivate: true) > 0
                        && PrivacyShield.blockedCount(on: url, isPrivate: false) == normal,
                        "its blocked requests are counted apart")
            window.window?.performClose(nil)
            after(1) {
                self.expect(PrivacyShield.blockedCount(on: url, isPrivate: true) == 0,
                            "and forgotten with the last private window")
                done()
            }
        }
    }

    private func blockerShownElements(in tab: Item, then done: @escaping ([String]) -> Void) {
        let script = """
            JSON.stringify(["known", "generic", "content", "late"].filter((id) => {
              const element = document.getElementById(id);
              return element && getComputedStyle(element).display !== "none";
            }))
            """
        guard let pane = tab.pane else { return done([]) }
        pane.callDevToolsMethod("Runtime.evaluate", params: ["expression": script, "returnByValue": true]) { result in
            let value = (result?["result"] as? [String: Any])?["value"] as? String ?? "[]"
            let shown = (try? JSONDecoder().decode([String].self, from: Data(value.utf8))) ?? []
            MainActor.assumeIsolated { done(shown) }
        }
    }
}

/// Serves the blocker's pages and remembers every address asked for.
final class BlockerTestServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "sydora.selftest.blocker")
    private let lock = NSLock()
    private var asked: [String] = []

    var paths: [String] { lock.withLock { asked } }
    func received(_ path: String) -> Bool { paths.contains(path) }
    func forget() { lock.withLock { asked = [] } }
    func stop() { listener?.cancel() }

    private static let page = """
        <!doctype html><title>Blocker</title>
        <div id=known class=known-ad>ad</div><div id=generic class=generic-ad>ad</div><p id=content>Text</p>
        <script>
        const other = `//127.0.0.1:${location.port}`;
        const load = (src) => document.head.append(Object.assign(document.createElement("script"), { src }));
        load(other + "/plain/script.js");
        load(other + "/tracker/script.js");
        load("/redirect");
        document.body.append(Object.assign(document.createElement("iframe"), { src: other + "/tracker/frame" }));
        new WebSocket("ws:" + other + "/plain/socket");
        new WebSocket("ws:" + other + "/tracker/socket");
        setTimeout(() => {
          document.body.insertAdjacentHTML("beforeend", "<div id=late class=generic-ad>ad</div>");
          load(other + "/tracker/late.js");
          setTimeout(() => load(other + "/plain/late.js"), 500);
        }, 2000);
        </script>
        """

    func start(_ ready: @escaping @MainActor (UInt16?) -> Void) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else {
            Task { @MainActor in ready(nil) }
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let port = listener.port?.rawValue
                Task { @MainActor in ready(port) }
            case .failed:
                Task { @MainActor in ready(nil) }
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self else { return connection.cancel() }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            self.lock.withLock { self.asked.append(path) }
            let port = self.listener?.port?.rawValue ?? 0
            let head: String, body: String
            switch path {
            case "/page": (head, body) = ("200 OK\r\nContent-Type: text/html; charset=utf-8", Self.page)
            case "/redirect": (head, body) = ("302 Found\r\nLocation: http://127.0.0.1:\(port)/tracker/redirected.js", "")
            default: (head, body) = ("200 OK\r\nContent-Type: text/javascript", "")
            }
            let answer = "HTTP/1.1 \(head)\r\nCache-Control: no-store\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
