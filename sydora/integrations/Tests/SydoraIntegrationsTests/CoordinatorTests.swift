import Foundation
import Testing
@testable import SydoraIntegrations

@MainActor @Suite(.timeLimit(.minutes(1))) struct GateTests {
    @Test func neverMoreThanTheLimitAndUserFirst() async {
        let gate = RequestGate(maxConcurrent: 2)
        var order: [String] = []
        var tasks: [Task<Void, Never>] = []
        for name in ["b1", "b2", "b3", "b4"] {
            tasks.append(Task { @MainActor in
                if await gate.acquire(.background) { order.append(name) }
            })
        }
        await settle()
        tasks.append(Task { @MainActor in
            if await gate.acquire(.user) { order.append("u1") }
        })
        await settle()
        #expect(gate.inFlight == 2 && gate.waiting == 3)
        gate.release()
        await settle()
        #expect(order == ["b1", "b2", "u1"], "the user's request goes before queued background ones")
        gate.release()
        gate.release()
        gate.release()
        gate.release()
        await settle()
        #expect(order == ["b1", "b2", "u1", "b3", "b4"] && gate.peakInFlight == 2)
    }

    @Test func cancelledWaiterHoldsNoSlot() async {
        let gate = RequestGate(maxConcurrent: 1)
        #expect(await gate.acquire(.background))
        let waiter = Task { @MainActor in await gate.acquire(.background) }
        await settle()
        #expect(gate.waiting == 1)
        waiter.cancel()
        #expect(await waiter.value == false)
        await settle()
        #expect(gate.waiting == 0 && gate.inFlight == 1)
        gate.release()
        #expect(gate.inFlight == 0)
    }

    @Test func raisingTheLimitStartsWaiters() async {
        let gate = RequestGate(maxConcurrent: 0)
        var got = 0
        for _ in 0..<3 { Task { @MainActor in if await gate.acquire(.background) { got += 1 } } }
        await settle()
        #expect(got == 0, "limit 0 (dormant): nothing runs")
        gate.maxConcurrent = 2
        await settle()
        #expect(got == 2)
    }

    @Test func backoffGrowsCapsAndResets() {
        let gate = RequestGate(maxConcurrent: 1, random: { 0.5 })  // 0.5 = no jitter
        gate.record("a", failure: .network, now: 0)
        #expect(gate.backoff("a", now: 0)?.until == 30)
        gate.record("a", failure: .server, now: 30)
        #expect(gate.backoff("a", now: 30)?.until == 90)
        for _ in 0..<20 { gate.record("a", failure: .network, now: 100) }
        #expect(gate.backoff("a", now: 100)?.until == 1900, "capped at 30 min")
        #expect(gate.backoff("b", now: 100) == nil, "other identities unaffected")
        gate.record("a", failure: nil, now: 200)
        #expect(gate.backoff("a", now: 200) == nil, "a success clears it")
        gate.record("a", failure: .rateLimited, now: 0)
        #expect(gate.backoff("a", now: 0)?.until == 300 && gate.backoff("a", now: 0)?.rateLimited == true)
        gate.record("c", failure: .badResponse, now: 0)
        #expect(gate.backoff("c", now: 0) == nil, "an unreadable answer is not retried faster or slower")
    }

    @Test func jitterSpreadsRetries() {
        let low = RequestGate(maxConcurrent: 1, random: { 0 })
        let high = RequestGate(maxConcurrent: 1, random: { 0.999 })
        low.record("a", failure: .network, now: 0)
        high.record("a", failure: .network, now: 0)
        #expect(low.backoff("a", now: 0)!.until == 24 && high.backoff("a", now: 0)!.until > 35.9)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct CoordinatorTests {
    func make(_ gate: RequestGate = RequestGate(maxConcurrent: 4), capacity: Int = 64, ttl: TimeInterval = 60,
              clock: TestClock = TestClock(), server: HeldServer<Request, String>) -> FetchCoordinator<Request, String> {
        FetchCoordinator(gate: gate, capacity: capacity, partition: { $0.identity }, ttl: { _ in ttl },
                         clock: { clock.now }, fetch: { await server.fetch($0) })
    }

    @Test func equivalentConcurrentRequestsMakeOneFetch() async {
        let server = HeldServer<Request, String>()
        let coordinator = make(server: server)
        let key = Request(identity: "p1", path: "/search?q=is:pr")
        var answers: [String] = []
        for _ in 0..<10 {
            Task { @MainActor in if let value = await coordinator.value(for: key).value { answers.append(value) } }
        }
        await settle()
        #expect(server.calls.count == 1, "10 callers, 1 request")
        server.answerAll { _ in .value("result") }
        await settle()
        #expect(answers == Array(repeating: "result", count: 10))
        #expect(coordinator.stats.coalesced == 9 && coordinator.stats.started == 1)
    }

    @Test func identitiesNeverShareAnswers() async {
        let server = HeldServer<Request, String>()
        let coordinator = make(server: server)
        var answers: [String: String] = [:]
        for identity in ["p1", "p2"] {
            Task { @MainActor in
                answers[identity] = await coordinator.value(for: Request(identity: identity, path: "/same")).value
            }
        }
        await settle()
        #expect(server.calls.count == 2, "same request, two profiles: two fetches")
        server.answerAll { .value("for-\($0.identity)") }
        await settle()
        #expect(answers == ["p1": "for-p1", "p2": "for-p2"])
        // And the cache keeps them apart too.
        #expect(coordinator.cached(Request(identity: "p1", path: "/same")) == "for-p1")
        #expect(coordinator.cached(Request(identity: "p3", path: "/same")) == nil)
    }

    @Test func cacheServesWithinTtlAndMaxAge() async {
        let server = HeldServer<Request, String>()
        let clock = TestClock()
        let coordinator = make(clock: clock, server: server)
        let key = Request(identity: "p1", path: "/a")
        Task { @MainActor in _ = await coordinator.value(for: key) }
        await settle()
        server.answerAll { _ in .value("v1") }
        await settle()
        clock.now += 30
        #expect(await coordinator.value(for: key).value == "v1")
        #expect(server.calls.count == 1 && coordinator.stats.cacheHits == 1)
        // A caller that wants something fresher than 10 s fetches again.
        Task { @MainActor in _ = await coordinator.value(for: key, maxAge: 10) }
        await settle()
        #expect(server.calls.count == 2)
        server.answerAll { _ in .value("v2") }
        await settle()
        clock.now += 61
        Task { @MainActor in _ = await coordinator.value(for: key) }
        await settle()
        #expect(server.calls.count == 3, "past the ttl")
        server.answerAll { _ in .value("v3") }
        await settle()
    }

    @Test func cancelledCallersStopWaitingAndUnwantedFetchesNeverStart() async {
        let server = HeldServer<Request, String>()
        let gate = RequestGate(maxConcurrent: 1)
        let coordinator = make(gate, server: server)
        // Fill the only slot.
        let first = Task { @MainActor in await coordinator.value(for: Request(identity: "p1", path: "/busy")) }
        await settle()
        // A second request queues behind it; its caller gives up.
        let queued = Task { @MainActor in await coordinator.value(for: Request(identity: "p1", path: "/queued")) }
        await settle()
        queued.cancel()
        #expect(await queued.value.failure == .cancelled)
        server.answerAll { _ in .value("busy") }
        #expect(await first.value.value == "busy")
        await settle()
        #expect(server.calls == [Request(identity: "p1", path: "/busy")], "the abandoned request was never sent")
        #expect(coordinator.stats.droppedBeforeStart == 1 && gate.inFlight == 0)
        // A new caller for the abandoned key starts a fresh fetch.
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/queued")) }
        await settle()
        #expect(server.calls.count == 2)
        server.answerAll { _ in .value("ok") }
        await settle()
    }

    @Test func oneCancelledCallerDoesNotCancelTheOthers() async {
        let server = HeldServer<Request, String>()
        let coordinator = make(server: server)
        let key = Request(identity: "p1", path: "/shared")
        let leaving = Task { @MainActor in await coordinator.value(for: key) }
        let staying = Task { @MainActor in await coordinator.value(for: key) }
        await settle()
        leaving.cancel()
        #expect(await leaving.value.failure == .cancelled)
        server.answerAll { _ in .value("v") }
        #expect(await staying.value.value == "v")
        #expect(coordinator.stats.cancelledWaiters == 1)
    }

    @Test func lateAnswersAfterResetAreDropped() async {
        let server = HeldServer<Request, String>()
        let coordinator = make(server: server)
        let key = Request(identity: "p1", path: "/late")
        let caller = Task { @MainActor in await coordinator.value(for: key) }
        await settle()
        coordinator.reset()
        #expect(await caller.value.failure == .cancelled)
        server.answerAll { _ in .value("late") }
        await settle()
        #expect(coordinator.cached(key) == nil, "an answer from before the reset never lands")
        #expect(coordinator.stats.staleDropped == 1 && coordinator.runningCount == 0)
    }

    @Test func backoffSkipsBackgroundRequestsNotTheUser() async {
        let server = HeldServer<Request, String>()
        let gate = RequestGate(maxConcurrent: 4, random: { 0.5 })
        let clock = TestClock()
        let coordinator = make(gate, clock: clock, server: server)
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/a")) }
        await settle()
        server.answerAll { _ in .failed(.network) }
        await settle()
        #expect(await coordinator.value(for: Request(identity: "p1", path: "/b")).failure == .backingOff)
        #expect(server.calls.count == 1, "background: no request while backing off")
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p2", path: "/b")) }
        await settle()
        #expect(server.calls.count == 2, "another profile is not held back")
        server.answerAll { _ in .value("ok") }
        await settle()
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/b"), priority: .user) }
        await settle()
        #expect(server.calls.count == 3, "the user may retry after a network error")
        server.answerAll { _ in .failed(.rateLimited) }
        await settle()
        #expect(await coordinator.value(for: Request(identity: "p1", path: "/c"), priority: .user).failure == .backingOff,
                "but not into a rate limit")
        clock.now += 3601
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/c")) }
        await settle()
        #expect(server.calls.count == 4, "after the backoff, requests resume")
        server.answerAll { _ in .value("ok") }
        await settle()
    }

    @Test func requestsQueuedWhenTheNetworkFailsAreNotSent() async {
        let server = HeldServer<Request, String>()
        let gate = RequestGate(maxConcurrent: 1, random: { 0.5 })
        let coordinator = make(gate, server: server)
        var failures: [FetchFailure] = []
        for index in 0..<5 {
            Task { @MainActor in
                if let failure = await coordinator.value(for: Request(identity: "p1", path: "/\(index)")).failure {
                    failures.append(failure)
                }
            }
        }
        await settle()
        #expect(server.calls.count == 1 && gate.waiting == 4)
        server.answerAll { _ in .failed(.network) }
        await settle()
        #expect(server.calls.count == 1, "the 4 queued requests of that profile were not sent")
        #expect(failures.filter { $0 == .backingOff }.count == 4 && failures.contains(.network))
    }

    @Test func aUserJoiningAQueuedBackgroundFetchLiftsIt() async {
        let server = HeldServer<Request, String>()
        let gate = RequestGate(maxConcurrent: 1)
        let coordinator = make(gate, server: server)
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/running")) }
        await settle()
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/other")) }
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/shared")) }
        await settle()
        // A click on a folder whose search is already queued in the background.
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/shared"), priority: .user) }
        await settle()
        server.answerAll { _ in .value("x") }
        await settle()
        #expect(server.calls.map(\.path) == ["/running", "/shared"], "the joined fetch went before older background work")
        server.answerAll { _ in .value("x") }
        await settle()
        server.answerAll { _ in .value("x") }
        await settle()
    }

    @Test func aUserJoiningIsNotRefusedByANetworkBackoff() async {
        let server = HeldServer<Request, String>()
        let gate = RequestGate(maxConcurrent: 1, random: { 0.5 })
        let coordinator = make(gate, server: server)
        Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/a")) }
        await settle()
        let background = Task { @MainActor in await coordinator.value(for: Request(identity: "p1", path: "/b")) }
        await settle()
        let user = Task { @MainActor in await coordinator.value(for: Request(identity: "p1", path: "/b"), priority: .user) }
        await settle()
        server.answerAll { _ in .failed(.network) }  // backoff starts while /b waits
        await settle()
        #expect(server.calls.count == 2, "the click's fetch is still sent")
        server.answerAll { _ in .value("ok") }
        let userValue = await user.value.value
        let backgroundValue = await background.value.value
        #expect(userValue == "ok" && backgroundValue == "ok")
    }

    @Test func cacheIsBounded() async {
        let server = HeldServer<Request, String>()
        let coordinator = make(capacity: 3, server: server)
        for index in 0..<10 {
            Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/\(index)")) }
        }
        await settle()
        server.answerAll { .value($0.path) }
        await settle()
        #expect(coordinator.cachedCount == 3)
    }

    @Test func concurrencyLimitHoldsAcrossKeys() async {
        let server = HeldServer<Request, String>()
        let gate = RequestGate(maxConcurrent: 4)
        let coordinator = make(gate, server: server)
        for index in 0..<20 {
            Task { @MainActor in _ = await coordinator.value(for: Request(identity: "p1", path: "/\(index)")) }
        }
        await settle()
        #expect(server.heldCount == 4 && gate.waiting == 16)
        while server.heldCount > 0 {
            server.answerAll { .value($0.path) }
            await settle()
        }
        #expect(server.calls.count == 20 && gate.peakInFlight == 4 && gate.inFlight == 0)
    }
}

@Suite struct BoundedCacheTests {
    @Test func evictsLeastRecentlyUsed() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache.set("a", 1)
        cache.set("b", 2)
        _ = cache.get("a")
        cache.set("c", 3)
        #expect(cache.peek("a") == 1 && cache.peek("b") == nil && cache.peek("c") == 3 && cache.evictions == 1)
    }
}
