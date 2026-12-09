import Foundation

/// Latency samples in milliseconds and their percentiles (nearest rank, so
/// every reported value is one that was measured).
public struct LatencyStats: Sendable, Equatable {
    public private(set) var samples: [Double] = []

    public init(_ samples: [Double] = []) {
        self.samples = samples
    }

    public mutating func add(_ milliseconds: Double) {
        samples.append(milliseconds)
    }

    public var count: Int { samples.count }

    /// The |p|th percentile (0…100), nil without samples.
    public func percentile(_ p: Double) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let rank = Int((min(max(p, 0), 100) / 100 * Double(sorted.count)).rounded(.up))
        return sorted[max(rank, 1) - 1]
    }

    public var p50: Double? { percentile(50) }
    public var p95: Double? { percentile(95) }
    public var p99: Double? { percentile(99) }
    public var maximum: Double? { samples.max() }
    public var mean: Double? { samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count) }

    /// "n=40 p50=3.1 p95=8.0 p99=12.4 max=12.4" (milliseconds).
    public var summary: String {
        func f(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "-" }
        return "n=\(count) p50=\(f(p50)) p95=\(f(p95)) p99=\(f(p99)) max=\(f(maximum))"
    }
}
