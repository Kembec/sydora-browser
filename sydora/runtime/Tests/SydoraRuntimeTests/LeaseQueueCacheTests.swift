import Foundation
import Testing
@testable import SydoraRuntime

private let t0 = Date(timeIntervalSinceReferenceDate: 2_000_000)
private let pageA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000000")!
private let pageB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000000")!

@Suite struct LeaseRegistryTests {
    @Test func acquireRenewReleaseExpire() throws {
        var registry = LeaseRegistry()
        let lease = try #require(Optional(registry.acquire(page: pageA, owner: "chat-1", reason: .agent, duration: 60, now: t0)).flatMap { $0 })
        #expect(registry.isHeld(pageA, now: t0.addingTimeInterval(59)))
        #expect(!registry.isHeld(pageA, now: t0.addingTimeInterval(60)))
        let r1 = registry.renew(lease.id, duration: 60, now: t0.addingTimeInterval(30))
        #expect(r1)
        #expect(registry.isHeld(pageA, now: t0.addingTimeInterval(89)))
        let r2 = registry.release(lease.id)
        #expect(r2?.id == lease.id)
        #expect(!registry.isHeld(pageA, now: t0))
        let r3 = registry.release(lease.id)
        #expect(r3 == nil)
    }

    @Test func sameOwnerAgainRenewsTheSameLease() throws {
        var registry = LeaseRegistry()
        let first = try #require(Optional(registry.acquire(page: pageA, owner: "o", reason: .agent, duration: 10, now: t0)).flatMap { $0 })
        let second = try #require(Optional(registry.acquire(page: pageA, owner: "o", reason: .agent, duration: 10, now: t0.addingTimeInterval(5))).flatMap { $0 })
        #expect(first.id == second.id)
        #expect(second.expiresAt == t0.addingTimeInterval(15))
        #expect(registry.leases.count == 1)
    }

    @Test func expiredLeasesGoAndCannotBeRenewed() throws {
        var registry = LeaseRegistry()
        let lease = try #require(Optional(registry.acquire(page: pageA, owner: "o", reason: .devtools, duration: 10, now: t0)).flatMap { $0 })
        let r4 = registry.renew(lease.id, duration: 10, now: t0.addingTimeInterval(11))
        #expect(!r4)
        let r5 = registry.expire(now: t0.addingTimeInterval(11))
        #expect(r5.map(\.id) == [lease.id])
        #expect(registry.leases.isEmpty)
    }

    @Test func releaseAllByOwnerAndByPage() {
        var registry = LeaseRegistry()
        _ = registry.acquire(page: pageA, owner: "x", reason: .agent, duration: 60, now: t0)
        _ = registry.acquire(page: pageB, owner: "x", reason: .agent, duration: 60, now: t0)
        _ = registry.acquire(page: pageA, owner: "y", reason: .devtools, duration: 60, now: t0)
        let r6 = registry.releaseAll(owner: "x")
        #expect(r6.count == 2)
        #expect(registry.heldPages(now: t0) == [pageA])
        let r7 = registry.releaseAll(page: pageA)
        #expect(r7.count == 1)
        #expect(registry.leases.isEmpty)
    }

    @Test func backpressurePerOwnerAndBoundedDuration() {
        var registry = LeaseRegistry(maxPerOwner: 2, maxDuration: 100)
        let r8 = registry.acquire(page: UUID(), owner: "o", reason: .agent, duration: 1_000, now: t0)
        #expect(r8?.expiresAt == t0.addingTimeInterval(100))
        let r9 = registry.acquire(page: UUID(), owner: "o", reason: .agent, duration: 10, now: t0)
        #expect(r9 != nil)
        let r10 = registry.acquire(page: UUID(), owner: "o", reason: .agent, duration: 10, now: t0)
        #expect(r10 == nil)
        let r11 = registry.acquire(page: UUID(), owner: "other", reason: .agent, duration: 10, now: t0)
        #expect(r11 != nil)
        // Once some run out, the owner may take more.
        let r12 = registry.acquire(page: UUID(), owner: "o", reason: .agent, duration: 10, now: t0.addingTimeInterval(11))
        #expect(r12 != nil)
    }
}

@Suite struct LoadQueueTests {
    private func request(_ n: Int, _ priority: LoadPriority, group: String = "s1", at offset: TimeInterval = 0) -> LoadRequest {
        LoadRequest(pageID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!, priority: priority,
                    group: group, enqueuedAt: t0.addingTimeInterval(offset))
    }

    @Test func aFolderOfFiftyLoadsFourAtATime() {
        var queue = LoadQueue(maxConcurrent: 4)
        for n in 1...50 { queue.enqueue(request(n, .bulk)) }
        let first = queue.next(now: t0)
        #expect(first.count == 4)
        let r13 = queue.next(now: t0)
        #expect(r13.isEmpty)
        queue.finished(first[0].pageID)
        let r14 = queue.next(now: t0)
        #expect(r14.map(\.pageID) == [request(5, .bulk).pageID])
        #expect(queue.pending.count == 45)
    }

    @Test func userBeforeAgentBeforeBulkBeforePrewarm() {
        var queue = LoadQueue(maxConcurrent: 1)
        queue.enqueue(request(1, .prewarm))
        queue.enqueue(request(2, .bulk))
        queue.enqueue(request(3, .agent))
        queue.enqueue(request(4, .user))
        var order: [UUID] = []
        for _ in 0..<4 {
            let started = queue.next(now: t0)
            order += started.map(\.pageID)
            started.forEach { queue.finished($0.pageID) }
        }
        #expect(order == [4, 3, 2, 1].map { request($0, .bulk).pageID })
    }

    @Test func agentsLeaveRoomForTheUser() {
        var queue = LoadQueue(maxConcurrent: 3, maxAgentConcurrent: 2)
        for n in 1...5 { queue.enqueue(request(n, .agent)) }
        let r15 = queue.next(now: t0)
        #expect(r15.count == 2)
        queue.enqueue(request(9, .user))
        let r16 = queue.next(now: t0)
        #expect(r16.map(\.pageID) == [request(9, .user).pageID])
    }

    @Test func duplicatesUpgradeInsteadOfQueueingTwice() {
        var queue = LoadQueue(maxConcurrent: 1)
        let r17 = queue.enqueue(request(1, .bulk))
        #expect(r17)
        let r18 = queue.enqueue(request(1, .bulk))
        #expect(!r18)
        let r19 = queue.enqueue(request(1, .user))
        #expect(r19)
        #expect(queue.pending.count == 1 && queue.pending[0].priority == .user)
        _ = queue.next(now: t0)
        let r20 = queue.enqueue(request(1, .user))
        #expect(!r20, "already loading")
    }

    @Test func leavingASpaceDropsItsSpeculativeLoadsOnly() {
        var queue = LoadQueue(maxConcurrent: 0)
        queue.enqueue(request(1, .prewarm, group: "a"))
        queue.enqueue(request(2, .bulk, group: "a"))
        queue.enqueue(request(3, .prewarm, group: "b"))
        let r21 = queue.cancel(group: "a")
        #expect(r21 == [request(1, .prewarm).pageID])
        #expect(queue.pending.map(\.pageID) == [2, 3].map { request($0, .bulk).pageID })
    }

    @Test func aLoadThatNeverEndsTimesOut() {
        var queue = LoadQueue(maxConcurrent: 1, timeout: 20)
        queue.enqueue(request(1, .bulk))
        queue.enqueue(request(2, .bulk))
        _ = queue.next(now: t0)
        let r22 = queue.next(now: t0.addingTimeInterval(19))
        #expect(r22.isEmpty)
        let r23 = queue.next(now: t0.addingTimeInterval(20))
        #expect(r23.map(\.pageID) == [request(2, .bulk).pageID])
    }
}

@Suite struct ByteBudgetLRUTests {
    @Test func evictsLeastRecentlyUsedToStayUnderCapacity() {
        var cache = ByteBudgetLRU<Int>(capacity: 100)
        let r24 = cache.insert(1, cost: 40)
        #expect(r24.isEmpty)
        let r25 = cache.insert(2, cost: 40)
        #expect(r25.isEmpty)
        cache.touch(1)
        let r26 = cache.insert(3, cost: 40)
        #expect(r26 == [2])
        #expect(cache.totalBytes == 80)
        #expect(cache.contains(1) && cache.contains(3) && !cache.contains(2))
    }

    @Test func reinsertReplacesCostAndOversizeEvictsItself() {
        var cache = ByteBudgetLRU<String>(capacity: 100)
        _ = cache.insert("a", cost: 30)
        _ = cache.insert("a", cost: 50)
        #expect(cache.totalBytes == 50 && cache.count == 1)
        let r27 = cache.insert("huge", cost: 500)
        #expect(r27 == ["a", "huge"])
        #expect(cache.totalBytes == 0)
    }
}

@Suite struct LatencyStatsTests {
    @Test func nearestRankPercentiles() {
        let stats = LatencyStats((1...100).map(Double.init))
        #expect(stats.p50 == 50 && stats.p95 == 95 && stats.p99 == 99 && stats.maximum == 100)
        #expect(LatencyStats([7]).p99 == 7)
        #expect(LatencyStats().p50 == nil)
        #expect(LatencyStats([1, 2, 3]).summary == "n=3 p50=2.0 p95=3.0 p99=3.0 max=3.0")
    }
}

@Suite struct LoadLimitsTests {
    @Test func calmMacLoadsFour() {
        #expect(LoadLimits.maxConcurrent(pressure: .normal, thermal: .nominal, lowPower: false) == 4)
        #expect(LoadLimits.maxConcurrent(pressure: .normal, thermal: .fair, lowPower: false) == 4)
    }

    @Test func heatAndLowPowerNarrowLikePressure() {
        #expect(LoadLimits.maxConcurrent(pressure: .normal, thermal: .serious, lowPower: false) == 2)
        #expect(LoadLimits.maxConcurrent(pressure: .normal, thermal: .nominal, lowPower: true) == 2)
        #expect(LoadLimits.maxConcurrent(pressure: .warning, thermal: .nominal, lowPower: false) == 2)
    }

    @Test func strictestSignalWins() {
        #expect(LoadLimits.maxConcurrent(pressure: .normal, thermal: .critical, lowPower: false) == 1)
        #expect(LoadLimits.maxConcurrent(pressure: .critical, thermal: .nominal, lowPower: true) == 1)
        #expect(LoadLimits.maxConcurrent(pressure: .warning, thermal: .serious, lowPower: true) == 2)
    }

    @Test func agentsNeverExceedTheTotal() {
        #expect(LoadLimits.maxAgentConcurrent(total: 4) == 2)
        #expect(LoadLimits.maxAgentConcurrent(total: 1) == 1)
    }
}
