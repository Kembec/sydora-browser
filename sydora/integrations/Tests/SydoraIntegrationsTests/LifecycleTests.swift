import Foundation
import Testing
@testable import SydoraIntegrations

@Suite struct LifecycleTests {
    let policy = IntegrationPolicy(activeInterval: 300, backgroundInterval: 900, demoteAfter: 120, recoverAfter: 120,
                                   activeConcurrency: 4, backgroundConcurrency: 2)

    var shown: IntegrationSignals { IntegrationSignals(hasWork: true, visible: true, appActive: true) }
    var hidden: IntegrationSignals { IntegrationSignals(hasWork: true, visible: false, appActive: true) }

    @Test func dormantWithoutWorkOrWhenDisabled() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        #expect(lifecycle.update(IntegrationSignals(hasWork: false, visible: true, appActive: true), now: 0) == .dormant)
        #expect(lifecycle.update(IntegrationSignals(enabled: false, hasWork: true, visible: true, appActive: true), now: 1) == .dormant)
        let schedule = lifecycle.schedule
        #expect(schedule.refreshInterval == nil && schedule.maxConcurrency == 0 && !schedule.keepsCache)
        #expect(lifecycle.transitions == 0, "dormant from the start: no transition")
    }

    /// On screen but the app in the background (as the self-test's window
    /// is), on a Mac in Low Power Mode: nothing periodic, so no timer. The
    /// live-folders self-test fixes these signals for that reason.
    @Test func lowPowerWithTheAppInTheBackgroundIsCached() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        let behind = IntegrationSignals(hasWork: true, visible: true, appActive: false, lowPower: true)
        #expect(lifecycle.update(behind, now: 0) == .cached)
        #expect(lifecycle.schedule.refreshInterval == nil && lifecycle.schedule.keepsCache)
        var inFront = behind
        inFront.appActive = true
        #expect(lifecycle.update(inFront, now: 1) == .active, "in front, Low Power Mode only stretches the interval")
        #expect(lifecycle.schedule.refreshInterval != nil)
    }

    @Test func activeWhenShownBackgroundAfterHysteresis() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        #expect(lifecycle.update(shown, now: 0) == .active)
        #expect(lifecycle.schedule.refreshInterval == 300 && lifecycle.schedule.maxConcurrency == 4)
        #expect(lifecycle.update(hidden, now: 60) == .active, "hidden for less than demoteAfter: still active")
        #expect(lifecycle.update(hidden, now: 179) == .active, "hidden at 60 (shown until then): 119 s")
        #expect(lifecycle.update(hidden, now: 181) == .background)
        #expect(lifecycle.schedule.refreshInterval == 900 && lifecycle.schedule.maxConcurrency == 2)
    }

    @Test func quickSwitchesDoNotFlap() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        for step in 0..<40 {
            lifecycle.update(step.isMultiple(of: 2) ? shown : hidden, now: TimeInterval(step) * 5)
        }
        #expect(lifecycle.state == .active)
        #expect(lifecycle.transitions == 1, "dormant → active once; 40 switches in 200 s changed nothing else")
    }

    @Test func pressureStopsBackgroundWorkWithRecoveryHysteresis() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        lifecycle.update(hidden, now: 0)
        #expect(lifecycle.state == .background)
        var pressured = hidden
        pressured.pressure = .warning
        #expect(lifecycle.update(pressured, now: 10) == .cached)
        #expect(lifecycle.schedule.refreshInterval == nil)
        #expect(lifecycle.update(hidden, now: 60) == .cached, "pressure lasted until 60: still cached")
        #expect(lifecycle.update(hidden, now: 179) == .cached, "119 s after it ended")
        #expect(lifecycle.update(hidden, now: 181) == .background)
    }

    @Test func constrainedStretchesActiveInterval() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        var lowPower = shown
        lowPower.lowPower = true
        #expect(lifecycle.update(lowPower, now: 0) == .active)
        #expect(lifecycle.schedule.refreshInterval == 600)
        lifecycle.update(shown, now: 500)
        #expect(lifecycle.schedule.refreshInterval == 600, "Low Power Mode lasted until 500")
        lifecycle.update(shown, now: 621)
        #expect(lifecycle.schedule.refreshInterval == 300, "recovered after recoverAfter")
    }

    @Test func criticalPressureOrHeatKeepsOnlyExplicitWork() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        var critical = shown
        critical.pressure = .critical
        #expect(lifecycle.update(critical, now: 0) == .cached, "visible, but nothing periodic under critical pressure")
        var hot = shown
        hot.thermal = .critical
        #expect(lifecycle.update(hot, now: 1) == .cached)
        hot.explicitOperations = 1
        #expect(lifecycle.update(hot, now: 2) == .busy, "a click still works")
    }

    @Test func hysteresisCountsFromWhenItWasHidden() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        lifecycle.update(shown, now: 0)
        // Shown for 4 minutes without any update, then hidden.
        #expect(lifecycle.update(hidden, now: 240) == .active, "hidden just now: still active")
        #expect(lifecycle.reconsiderAt == 360, "the owner must look again when the window ends")
        #expect(lifecycle.update(hidden, now: 361) == .background)
        #expect(lifecycle.reconsiderAt == nil)
    }

    @Test func recoveryWindowAsksToBeReconsidered() {
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        var critical = shown
        critical.pressure = .critical
        lifecycle.update(critical, now: 0)
        #expect(lifecycle.state == .cached && lifecycle.schedule.refreshInterval == nil)
        // Pressure ends at 30 s: nothing periodic runs, so without a timer at
        // the end of the recovery window nothing would ever resume.
        lifecycle.update(shown, now: 30)
        #expect(lifecycle.state == .active)
        #expect(lifecycle.reconsiderAt == 150 && lifecycle.schedule.refreshInterval == 600)
        lifecycle.update(shown, now: 150)
        #expect(lifecycle.reconsiderAt == nil && lifecycle.schedule.refreshInterval == 300)
    }

    @Test func noBackgroundIntervalMeansCached() {
        var policy = self.policy
        policy.backgroundInterval = nil
        var lifecycle = IntegrationLifecycle(id: "t", policy: policy)
        #expect(lifecycle.update(hidden, now: 0) == .cached)
        #expect(lifecycle.update(IntegrationSignals(hasWork: true, visible: true, appActive: false), now: 1) == .cached,
                "on screen but the app is in the background")
    }
}

@Suite struct GitHubAPITests {
    @Test func graphQLAnswerGivesEntriesWithChecks() {
        let json = #"""
        {"data":{"search":{"nodes":[
          {"url":"https://github.com/o/r/pull/1","title":"One","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}},
          {"url":"https://github.com/o/r/pull/2","title":"Two","commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}},
          {"url":"https://github.com/o/r/pull/3","title":"Three","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"ERROR"}}}]}},
          {}
        ]}}}
        """#
        let entries = GitHubGraphQL.entries(from: Data(json.utf8))
        #expect(entries == [LiveEntry(url: "https://github.com/o/r/pull/1", title: "One", checks: .success),
                            LiveEntry(url: "https://github.com/o/r/pull/2", title: "Two", checks: nil),
                            LiveEntry(url: "https://github.com/o/r/pull/3", title: "Three", checks: .failure)])
        #expect(GitHubGraphQL.entries(from: Data(#"{"errors":[{"message":"Bad credentials"}]}"#.utf8)) == nil)
    }

    @Test func graphQLBodyCarriesQueryAsVariable() throws {
        let body = GitHubGraphQL.searchBody(query: "is:pr author:@me \"quoted\"", pullRequests: true)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let variables = try #require(json["variables"] as? [String: Any])
        #expect(variables["q"] as? String == "is:pr author:@me \"quoted\"", "the search is a variable, never spliced into the query")
        #expect((json["query"] as? String)?.contains("statusCheckRollup") == true)
    }

    @Test func statusMapping() {
        #expect(HTTPOutcome.failure(status: 200) == nil && HTTPOutcome.failure(status: 304) == nil)
        #expect(HTTPOutcome.failure(status: 0) == .network)
        #expect(HTTPOutcome.failure(status: 429) == .rateLimited && HTTPOutcome.failure(status: 403) == .rateLimited)
        #expect(HTTPOutcome.failure(status: 502) == .server)
        #expect(HTTPOutcome.failure(status: 404) == .badResponse)
    }
}
