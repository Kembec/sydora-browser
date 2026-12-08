import Foundation
import Testing
@testable import SydoraIntegrations

/// A GitHub answering at once (or failing), counting every request.
@MainActor
final class FakeGitHub: LiveFolderProvider {
    var searches: [String] = []
    var heads: [String] = []
    var checkRequests: [String] = []
    var pulls: [String: [Int]] = [:]
    var sha = "a"
    var state = CheckState.success
    var searchFailure: FetchFailure?
    var signedIn = true
    /// Held searches: the test releases them.
    var holdSearches = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func release() {
        let all = held
        held.removeAll()
        all.forEach { $0.resume() }
    }

    func search(_ query: LiveQuery, identity: String) async -> FetchResult<LiveSearch> {
        searches.append(identity + "|" + query.query)
        if holdSearches { await withCheckedContinuation { held.append($0) } }
        if let searchFailure { return .failed(searchFailure) }
        let numbers = pulls[query.query] ?? [1, 2]
        let entries = numbers.map { LiveEntry(url: "https://github.com/o/\(identity)/pull/\($0)", title: "#\($0)") }
        return .value(LiveSearch(entries: query.kind == .issues ? [] : entries, signedIn: signedIn))
    }

    func headSHA(pullPath: String, identity: String) async -> FetchResult<String> {
        heads.append(identity + pullPath)
        return .value(sha)
    }

    func checks(pullPath: String, sha: String, identity: String) async -> FetchResult<CheckSummary?> {
        checkRequests.append(identity + pullPath + "@" + sha)
        return .value(CheckSummary(state: state, label: "x"))
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct LiveFolderServiceTests {
    let mine = LiveQuery(kind: .pullRequests, query: "is:pr author:@me")

    @Test func foldersWithTheSameQueryShareOneSearchAndOneCheckPerPR() async {
        let github = FakeGitHub()
        let clock = TestClock()
        let service = LiveFolderService(provider: github, clock: { clock.now })
        var delivered = 0
        var checks: [String: CheckSummary?] = [:]
        // Five folders in five spaces of one profile, refreshed together.
        let refreshes = (0..<5).map { _ in
            Task { @MainActor in
                _ = await service.refresh(self.mine, identity: "p1",
                                          entries: { _, _ in delivered += 1; return true },
                                          checks: { checks[$0] = $1 })
            }
        }
        for refresh in refreshes { await refresh.value }
        #expect(delivered == 5, "every folder got the result")
        #expect(github.searches.count == 1, "one search for five equivalent folders")
        #expect(github.heads.count == 2 && github.checkRequests.count == 2, "one head and one checks request per PR")
        #expect(checks.count == 2 && checks.values.allSatisfy { $0?.state == .success })
        // Five minutes later: heads again (new pushes), checks only if the commit changed.
        clock.now += 300
        _ = await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in })
        #expect(github.searches.count == 2 && github.heads.count == 4)
        #expect(github.checkRequests.count == 2, "final checks of an unchanged commit are not asked again")
        github.sha = "b"
        clock.now += 300
        _ = await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in })
        #expect(github.checkRequests.count == 4, "a new commit: its checks are asked")
    }

    @Test func pendingChecksAreAskedAgainSooner() async {
        let github = FakeGitHub()
        github.state = .pending
        let clock = TestClock()
        let service = LiveFolderService(provider: github, clock: { clock.now })
        _ = await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in })
        clock.now += 300
        _ = await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in })
        #expect(github.checkRequests.count == 4, "pending results expire after a minute")
    }

    @Test func profilesStayApart() async {
        let github = FakeGitHub()
        let service = LiveFolderService(provider: github)
        var seen: [String: [String]] = [:]
        for identity in ["work", "personal"] {
            _ = await service.refresh(mine, identity: identity,
                                      entries: { entries, _ in seen[identity] = entries.map(\.url); return true },
                                      checks: { _, _ in })
        }
        #expect(github.searches == ["work|is:pr author:@me", "personal|is:pr author:@me"])
        #expect(seen["work"]?.allSatisfy { $0.contains("/work/") } == true)
        #expect(seen["personal"]?.allSatisfy { $0.contains("/personal/") } == true)
    }

    @Test func aFolderThatNoLongerWantsTheResultGetsNoChecks() async {
        let github = FakeGitHub()
        let service = LiveFolderService(provider: github)
        var checks = 0
        _ = await service.refresh(mine, identity: "p1", entries: { _, _ in false }, checks: { _, _ in checks += 1 })
        #expect(checks == 0 && github.heads.isEmpty, "stale refresh: entries refused, nothing more fetched")
    }

    @Test func signedOutAndIssuesFetchNoChecks() async {
        let github = FakeGitHub()
        github.signedIn = false
        let service = LiveFolderService(provider: github)
        var signedIn: Bool?
        _ = await service.refresh(mine, identity: "p1", entries: { signedIn = $1; return true }, checks: { _, _ in })
        #expect(signedIn == false && github.heads.isEmpty)
        github.signedIn = true
        _ = await service.refresh(LiveQuery(kind: .issues, query: "is:issue"), identity: "p1",
                                  entries: { _, _ in true }, checks: { _, _ in })
        #expect(github.heads.isEmpty)
    }

    @Test func cancelledRefreshDeliversNothing() async {
        let github = FakeGitHub()
        github.holdSearches = true
        let service = LiveFolderService(provider: github)
        var delivered = false
        let refresh = Task { @MainActor in
            await service.refresh(self.mine, identity: "p1", entries: { _, _ in delivered = true; return true },
                                  checks: { _, _ in })
        }
        await settle()
        refresh.cancel()
        #expect(await refresh.value == .cancelled)
        github.release()
        await settle()
        #expect(!delivered, "a cancelled refresh never hands over a late answer")
        #expect(service.stats.searches.cancelledWaiters == 1)
    }

    @Test func networkFailureBacksOffWithoutStorm() async {
        let github = FakeGitHub()
        github.searchFailure = .network
        let clock = TestClock()
        let service = LiveFolderService(provider: github, gate: RequestGate(maxConcurrent: 4, random: { 0.5 }),
                                        clock: { clock.now })
        #expect(await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in }) == .network)
        for other in 0..<20 {
            let query = LiveQuery(kind: .pullRequests, query: "q\(other)")
            #expect(await service.refresh(query, identity: "p1", entries: { _, _ in true }, checks: { _, _ in }) == .backingOff)
        }
        #expect(github.searches.count == 1, "20 more folders, no more requests while backing off")
        github.searchFailure = nil
        clock.now += 31
        #expect(await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in }) == nil)
    }

    @Test func resetReleasesEverything() async {
        let github = FakeGitHub()
        let service = LiveFolderService(provider: github)
        _ = await service.refresh(mine, identity: "p1", entries: { _, _ in true }, checks: { _, _ in })
        #expect(service.stats.cached > 0)
        service.reset()
        #expect(service.stats.cached == 0 && service.gate.inFlight == 0)
    }

    @Test func pullPath() {
        #expect(LiveFolderService.pullPath("https://github.com/cli/cli/pull/14964/files") == "/cli/cli/pull/14964")
        #expect(LiveFolderService.pullPath("https://github.com/cli/cli/issues/3") == nil)
        #expect(LiveFolderService.pullPath("https://example.com/cli/cli/pull/3") == nil)
    }
}
