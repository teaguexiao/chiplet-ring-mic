import Accelerate
import Foundation

/// Test signal + matched filter for end-to-end latency measurement.
public enum Chirp {
    /// Hann-windowed linear sweep, inside the ring's 8 kHz passband.
    public static func make(rate: Double, f0: Double = 400, f1: Double = 3200, duration: Double = 0.12) -> [Float] {
        let n = Int(rate * duration)
        let k = (f1 - f0) / duration
        return (0..<n).map { i in
            let t = Double(i) / rate
            let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(n - 1))
            return Float(w * sin(2 * .pi * (f0 * t + 0.5 * k * t * t)))
        }
    }

    public struct Hit { public let index: Double; public let score: Double }

    /// Finds the template start in `signal[from..<to]` by normalized cross-correlation.
    /// `index` is fractional (parabolic interpolation), `score` in 0...1.
    public static func detect(_ signal: [Float], template: [Float], from: Int, to: Int) -> Hit? {
        let lo = max(0, from), hi = min(signal.count, to + template.count)
        let m = template.count
        guard hi - lo > m else { return nil }
        let seg = Array(signal[lo..<hi])
        let outN = seg.count - m + 1
        var corr = [Float](repeating: 0, count: outN)
        seg.withUnsafeBufferPointer { s in
            template.withUnsafeBufferPointer { t in
                vDSP_conv(s.baseAddress!, 1, t.baseAddress!, 1, &corr, 1, vDSP_Length(outN), vDSP_Length(m))
            }
        }
        // Running energy of the window for normalization.
        var tEnergy: Float = 0
        vDSP_svesq(template, 1, &tEnergy, vDSP_Length(m))
        var energy = [Float](repeating: 0, count: outN)
        var acc: Double = 0
        for i in 0..<m { acc += Double(seg[i] * seg[i]) }
        energy[0] = Float(acc)
        if outN > 1 {
            for i in 1..<outN {
                acc += Double(seg[i + m - 1] * seg[i + m - 1]) - Double(seg[i - 1] * seg[i - 1])
                energy[i] = Float(max(acc, 0))
            }
        }
        var best = -1, bestScore: Float = 0
        for i in 0..<outN {
            let denom = (energy[i] * tEnergy).squareRoot()
            guard denom > 1e-9 else { continue }
            let s = corr[i] / denom
            if s > bestScore { bestScore = s; best = i }
        }
        guard best >= 0 else { return nil }
        var frac = 0.0
        if best > 0 && best < outN - 1 {
            let a = Double(corr[best - 1]), b = Double(corr[best]), c = Double(corr[best + 1])
            let d = a - 2 * b + c
            if abs(d) > 1e-12 { frac = max(-0.5, min(0.5, 0.5 * (a - c) / d)) }
        }
        return Hit(index: Double(lo + best) + frac, score: Double(bestScore))
    }
}
