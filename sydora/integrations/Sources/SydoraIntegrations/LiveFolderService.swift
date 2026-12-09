import Foundation

/// A live folder's search, as typed on github.com.
public struct LiveQuery: Hashable, Sendable {
    public enum Kind: String, Sendable { case pullRequests, issues }
    public let kind: Kind
    public let query: String

    public init(kind: Kind, query: String) {
        self.kind = kind
        self.query = query
    }
}

public struct LiveSearch: Equatable, Sendable {
    public var entries: [LiveEntry]
    public var signedIn: Bool

    public init(entries: [LiveEntry], signedIn: Bool) {
        self.entries = entries
        self.signedIn = signedIn
    }
}

/// A pull request's CI checks as GitHub sums them up ("9 / 15 checks OK").
public struct CheckSummary: Equatable, Sendable {
    public var state: CheckState
    public var label: String

    public init(state: CheckState, label: String) {
        self.state = state
        self.label = label
    }
}

/// Where live folders get their data. The provider does one request per
/// call and maps its status with `HTTPOutcome`; sharing, limits, caching
/// and backoff are the service's job, never the provider's.
///
/// Today: the space's web session on github.com (`WebSessionProvider` in
/// the app). Next: the official API (`GitHubGraphQL`), once Sydora has a
/// legitimate token; its search already carries the checks, so it returns
/// them in `LiveEntry.checks` and the service skips the per-PR requests.
@MainActor
public protocol LiveFolderProvider: AnyObject {
    func search(_ query: LiveQuery, identity: String) async -> FetchResult<LiveSearch>
    /// The newest commit of a pull request ("/owner/repo/pull/1").
    func headSHA(pullPath: String, identity: String) async -> FetchResult<String>
    /// The checks of that commit; nil when it has none.
    func checks(pullPath: String, sha: String, identity: String) async -> FetchResult<CheckSummary?>
}

/// The coordinators' key. The identity (a browser profile) is always part
/// of it: answers, cache entries and backoff never cross profiles.
public struct LiveKey: Hashable, Sendable {
    public let identity: String
    public let resource: String
}

/// Live folders' shared request machinery: equivalent searches and
/// pull-request checks across every folder and space of one identity are
/// fetched once, at most `gate.maxConcurrent` at a time, with backoff, and
/// cached within bounds. One per app.
@MainActor
public final class LiveFolderService {
    public struct Freshness: Sendable {
        /// How long a search answer is shared (folders refreshed in the same round).
        public var search: TimeInterval = 60
        /// How long a pull request's newest commit is trusted. Shorter than
        /// the refresh interval, so each round sees new pushes.
        public var head: TimeInterval = 240
        /// Final checks of a commit (success, failure) and unfinished ones.
        public var finalChecks: TimeInterval = 1800
        public var pendingChecks: TimeInterval = 60
        public init() {}
    }

    public let gate: RequestGate
    public let freshness: Freshness
    private let provider: LiveFolderProvider
    private let searches: FetchCoordinator<LiveKey, LiveSearch>
    private let heads: FetchCoordinator<LiveKey, String>
    private let checkSummaries: FetchCoordinator<LiveKey, CheckSummary?>

    public init(provider: LiveFolderProvider, gate: RequestGate = RequestGate(maxConcurrent: 4),
                freshness: Freshness = Freshness(), capacity: Int = 512,
                clock: @escaping () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }) {
        self.provider = provider
        self.gate = gate
        self.freshness = freshness
        let identity: (LiveKey) -> String = { $0.identity }
        searches = FetchCoordinator(gate: gate, capacity: capacity / 4, partition: identity,
                                    ttl: { _ in freshness.search }, clock: clock) { [unowned provider] key in
            let parts = key.resource.split(separator: "\n", maxSplits: 1)
            let query = LiveQuery(kind: LiveQuery.Kind(rawValue: String(parts[0])) ?? .issues,
                                  query: parts.count > 1 ? String(parts[1]) : "")
            return await provider.search(query, identity: key.identity)
        }
        heads = FetchCoordinator(gate: gate, capacity: capacity, partition: identity,
                                 ttl: { _ in freshness.head }, clock: clock) { [unowned provider] key in
            await provider.headSHA(pullPath: key.resource, identity: key.identity)
        }
        checkSummaries = FetchCoordinator(gate: gate, capacity: capacity, partition: identity,
                                          ttl: { summary in
                                              summary?.state == .pending || summary == nil
                                                  ? freshness.pendingChecks : freshness.finalChecks
                                          }, clock: clock) { [unowned provider] key in
            let parts = key.resource.split(separator: "@", maxSplits: 1)
            return await provider.checks(pullPath: String(parts[0]), sha: String(parts.last ?? ""),
                                         identity: key.identity)
        }
    }

    public struct Stats: Equatable, Sendable {
        public var searches: FetchStats
        public var heads: FetchStats
        public var checks: FetchStats
        public var requests: Int { searches.started + heads.started + checks.started }
        public var cached: Int
    }

    public var stats: Stats {
        Stats(searches: searches.stats, heads: heads.stats, checks: checkSummaries.stats,
              cached: searches.cachedCount + heads.cachedCount + checkSummaries.cachedCount)
    }

    /// Drops every cache and every answer on its way (the integration went
    /// dormant), and forgets backoff.
    public func reset() {
        searches.reset()
        heads.reset()
        checkSummaries.reset()
        gate.resetBackoff()
    }

    /// Refreshes one folder: its search, handed to `entries` (which returns
    /// false when the folder no longer wants it: deleted, changed, a newer
    /// refresh started), then, for pull requests, each one's checks,
    /// concurrently and shared, handed to `checks` as they arrive.
    /// Returns the search's failure, if any. Cancelling the calling task
    /// stops it; nothing is handed over after that.
    public func refresh(_ query: LiveQuery, identity: String, priority: RequestGate.Priority = .background,
                        searchMaxAge: TimeInterval = .infinity,
                        entries: @MainActor ([LiveEntry], _ signedIn: Bool) -> Bool,
                        checks: @escaping @MainActor (_ url: String, CheckSummary?) -> Void) async -> FetchFailure? {
        let key = LiveKey(identity: identity, resource: query.kind.rawValue + "\n" + query.query)
        let result = await searches.value(for: key, priority: priority, maxAge: searchMaxAge)
        guard !Task.isCancelled else { return .cancelled }
        guard let search = result.value else { return result.failure }
        guard entries(search.entries, search.signedIn), search.signedIn, query.kind == .pullRequests else { return nil }
        let pulls: [(url: String, path: String)] = search.entries.filter { $0.checks == nil }.compactMap { entry in
            Self.pullPath(entry.url).map { (entry.url, $0) }
        }
        // The provider already knew some checks (the official API).
        for entry in search.entries {
            if let state = entry.checks { checks(entry.url, CheckSummary(state: state, label: "")) }
        }
        await withTaskGroup(of: PullChecks.self) { group in
            for pull in pulls {
                let url = pull.url, path = pull.path
                group.addTask { [self] in
                    let summary = await self.checks(pullPath: path, identity: identity, priority: priority)
                    return PullChecks(url: url, summary: summary)
                }
            }
            for await result in group {
                guard !Task.isCancelled else { return }
                if let summary = result.summary { checks(result.url, summary) }
            }
        }
        return nil
    }

    private struct PullChecks: Sendable {
        let url: String
        /// Outer nil: not read.
        let summary: CheckSummary??
    }

    /// The checks of a pull request's newest commit; outer nil when they
    /// could not be read (keep what is shown).
    private func checks(pullPath: String, identity: String, priority: RequestGate.Priority) async -> CheckSummary?? {
        guard let sha = await heads.value(for: LiveKey(identity: identity, resource: pullPath), priority: priority).value,
              !Task.isCancelled else { return nil }
        let key = LiveKey(identity: identity, resource: pullPath + "@" + sha)
        guard case .value(let summary) = await checkSummaries.value(for: key, priority: priority) else { return nil }
        return .some(summary)
    }

    /// "/owner/repo/pull/123" of a pull request's address on github.com.
    public nonisolated static func pullPath(_ url: String) -> String? {
        guard let components = URLComponents(string: url), components.host == "github.com" else { return nil }
        let parts = components.path.split(separator: "/")
        guard parts.count >= 4, parts[2] == "pull", Int(parts[3]) != nil else { return nil }
        return "/" + parts.prefix(4).joined(separator: "/")
    }
}
