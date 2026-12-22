import Foundation

public struct Summary: CustomStringConvertible {
    public let count: Int
    public let mean, stddev, min, p50, p95, p99, max: Double
    public init(_ values: [Double]) {
        count = values.count
        guard !values.isEmpty else { mean = 0; stddev = 0; min = 0; p50 = 0; p95 = 0; p99 = 0; max = 0; return }
        let s = values.sorted()
        func pct(_ p: Double) -> Double {
            let r = p * Double(s.count - 1); let lo = Int(r.rounded(.down)), hi = Swift.min(lo + 1, s.count - 1)
            return s[lo] + (s[hi] - s[lo]) * (r - Double(lo))
        }
        let m = s.reduce(0, +) / Double(s.count)
        mean = m
        stddev = (s.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(s.count)).squareRoot()
        min = s.first!; max = s.last!; p50 = pct(0.5); p95 = pct(0.95); p99 = pct(0.99)
    }
    public var description: String {
        String(format: "n=%d mean=%.2f sd=%.2f min=%.2f p50=%.2f p95=%.2f p99=%.2f max=%.2f",
               count, mean, stddev, min, p50, p95, p99, max)
    }
    public var json: [String: Any] {
        ["n": count, "mean": mean, "sd": stddev, "min": min, "p50": p50, "p95": p95, "p99": p99, "max": max]
    }
}

/// Least-squares fit y = a + b x.
public func linearFit(_ x: [Double], _ y: [Double]) -> (a: Double, b: Double) {
    let n = Double(x.count)
    guard n >= 2 else { return (y.first ?? 0, 0) }
    let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
    var sxy = 0.0, sxx = 0.0
    for i in 0..<x.count { sxy += (x[i] - mx) * (y[i] - my); sxx += (x[i] - mx) * (x[i] - mx) }
    let b = sxx == 0 ? 0 : sxy / sxx
    return (my - b * mx, b)
}

public enum MachClock {
    public static let timebase: (numer: UInt64, denom: UInt64) = {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return (UInt64(tb.numer), UInt64(tb.denom))
    }()
    @inline(__always) public static func now() -> UInt64 { mach_absolute_time() }
    @inline(__always) public static func seconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
    @inline(__always) public static func ticks(seconds s: Double) -> UInt64 {
        UInt64(s * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }
}
