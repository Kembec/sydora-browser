import Foundation

/// What a live folder shows, whoever provides it.
public struct LiveEntry: Equatable, Sendable {
    public let url: String
    public let title: String
    /// CI state of a pull request's newest commit, when the provider knows it
    /// with the search (the official API does; the web session needs two
    /// more requests per pull request).
    public var checks: CheckState?

    public init(url: String, title: String, checks: CheckState? = nil) {
        self.url = url
        self.title = title
        self.checks = checks
    }
}

public enum CheckState: String, Sendable, Equatable {
    case success, failure, pending
}

/// GitHub's official GraphQL API for live folders: one request returns the
/// search results **and** each pull request's CI state
/// (`statusCheckRollup`), where the web session needs 1 + 2 × pull requests.
///
/// Not wired yet: it needs a token obtained legitimately (an OAuth device
/// flow with Sydora's own registered OAuth app, or a token the user pastes
/// on purpose). Sydora never reads cookies or tokens of a profile or of
/// another tool to call it. See sydora/docs/LIVE-FOLDERS.md.
public enum GitHubGraphQL {
    public static let endpoint = URL(string: "https://api.github.com/graphql")!

    /// The request body for a search as typed on github.com.
    public static func searchBody(query: String, pullRequests: Bool, first: Int = 50) -> Data {
        let fields = pullRequests
            ? "... on PullRequest { url title commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } }"
            : "... on Issue { url title }"
        let graphQL = "query($q: String!, $n: Int!) { search(query: $q, type: ISSUE, first: $n) { nodes { \(fields) } } }"
        let body: [String: Any] = ["query": graphQL, "variables": ["q": query, "n": first]]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    /// The entries of a search answer; nil when it is not one (errors, a
    /// changed schema).
    public static func entries(from data: Data) -> [LiveEntry]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let search = (json["data"] as? [String: Any])?["search"] as? [String: Any],
              let nodes = search["nodes"] as? [[String: Any]] else { return nil }
        return nodes.compactMap { node in
            guard let url = node["url"] as? String, let title = node["title"] as? String else { return nil }
            let commits = (node["commits"] as? [String: Any])?["nodes"] as? [[String: Any]]
            let rollup = ((commits?.last?["commit"] as? [String: Any])?["statusCheckRollup"] as? [String: Any])?["state"] as? String
            return LiveEntry(url: url, title: title, checks: rollup.flatMap(checkState))
        }
    }

    /// GitHub's `StatusState`: SUCCESS, FAILURE, ERROR, PENDING, EXPECTED.
    static func checkState(_ state: String) -> CheckState? {
        switch state {
        case "SUCCESS": .success
        case "FAILURE", "ERROR": .failure
        case "PENDING", "EXPECTED": .pending
        default: nil
        }
    }
}

/// How an HTTP status maps to a fetch failure, for every GitHub provider.
public enum HTTPOutcome {
    public static func failure(status: Int) -> FetchFailure? {
        switch status {
        case 200..<300, 304: nil
        case 0: .network
        // GitHub answers a rate limit with 429 or 403; a 403 that is a
        // permission problem backs off too, which is harmless.
        case 403, 429: .rateLimited
        case 500...: .server
        default: .badResponse
        }
    }
}
