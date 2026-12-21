// From whoop-activity 1.5.0 (swift/WhoopActivity/Sources/WhoopActivityCore), unchanged.
import Foundation

// Pre-processing. Mirrors whoopact/infer.py and whoopActivity.ts exactly:
//   1. accel in g → 20 Hz by averaging raw samples in 50 ms bins centred on the 20 Hz grid
//      (linear interpolation for empty bins); gaps > 0.5 s split the stream into segments
//   2. segments < 3 s are dropped; 3–10 s segments (duty-cycled bursts) are repeated to fill 10 s
//   3. HR → 1 Hz (linear interpolation, NaN if no sample within 5 s), always over the real 10 s
//   4. 10 s windows (200 samples) with a 5 s hop

private let FS = WhoopActivityConstants.sampleRateHz
private let WIN = WhoopActivityConstants.windowSamples
private let HR_LEN = WhoopActivityConstants.hrLength

/// A contiguous 20 Hz segment: start time and interleaved xyz samples (count × 3), in g.
public struct Segment: Sendable {
    public var t0: Double
    public var accel: [Float]
    public var sampleCount: Int { accel.count / 3 }
}

/// Step 1: resample raw accelerometer samples (any rate, in g) to 20 Hz segments.
public func resampleAccel20Hz(_ samples: [AccelSample], maxGap: Double = 0.5,
                              minLengthS: Double = WhoopActivityConstants.minBurstSeconds) -> [Segment] {
    let s = samples.sorted { $0.t < $1.t }
    var segments: [Segment] = []
    var begin = 0
    var i = 1
    while i <= s.count {
        if i == s.count || s[i].t - s[i - 1].t > maxGap {
            let seg = Array(s[begin..<i])
            begin = i
            if seg.count >= 2, seg[seg.count - 1].t - seg[0].t >= minLengthS {
                let t0 = seg[0].t
                let n = Int(floor((seg[seg.count - 1].t - t0) * FS + 1e-9)) + 1
                var sum = [Double](repeating: 0, count: n * 3)
                var cnt = [Double](repeating: 0, count: n)
                for p in seg {
                    let b = Int(floor((p.t - t0) * FS + 0.5))
                    if b < 0 || b >= n { continue }
                    sum[b * 3] += p.x; sum[b * 3 + 1] += p.y; sum[b * 3 + 2] += p.z; cnt[b] += 1
                }
                var acc = [Float](repeating: 0, count: n * 3)
                var j = 0   // pointer for linear interpolation of empty bins
                for b in 0..<n {
                    if cnt[b] > 0 {
                        for k in 0..<3 { acc[b * 3 + k] = Float(sum[b * 3 + k] / cnt[b]) }
                    } else {
                        let tb = t0 + Double(b) / FS
                        while j < seg.count - 2 && seg[j + 1].t < tb { j += 1 }
                        let a = seg[j], c = seg[j + 1]
                        let w = (tb - a.t) / max(c.t - a.t, 1e-9)
                        acc[b * 3] = Float(a.x + w * (c.x - a.x))
                        acc[b * 3 + 1] = Float(a.y + w * (c.y - a.y))
                        acc[b * 3 + 2] = Float(a.z + w * (c.z - a.z))
                    }
                }
                segments.append(Segment(t0: t0, accel: acc))
            }
        }
        i += 1
    }
    return segments
}

/// Step 3: heart rate at the given (1 Hz) timestamps; NaN if no valid sample within `maxGap` seconds.
public func hrAt1Hz(_ hr: [HrSample], times: [Double], maxGap: Double = 5) -> [Float] {
    let h = hr.filter { $0.bpm.isFinite && $0.bpm > 25 && $0.bpm < 230 }.sorted { $0.t < $1.t }
    var out = [Float](repeating: .nan, count: times.count)
    if h.count < 2 { return out }
    var j = 0
    for (i, t) in times.enumerated() {
        while j < h.count - 2 && h[j + 1].t < t { j += 1 }
        let a = h[j], b = h[j + 1]
        let near = min(abs(a.t - t), abs(b.t - t))
        if near > maxGap { continue }
        let w = min(1, max(0, (t - a.t) / max(b.t - a.t, 1e-9)))
        out[i] = Float(a.bpm + w * (b.bpm - a.bpm))
    }
    return out
}

/// Steps 1–4: raw samples → model-ready windows.
public func makeWindows(accel: [AccelSample], hr: [HrSample] = [], restingHr: Double = 60,
                        hopS: Double = WhoopActivityConstants.gridSeconds) -> Windows {
    let hop = Int((hopS * FS).rounded())
    var accW: [Float] = [], hrW: [Float] = [], starts: [Double] = []
    for seg in resampleAccel20Hz(accel) {
        var acc = seg.accel
        if acc.count / 3 < WIN {                    // short burst: repeat it to fill the 10 s window
            let m = acc.count / 3
            var tiled = [Float](repeating: 0, count: WIN * 3)
            for i in 0..<WIN { for k in 0..<3 { tiled[i * 3 + k] = acc[(i % m) * 3 + k] } }
            acc = tiled                             // (HR still comes from the real 10 s after t0)
        }
        let n = acc.count / 3
        let secs = (0..<(Int(ceil(Double(n) / FS)) + 1)).map { seg.t0 + Double($0) }
        let h1 = hrAt1Hz(hr, times: secs)
        var s = 0
        while s + WIN <= n {
            accW.append(contentsOf: acc[(s * 3)..<((s + WIN) * 3)])
            let base = s / Int(FS)
            for k in 0..<HR_LEN { hrW.append(base + k < h1.count ? h1[base + k] : .nan) }
            starts.append(seg.t0 + Double(s) / FS)
            s += hop
        }
    }
    var valid = [Bool](), elev = [Double]()
    for w in 0..<starts.count {
        let hw = hrW[(w * HR_LEN)..<((w + 1) * HR_LEN)]
        let ok = hw.allSatisfy { $0.isFinite }
        valid.append(ok)
        if ok {
            let s = hw.map(Double.init).sorted()
            elev.append((s[4] + s[5]) / 2 - restingHr)
        } else {
            elev.append(.nan)
        }
    }
    return Windows(accel: accW, hr: hrW, starts: starts, hrValid: valid, hrElev: elev)
}

/// Row-wise softmax of a flat [rows × nClasses] logits array.
/// RMS of the dynamic acceleration (window mean removed) of window `i`, g.
public func motionRms(_ w: Windows, _ i: Int) -> Double {
    let WIN = WhoopActivityConstants.windowSamples, o = i * WIN * 3
    var m = [0.0, 0.0, 0.0]
    for s in 0..<WIN { for k in 0..<3 { m[k] += Double(w.accel[o + s * 3 + k]) / Double(WIN) } }
    var acc = 0.0
    for s in 0..<WIN { for k in 0..<3 { let d = Double(w.accel[o + s * 3 + k]) - m[k]; acc += d * d } }
    return (acc / Double(WIN)).squareRoot()
}

/// Stage-2 input, row-major [T, nClasses + 4]: log-probs, log motion, HR elevation / 30, HR valid, log gap.
public func temporalFeatures(probs: [[Float]], rms: [Double], hrElev: [Double], t: [Double]) -> [Float] {
    guard let nC = probs.first?.count else { return [] }
    let F = nC + 4, floor = log(1e-4)
    var out = [Float](repeating: 0, count: probs.count * F)
    for i in 0..<probs.count {
        let o = i * F
        for c in 0..<nC { out[o + c] = Float(max(log(max(Double(probs[i][c]), 1e-6)), floor)) }
        out[o + nC] = Float(log(rms[i] + 0.01))
        let hv = hrElev[i].isFinite
        out[o + nC + 1] = hv ? Float(min(120, max(-30, hrElev[i])) / 30) : 0
        out[o + nC + 2] = hv ? 1 : 0
        let gap = i == 0 ? 3600 : min(3600, max(0, t[i] - t[i - 1]))
        out[o + nC + 3] = Float(log1p(gap / WhoopActivityConstants.gridSeconds))
    }
    return out
}

public func softmax(_ logits: [Float], nClasses: Int) -> [[Float]] {
    stride(from: 0, to: logits.count, by: nClasses).map { r in
        let row = logits[r..<(r + nClasses)]
        let m = row.max() ?? 0
        let e = row.map { exp(Double($0 - m)) }
        let sum = e.reduce(0, +)
        return e.map { Float($0 / sum) }
    }
}
