import AppKit
import Foundation
import SydoraCore
import SydoraIntegrations

/// What fills a live folder: a GitHub search for pull requests or issues.
struct LiveSource: Codable, Equatable {
    enum Kind: String, Codable {
        case pullRequests, issues
    }

    var kind: Kind
    /// A GitHub search, as typed on github.com ("is:pr is:open author:@me").
    var query: String

    static let myPullRequests = LiveSource(kind: .pullRequests, query: "is:pr is:open author:@me archived:false")
    static let reviewRequests = LiveSource(kind: .pullRequests, query: "is:pr is:open review-requested:@me archived:false")
    static let myIssues = LiveSource(kind: .issues, query: "is:issue is:open assignee:@me archived:false")

    var searchURL: URL {
        var components = URLComponents(string: "https://github.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query),
                                 URLQueryItem(name: "type", value: kind == .pullRequests ? "pullrequests" : "issues")]
        return components.url!
    }

    var liveQuery: LiveQuery {
        LiveQuery(kind: kind == .pullRequests ? .pullRequests : .issues, query: query)
    }
}

/// A pull request's CI checks, as GitHub sums them up.
struct Checks: Equatable {
    enum State: Equatable {
        case success, failure, pending
    }

    var state: State
    /// GitHub's words, e.g. "9 / 15 checks OK".
    var label: String

    init(state: State, label: String) {
        self.state = state
        self.label = label
    }

    init(_ summary: CheckSummary) {
        state = switch summary.state {
        case .success: .success
        case .failure: .failure
        case .pending: .pending
        }
        label = summary.label
    }
}

/// How the last refresh of a live folder went.
enum LiveStatus: Equatable {
    case loading, signedOut, failed
}

/// GitHub live folders, like Arc's: pinned folders that fill themselves with
/// open pull requests or issues. GitHub is asked with the space's own login
/// (its cookies), so no token is needed; signed out, the folder says so.
///
/// Sydora: Live Folders is the first integration under the performance
/// constitution (sydora/docs/PERFORMANCE-CONSTITUTION.md,
/// sydora/docs/LIVE-FOLDERS.md). An `IntegrationLifecycle` decides how much
/// it may do: no timer without live folders; only the spaces shown in a
/// window are refreshed on a timer; hidden spaces refresh when shown; memory
/// pressure, heat and Low Power Mode stop background work. Requests go
/// through `LiveFolderService`: equivalent searches and pull-request checks
/// of one profile are fetched once, at most 4 at a time, with backoff.
@MainActor
final class LiveFolders {
    static let shared = LiveFolders()

    nonisolated static let policy = IntegrationPolicy(
        activeInterval: 300, backgroundInterval: 900, demoteAfter: 120, recoverAfter: 120,
        activeConcurrency: 4, backgroundConcurrency: 2)

    private weak var library: Library?
    /// Ids of the spaces shown in a window right now (set by AppDelegate).
    var visibleSpaceIDs: () -> Set<UUID> = { [] }
    private(set) var lifecycle = IntegrationLifecycle(id: "live-folders", policy: LiveFolders.policy)
    private let provider = WebSessionProvider()
    private(set) lazy var service = LiveFolderService(provider: provider,
                                                      gate: RequestGate(maxConcurrent: Self.policy.activeConcurrency))
    private var timer: Timer?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: Int] = [:]
    /// Never reused, even after a stop: a generation names one refresh.
    private var lastGeneration = 0
    /// When each folder was last refreshed (attempted), and for which
    /// profile, this run only. A space moved to another profile is due at once.
    private var refreshedAt: [UUID: (date: Date, identity: String)] = [:]
    private var explicitOperations = 0
    private(set) var pressure = PressureLevel.normal
    private var pressureAt = Date.distantPast
    private var observing = false

    /// The self-test's fixed Mac: it sets focus, power and heat here, so its
    /// checks do not depend on what the Mac is doing (Low Power Mode and the
    /// app in the background give the cached state, which has no timer).
    /// Nil: the real signals.
    var testConditions: ((inout IntegrationSignals) -> Void)?

    var hasTimer: Bool { timer != nil }
    var runningTasks: Int { tasks.count }

    /// Starts watching the library. Does no work until there is a live folder.
    func start(_ library: Library) {
        self.library = library
        provider.profile = { [weak library] identity in
            library?.profiles.first { $0.id == identity }?.chromium
        }
        observe()
        reevaluate()
    }

    /// The self-test's fake GitHub (SelfTestLiveFolders.swift).
    func useFetch(_ fetch: @escaping WebSessionProvider.Fetch) {
        provider.fetch = fetch
        service.reset()
        refreshedAt.removeAll()
    }

    /// macOS reported memory pressure (AppDelegate's source).
    func memoryPressure(critical: Bool) {
        pressure = critical ? .critical : .warning
        pressureAt = Date()
        reevaluate()
    }

    /// A window shows another space, opened or closed: hidden spaces' folders
    /// that are out of date refresh now.
    func visibilityChanged() {
        reevaluate()
    }

    func refreshAll() {
        reevaluate()
    }

    /// Sydora: how soon a signed-out folder may be asked again after a hint
    /// that the user signed in.
    static let signInRetry: TimeInterval = 5

    /// The user may just have signed in to GitHub: a page of |profileID| on
    /// github.com finished loading, or Sydora came back to the front (nil:
    /// every profile). That profile's signed-out folders refresh now, past
    /// the cache, instead of at the next round (5–15 min later). Only
    /// signed-out folders, at most once per folder every `signInRetry`.
    func signInMayHaveChanged(profileID: String?) {
        let now = Date()
        for (folder, space) in liveFolders where folder.liveStatus == .signedOut {
            guard profileID == nil || space.profileID == profileID else { continue }
            if let last = refreshedAt[folder.id], now.timeIntervalSince(last.date) < Self.signInRetry { continue }
            refresh(folder, userInitiated: false, maxAge: 0)
        }
    }

    /// A page finished loading: a GitHub page may mean a new session.
    func pageFinishedLoading(_ url: String, profileID: String?) {
        guard Self.isGitHub(url) else { return }
        signInMayHaveChanged(profileID: profileID)
    }

    static func isGitHub(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host()?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".github.com")
    }

    // MARK: Lifecycle

    private func observe() {
        guard !observing else { return }
        observing = true
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            let becameActive = name == NSApplication.didBecomeActiveNotification
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    // Back from signing in elsewhere (another window, the phone).
                    if becameActive { LiveFolders.shared.signInMayHaveChanged(profileID: nil) }
                    LiveFolders.shared.reevaluate()
                }
            }
        }
    }

    private var liveFolders: [(folder: Item, space: Space)] {
        guard let library else { return [] }
        return library.spaces.flatMap { space in
            (space.pinned.allItems + space.today.allItems).filter { $0.live != nil }.map { ($0, space) }
        }
    }

    private func signals(_ folders: [(folder: Item, space: Space)], visible: Set<UUID>) -> IntegrationSignals {
        // macOS reports pressure once; it counts until a minute without a new event.
        if pressure != .normal, Date().timeIntervalSince(pressureAt) > 60 { pressure = .normal }
        let thermal: ThermalLevel = switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
        var signals = IntegrationSignals(enabled: true, hasWork: !folders.isEmpty,
                                         visible: folders.contains { visible.contains($0.space.id) },
                                         appActive: NSApp.isActive, explicitOperations: explicitOperations,
                                         pressure: pressure, thermal: thermal,
                                         lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        testConditions?(&signals)
        return signals
    }

    /// Decides the state and applies its limits; dormant releases everything.
    @discardableResult
    private func updateState() -> (folders: [(folder: Item, space: Space)], visible: Set<UUID>) {
        let folders = liveFolders
        let visible = visibleSpaceIDs()
        let before = lifecycle.state
        let state = lifecycle.update(signals(folders, visible: visible), now: Date().timeIntervalSinceReferenceDate)
        if state != before {
            log("live folders: \(before) → \(state) (\(folders.count) folders, \(visible.count) spaces shown)")
        }
        service.gate.maxConcurrent = lifecycle.schedule.maxConcurrency
        if state == .dormant {
            timer?.invalidate()
            timer = nil
            stopAll()
        }
        return (folders, visible)
    }

    /// Decides the state, refreshes what is due in the spaces shown and sets
    /// the one timer for the next due folder.
    func reevaluate() {
        let (folders, visible) = updateState()
        timer?.invalidate()
        timer = nil
        let schedule = lifecycle.schedule
        guard schedule.state != .dormant else { return }
        // Shown spaces: due after the state's interval; when nothing is
        // periodic (cached), a space being shown still refreshes what is
        // older than the active interval.
        let interval = schedule.refreshInterval ?? (Self.policy.activeInterval ?? 300)
        let now = Date()
        var next: Date?
        for (folder, space) in folders where visible.contains(space.id) {
            let identity = library?.profile(id: space.profileID).id ?? ""
            var due = Date.distantPast
            if let last = refreshedAt[folder.id], last.identity == identity {
                due = last.date.addingTimeInterval(interval)
            }
            if due <= now {
                refresh(folder, userInitiated: false)
                due = now.addingTimeInterval(interval)
            }
            if schedule.refreshInterval != nil { next = min(next ?? due, due) }
        }
        // A hysteresis window that ends, or pressure that stops counting,
        // may change the state with no new event: look again then.
        if let reconsider = lifecycle.reconsiderAt {
            let at = Date(timeIntervalSinceReferenceDate: reconsider)
            next = min(next ?? at, at)
        }
        if pressure != .normal {
            let at = pressureAt.addingTimeInterval(61)
            next = min(next ?? at, at)
        }
        if let next {
            let timer = Timer(fire: max(next, now.addingTimeInterval(5)), interval: 0, repeats: false) { _ in
                MainActor.assumeIsolated { LiveFolders.shared.reevaluate() }
            }
            // Let macOS coalesce this wakeup with others.
            timer.tolerance = min(interval * 0.1, 30)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    /// Dormant: no timer, no tasks, no cache.
    private func stopAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        generations.removeAll()
        refreshedAt.removeAll()
        service.reset()
    }

    // MARK: Refresh

    /// Refreshes one folder now. A newer refresh of the same folder cancels
    /// the older one; an answer for a folder that changed or went is dropped.
    func refresh(_ folder: Item, userInitiated: Bool = true, maxAge: TimeInterval? = nil) {
        guard let library, let source = folder.live, let space = library.space(containing: folder) else { return }
        let identity = library.profile(id: space.profileID).id
        let id = folder.id
        tasks[id]?.cancel()
        lastGeneration += 1
        let generation = lastGeneration
        generations[id] = generation
        refreshedAt[id] = (Date(), identity)
        if folder.children.isEmpty, folder.liveStatus != .loading { folder.liveStatus = .loading }
        if userInitiated {
            explicitOperations += 1
            updateState()  // busy: a click works even when nothing periodic may run
        }
        // The folder still wants this answer: same search, same profile (a
        // space can move to another profile), no newer refresh.
        let current = { [weak folder, weak library] () -> Item? in
            guard let folder, let library, folder.live == source, LiveFolders.shared.generations[id] == generation,
                  let space = library.space(containing: folder), library.profile(id: space.profileID).id == identity
            else { return nil }
            return folder
        }
        tasks[id] = Task {
            let failure = await self.service.refresh(
                source.liveQuery, identity: identity, priority: userInitiated ? .user : .background,
                searchMaxAge: maxAge ?? (userInitiated ? 5 : .infinity),
                entries: { entries, signedIn in
                    guard let folder = current() else { return false }
                    let status: LiveStatus? = signedIn ? nil : .signedOut
                    if folder.liveStatus != status { folder.liveStatus = status }
                    if signedIn, Self.apply(entries.map { Entry(url: $0.url, title: $0.title) }, to: folder) {
                        library.setNeedsSave()
                    }
                    return true
                },
                checks: { url, summary in
                    guard let folder = current(),
                          let item = folder.children.first(where: { $0.kind == .tab && $0.savedURL == url }) else { return }
                    let checks = summary.map(Checks.init)
                    if item.checks != checks { item.checks = checks }
                })
            if self.generations[id] == generation { self.tasks[id] = nil }
            if userInitiated {
                self.explicitOperations -= 1
                self.reevaluate()
            }
            guard let folder = current() else { return }
            switch failure {
            case nil, .cancelled?:
                break
            case .backingOff? where !folder.children.isEmpty:
                break  // keep what is shown; it refreshes after the backoff
            default:
                if folder.liveStatus != .failed { folder.liveStatus = .failed }
            }
        }
    }

    // MARK: GitHub's web pages (parsers; the provider below)

    /// "/owner/repo/pull/123" of a pull request's address.
    nonisolated static func pullPath(_ url: String) -> String? {
        LiveFolderService.pullPath(url)
    }

    /// The newest commit of a pull request, from github.com's commit list
    /// as JSON: its live-update channel names it, else the last commit.
    nonisolated static func headSHA(fromCommits data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let route = (json["payload"] as? [String: Any])?["pullRequestsCommitsRoute"] as? [String: Any] else { return nil }
        // The channel is base64 JSON like {"c":"repo:1:commit:<sha>"}, then "--" and a signature.
        if let channel = (route["metadata"] as? [String: Any])?["commitHeadShaChannel"] as? String,
           let encoded = channel.components(separatedBy: "--").first, let decoded = Data(base64Encoded: encoded),
           let object = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
           let name = object["c"] as? String, let range = name.range(of: ":commit:") {
            let sha = String(name[range.upperBound...])
            if sha.count == 40 { return sha }
        }
        let groups = route["commitGroups"] as? [[String: Any]]
        let commits = groups?.last?["commits"] as? [[String: Any]]
        return commits?.last?["oid"] as? String
    }

    /// GitHub's status icon: a check, a cross or a dot, and its label
    /// ("9 / 15 checks OK"). Nil when the commit has no checks.
    nonisolated static func checks(fromStatusIcon html: String) -> Checks? {
        let state: Checks.State
        if html.contains("octicon-x") {
            state = .failure
        } else if html.contains("octicon-dot-fill") || html.contains("octicon-dot ") {
            state = .pending
        } else if html.contains("octicon-check") {
            state = .success
        } else {
            return nil
        }
        var label = ""
        if let range = html.range(of: #"aria-label="[^"]*""#, options: .regularExpression) {
            label = plainText(String(html[range].dropFirst(12).dropLast()))
        }
        return Checks(state: state, label: label)
    }

    struct Entry: Equatable {
        let url: String
        let title: String
    }

    /// GitHub's search page as JSON (what github.com itself loads): the
    /// results, and whether the request was signed in.
    nonisolated static func results(from data: Data, kind: LiveSource.Kind) -> (entries: [Entry], signedIn: Bool)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = json["payload"] as? [String: Any],
              let route = payload["blackbirdSearchRoute"] as? [String: Any],
              let results = route["results"] as? [[String: Any]] else { return nil }
        let path = kind == .pullRequests ? "pull" : "issues"
        let entries = results.compactMap { result -> Entry? in
            guard let number = result["number"] as? Int,
                  let repo = (result["repo"] as? [String: Any])?["repository"] as? [String: Any],
                  let owner = repo["owner_login"] as? String, let name = repo["name"] as? String else { return nil }
            let title = plainText(result["hl_title"] as? String ?? "")
            return Entry(url: "https://github.com/\(owner)/\(name)/\(path)/\(number)",
                         title: title.isEmpty ? "\(name)#\(number)" : title)
        }
        return (entries, route["logged_in"] as? Bool ?? true)
    }

    /// The folder's new tabs, in GitHub's order. Tabs already there stay the
    /// same items (with their pages); a closed or merged one goes, unless its
    /// page is open right now. Returns false, and touches nothing, when the
    /// folder already shows exactly this (no redraw, no save).
    @discardableResult
    static func apply(_ entries: [Entry], to folder: Item) -> Bool {
        var existing: [String: Item] = [:]
        for child in folder.children where child.kind == .tab && existing[child.savedURL] == nil {
            existing[child.savedURL] = child
        }
        var changed = false
        var children = entries.map { entry -> Item in
            if let item = existing.removeValue(forKey: entry.url) {
                if item.savedTitle != entry.title {
                    item.savedTitle = entry.title
                    changed = true
                }
                return item
            }
            changed = true
            return Item.tab(url: entry.url, title: entry.title)
        }
        children += folder.children.filter { child in child.pane != nil && !children.contains { $0 === child } }
        guard changed || children.count != folder.children.count
            || zip(children, folder.children).contains(where: { $0 !== $1 }) else { return false }
        folder.replaceChildren(with: children)
        return true
    }

    /// hl_title marks the search terms with <em> and escapes HTML.
    nonisolated static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return text
    }
}

/// Live folders' data from github.com's own pages, with the space's web
/// session (its profile's cookies) through Chromium's network stack: no
/// token, no renderer, no WebView. One request per call; sharing, limits
/// and backoff are `LiveFolderService`'s. These are github.com's internal
/// JSON endpoints, which can change without notice: the official API
/// (`GitHubGraphQL`) replaces this provider once Sydora has a legitimate
/// token (sydora/docs/LIVE-FOLDERS.md).
@MainActor
final class WebSessionProvider: LiveFolderProvider {
    typealias Fetch = @MainActor (URL, OACProfile, [String: String]) async -> (Data?, Int)

    var fetch: Fetch = { url, profile, headers in await ChromiumFetch.authenticated(url, as: profile, headers: headers) }
    /// A request that has not answered by then counts as a network failure,
    /// so a lost callback never holds one of the service's few slots.
    var timeout: Duration = .seconds(30)
    /// The Chromium profile of an identity (a Library profile id).
    var profile: (String) -> OACProfile? = { _ in nil }
    private let json = ["Accept": "application/json", "X-Requested-With": "XMLHttpRequest"]

    private func get(_ url: URL, identity: String, headers: [String: String]) async -> FetchResult<Data> {
        guard let profile = profile(identity) else { return .failed(.cancelled) }
        let (data, status) = await fetchWithTimeout(url, profile, headers)
        if let failure = HTTPOutcome.failure(status: status) { return .failed(failure) }
        guard let data else { return .failed(.network) }
        return .value(data)
    }

    private final class Once {
        var done = false
        var timer: Task<Void, Never>?
    }

    private func fetchWithTimeout(_ url: URL, _ profile: OACProfile, _ headers: [String: String]) async -> (Data?, Int) {
        let fetch = self.fetch, timeout = self.timeout
        return await withCheckedContinuation { continuation in
            let once = Once()
            let finish: @MainActor ((Data?, Int)) -> Void = { result in
                guard !once.done else { return }
                once.done = true
                once.timer?.cancel()
                continuation.resume(returning: result)
            }
            once.timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { finish((nil, 0)) }
            }
            Task { @MainActor in finish(await fetch(url, profile, headers)) }
        }
    }

    func search(_ query: LiveQuery, identity: String) async -> FetchResult<LiveSearch> {
        let source = LiveSource(kind: query.kind == .pullRequests ? .pullRequests : .issues, query: query.query)
        let result = await get(source.searchURL, identity: identity, headers: json)
        guard let data = result.value else { return .failed(result.failure ?? .network) }
        guard let parsed = LiveFolders.results(from: data, kind: source.kind) else { return .failed(.badResponse) }
        return .value(LiveSearch(entries: parsed.entries.map { LiveEntry(url: $0.url, title: $0.title) },
                                 signedIn: parsed.signedIn))
    }

    func headSHA(pullPath: String, identity: String) async -> FetchResult<String> {
        guard let url = URL(string: "https://github.com\(pullPath)/commits") else { return .failed(.badResponse) }
        let result = await get(url, identity: identity, headers: json)
        guard let data = result.value else { return .failed(result.failure ?? .network) }
        guard let sha = LiveFolders.headSHA(fromCommits: data) else { return .failed(.badResponse) }
        return .value(sha)
    }

    func checks(pullPath: String, sha: String, identity: String) async -> FetchResult<CheckSummary?> {
        guard let url = URL(string: "https://github.com\(pullPath)/partials/commit_status_icon?oid=\(sha)") else {
            return .failed(.badResponse)
        }
        let result = await get(url, identity: identity, headers: ["X-Requested-With": "XMLHttpRequest"])
        guard let data = result.value else { return .failed(result.failure ?? .network) }
        guard let checks = LiveFolders.checks(fromStatusIcon: String(decoding: data, as: UTF8.self)) else {
            return .value(nil)
        }
        let state: CheckState = switch checks.state {
        case .success: .success
        case .failure: .failure
        case .pending: .pending
        }
        return .value(CheckSummary(state: state, label: checks.label))
    }
}
