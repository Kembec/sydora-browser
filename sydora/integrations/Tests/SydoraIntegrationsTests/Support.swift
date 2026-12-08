import Foundation
@testable import SydoraIntegrations

/// Lets every task queued on the main actor run until nothing moves.
@MainActor
func settle() async {
    for _ in 0..<50 { await Task.yield() }
}

@MainActor
final class TestClock {
    var now: TimeInterval = 1000
}

/// A fake server: records each fetch and holds it until the test answers.
@MainActor
final class HeldServer<Key: Hashable & Sendable, Value: Sendable> {
    private(set) var calls: [Key] = []
    private var held: [(key: Key, resume: CheckedContinuation<FetchResult<Value>, Never>)] = []
    var heldCount: Int { held.count }

    func fetch(_ key: Key) async -> FetchResult<Value> {
        calls.append(key)
        return await withCheckedContinuation { held.append((key, $0)) }
    }

    func answer(_ key: Key, _ result: FetchResult<Value>) {
        guard let index = held.firstIndex(where: { $0.key == key }) else { return }
        held.remove(at: index).resume.resume(returning: result)
    }

    func answerAll(_ result: (Key) -> FetchResult<Value>) {
        let all = held
        held.removeAll()
        for (key, resume) in all { resume.resume(returning: result(key)) }
    }
}

struct Request: Hashable, Sendable {
    let identity: String
    let path: String
}
