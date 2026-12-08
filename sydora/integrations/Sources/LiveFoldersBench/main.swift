// Live Folders, before and after, on a synthetic GitHub.
//
//   swift run -c release --package-path sydora/integrations LiveFoldersBench [--json]
//
// "before" replays the loop Sydora had until P001 (LiveFolders.swift at
// e4b8ee7): every live folder of every space refreshed at once, its search
// then, one after another, two requests per pull request. "after" is
// LiveFolderService, the code the app runs now, with the same provider.
// The provider answers from memory after LATENCY_MS: request counts,
// concurrency and duplicates are exact; wall times are of the model, not
// of github.com. CPU and memory of the service are measured in this process.
import Darwin
import Foundation
import SydoraIntegrations

let env = ProcessInfo.processInfo.environment
let profiles = Int(env["PROFILES"] ?? "") ?? 2
let spaces = Int(env["SPACES"] ?? "") ?? 20
let folders = Int(env["FOLDERS"] ?? "") ?? 100
let queriesPerProfile = Int(env["QUERIES"] ?? "") ?? 6
let pullsPerProfile = Int(env["PULLS"] ?? "") ?? 25
let pullsPerQuery = Int(env["PER_QUERY"] ?? "") ?? 8
let latency = Double(env["LATENCY_MS"] ?? "") ?? 30
let visibleSpaces = Int(env["VISIBLE"] ?? "") ?? 1
let json = CommandLine.arguments.contains("--json")

struct Folder {
    let space: Int
    let identity: String
    let query: LiveQuery
}

/// Folders spread over spaces; spaces alternate between profiles; folders
/// reuse a few queries ("my PRs", "review requests") as people do.
let layout: [Folder] = (0..<folders).map { index in
    let space = index % spaces
    let profile = space % profiles
    let query = (index / spaces + space) % queriesPerProfile
    return Folder(space: space, identity: "profile-\(profile)",
                  query: LiveQuery(kind: .pullRequests, query: "is:pr is:open q\(query)"))
}

@MainActor
final class SimGitHub: LiveFolderProvider {
    var requests: [String: Int] = ["search": 0, "head": 0, "checks": 0]
    var seen: [String: Int] = [:]
    var inFlight = 0
    var peak = 0
    var offline = false

    private func serve(_ kind: String, _ resource: String) async -> Bool {
        requests[kind, default: 0] += 1
        seen[resource, default: 0] += 1
        inFlight += 1
        peak = max(peak, inFlight)
        if latency > 0 { try? await Task.sleep(for: .milliseconds(latency)) }
        inFlight -= 1
        return !offline
    }

    func search(_ query: LiveQuery, identity: String) async -> FetchResult<LiveSearch> {
        guard await serve("search", identity + query.query) else { return .failed(.network) }
        let seed = Int(query.query.dropFirst("is:pr is:open q".count)) ?? 0
        let entries = (0..<pullsPerQuery).map { offset in
            let number = (seed * 3 + offset) % pullsPerProfile + 1
            return LiveEntry(url: "https://github.com/acme/\(identity)/pull/\(number)", title: "PR \(number)")
        }
        return .value(LiveSearch(entries: entries, signedIn: true))
    }

    func headSHA(pullPath: String, identity: String) async -> FetchResult<String> {
        guard await serve("head", identity + pullPath) else { return .failed(.network) }
        return .value(String(repeating: "a", count: 40))
    }

    func checks(pullPath: String, sha: String, identity: String) async -> FetchResult<CheckSummary?> {
        guard await serve("checks", identity + pullPath + sha) else { return .failed(.network) }
        return .value(CheckSummary(state: .success, label: "3 / 3 checks OK"))
    }

    var total: Int { requests.values.reduce(0, +) }
    var duplicates: Int { seen.values.reduce(0) { $0 + $1 - 1 } }
    func resetCounts() {
        requests = ["search": 0, "head": 0, "checks": 0]
        seen = [:]
        peak = 0
    }
}

struct Round: Codable {
    let mode: String
    let round: String
    let requests: Int
    let search: Int
    let head: Int
    let checks: Int
    let duplicates: Int
    let peakConcurrency: Int
    let wallMs: Double
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

/// The loop before P001, request for request.
@MainActor
func before(_ server: SimGitHub, round: String) async -> Round {
    server.resetCounts()
    let start = now()
    await withTaskGroup(of: Void.self) { group in
        for folder in layout {
            group.addTask {
                guard let search = await server.search(folder.query, identity: folder.identity).value else { return }
                for entry in search.entries {
                    guard let path = LiveFolderService.pullPath(entry.url),
                          let sha = await server.headSHA(pullPath: path, identity: folder.identity).value else { continue }
                    _ = await server.checks(pullPath: path, sha: sha, identity: folder.identity)
                }
            }
        }
    }
    return Round(mode: "before", round: round, requests: server.total, search: server.requests["search"]!,
                 head: server.requests["head"]!, checks: server.requests["checks"]!, duplicates: server.duplicates,
                 peakConcurrency: server.peak, wallMs: now() - start)
}

final class Clock: @unchecked Sendable { var now: TimeInterval = 0 }

@MainActor
func after(_ service: LiveFolderService, _ server: SimGitHub, round: String, only spacesShown: Set<Int>?) async -> Round {
    server.resetCounts()
    let start = now()
    await withTaskGroup(of: Void.self) { group in
        for folder in layout where spacesShown?.contains(folder.space) ?? true {
            group.addTask {
                _ = await service.refresh(folder.query, identity: folder.identity, entries: { _, _ in true },
                                          checks: { _, _ in })
            }
        }
    }
    return Round(mode: spacesShown == nil ? "after-all-spaces" : "after-visible", round: round, requests: server.total,
                 search: server.requests["search"]!, head: server.requests["head"]!,
                 checks: server.requests["checks"]!, duplicates: server.duplicates,
                 peakConcurrency: server.peak, wallMs: now() - start)
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func cpuMs() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func ms(_ t: timeval) -> Double { Double(t.tv_sec) * 1000 + Double(t.tv_usec) / 1000 }
    return ms(usage.ru_utime) + ms(usage.ru_stime)
}

@MainActor
func main() async {
    var rounds: [Round] = []
    let server = SimGitHub()
    rounds.append(await before(server, round: "cold"))
    rounds.append(await before(server, round: "+5min"))

    let clock = Clock()
    let shown = Set(0..<visibleSpaces)
    for scope in [nil, shown] as [Set<Int>?] {
        let service = LiveFolderService(provider: server, clock: { clock.now })
        clock.now = 0
        rounds.append(await after(service, server, round: "cold", only: scope))
        clock.now += 300
        rounds.append(await after(service, server, round: "+5min", only: scope))
    }

    // Connectivity lost: every request fails. The next round must not storm
    // (backoff per profile); after the backoff and with the network back,
    // it recovers.
    let service = LiveFolderService(provider: server, gate: RequestGate(maxConcurrent: 4, random: { 0.5 }),
                                    clock: { clock.now })
    clock.now = 10_000
    server.offline = true
    rounds.append(await after(service, server, round: "offline", only: nil))
    clock.now += 5
    rounds.append(await after(service, server, round: "offline+5s", only: nil))
    server.offline = false
    clock.now += 3600
    rounds.append(await after(service, server, round: "recovered", only: nil))

    // Overhead of the service itself: zero latency, many refreshes from cache.
    let quiet = SimGitHub()
    let warm = LiveFolderService(provider: quiet, clock: { clock.now })
    let memoryBefore = footprintMB()
    for folder in layout {
        _ = await warm.refresh(folder.query, identity: folder.identity, entries: { _, _ in true }, checks: { _, _ in })
    }
    let memoryAfter = footprintMB()
    let iterations = 20
    let cpuStart = cpuMs()
    let wallStart = now()
    for _ in 0..<iterations {
        for folder in layout {
            _ = await warm.refresh(folder.query, identity: folder.identity, entries: { _, _ in true }, checks: { _, _ in })
        }
    }
    let refreshes = Double(iterations * layout.count)
    let overhead = (cpu: (cpuMs() - cpuStart) / refreshes * 1000, wall: (now() - wallStart) / refreshes * 1000)
    let stats = warm.stats

    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for round in rounds { print(String(decoding: try! encoder.encode(round), as: UTF8.self)) }
        print(#"{"metric":"service_cpu_us_per_cached_folder_refresh","value":\#(overhead.cpu)}"#)
        print(#"{"metric":"service_footprint_delta_mb_100_folders","value":\#(memoryAfter - memoryBefore)}"#)
        return
    }
    print("Scenario: \(profiles) profiles, \(spaces) spaces, \(folders) live folders, \(queriesPerProfile) distinct queries/profile, "
          + "\(pullsPerQuery) PRs per query from \(pullsPerProfile)/profile, latency \(Int(latency)) ms, visible spaces \(visibleSpaces)")
    print("mode\tround\trequests\tsearch\thead\tchecks\tduplicates\tpeak\twall_ms")
    for r in rounds {
        print("\(r.mode)\t\(r.round)\t\(r.requests)\t\(r.search)\t\(r.head)\t\(r.checks)\t\(r.duplicates)\t\(r.peakConcurrency)\t\(String(format: "%.0f", r.wallMs))")
    }
    print(String(format: "service overhead per folder refresh served from cache: %.1f µs CPU, %.1f µs wall", overhead.cpu, overhead.wall))
    print(String(format: "process footprint after caching 100 folders: %+.2f MB (cached entries: %d)", memoryAfter - memoryBefore, stats.cached))
}

await main()
