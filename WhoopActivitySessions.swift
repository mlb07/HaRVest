// From whoop-activity 1.5.0 (swift/WhoopActivity/Sources/WhoopActivityCore), unchanged.
import Foundation

// Per-window class probabilities → workout sessions. Port of whoopact/postprocess.py
// (identical results; checked by the fixture tests).
//
//  1. centred moving average in time (smooth_s)
//  2. workouts from P(workout classes) alone, hysteresis on_thr/off_thr; where a gym-floor type
//     dominates, the lower gym_on_thr/gym_off_thr apply (long rests between sets)
//  3. with HR, an open workout stays open while HR >= resting + hr_keep_bpm
//  4. pauses <= max_gap_s are merged, only between compatible types (same, or both gym-floor)
//  5. drop workouts < min_workout_s, and those whose median HR < resting + min_hr_elev_bpm
//  6. walks found afterwards, only outside workouts (>= min_walk_s, walking share >= min_walk_conf)

private let WIN_S = WhoopActivityConstants.windowSeconds

/// The session parameters to use for windows starting at `t`: the duty-cycled set when windows
/// are ~1 per minute apart (and the card has one), else the continuous set.
/// Session parameters for windows at times `t`: the duty-cycled set when windows are ~1/min apart.
/// `stage1Only`: the probabilities did not go through the temporal model (fallback parameters).
public func sessionParams(for t: [Double], card: ModelCard, stage1Only: Bool = false) -> SessionParams {
    var base = card.postprocess.params, dutySet = card.postprocess.paramsDutyCycled
    if stage1Only, let s1 = card.postprocess.stage1Only { base = s1.params; dutySet = s1.paramsDutyCycled }
    if let duty = dutySet, t.count > 2 {
        let st = t.sorted()
        let d = zip(st.dropFirst(), st).map { $0 - $1 }.sorted()
        let m = d.count / 2
        let med = d.count % 2 == 1 ? d[m] : (d[m - 1] + d[m]) / 2
        if med > WhoopActivityConstants.dutySpacingSeconds { return duty }
    }
    return base
}

private func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
private func round1(_ x: Double) -> Double { (x * 10).rounded() / 10 }

/// Detect workout (and walking) sessions.
/// - Parameters:
///   - probs: per-window class probabilities (rows in `card.classes` order)
///   - t: window start times (seconds), ascending
///   - hrElev: per-window median HR minus resting HR (NaN when unknown), or nil if no HR at all
///   - params: defaults to `sessionParams(for: t, card: card)`
public func detectSessions(probs: [[Float]], t: [Double], hrElev: [Double]? = nil,
                           card: ModelCard, params: SessionParams? = nil, stage1Only: Bool = false,
                           sportLogits: [[Float]]? = nil) -> [Session] {
    let p = params ?? sessionParams(for: t, card: card, stage1Only: stage1Only)
    let classes = card.classes, nC = classes.count, N = probs.count
    if N == 0 { return [] }
    let wc = card.workoutClasses
    let workIdx = wc.map { c in classes.firstIndex(of: c)! }
    let walkIdx = classes.firstIndex(of: "walking")!
    let gym = WhoopActivityConstants.gymFamily

    // prefix sums for the moving averages
    var cw = [Double](repeating: 0, count: N + 1), ck = cw
    var cc = [[Double]](repeating: [Double](repeating: 0, count: N + 1), count: workIdx.count)
    for i in 0..<N {
        var w = 0.0
        for (k, c) in workIdx.enumerated() {
            let v = Double(probs[i][c]); w += v; cc[k][i + 1] = cc[k][i] + v
        }
        cw[i + 1] = cw[i] + w
        ck[i + 1] = ck[i] + Double(probs[i][walkIdx])
    }
    func lowerBound(_ x: Double) -> Int { var lo = 0, hi = N; while lo < hi { let m = (lo + hi) >> 1; if t[m] < x { lo = m + 1 } else { hi = m } }; return lo }
    func upperBound(_ x: Double) -> Int { var lo = 0, hi = N; while lo < hi { let m = (lo + hi) >> 1; if t[m] <= x { lo = m + 1 } else { hi = m } }; return lo }

    var work = [Double](repeating: 0, count: N), walk = work, onT = work, offT = work
    let gymK = wc.map { gym.contains($0) }
    for i in 0..<N {
        let lo = p.smoothS > 0 ? lowerBound(t[i] - p.smoothS / 2) : i
        let hi = p.smoothS > 0 ? upperBound(t[i] + p.smoothS / 2) : i + 1
        let len = Double(hi - lo)
        work[i] = (cw[hi] - cw[lo]) / len
        walk[i] = work[i] + (ck[hi] - ck[lo]) / len      // brief jogs inside a walk still count as walk
        var gymMax = -1.0, otherMax = -1.0
        for k in 0..<cc.count {
            let v = (cc[k][hi] - cc[k][lo]) / len
            if gymK[k] { gymMax = max(gymMax, v) } else { otherMax = max(otherMax, v) }
        }
        let isGym = gymMax >= otherMax
        onT[i] = isGym ? p.gymOnThr : p.onThr
        offT[i] = isGym ? p.gymOffThr : p.offThr
    }
    var keep = [Bool](repeating: false, count: N)
    if let he = hrElev { for i in 0..<N { keep[i] = he[i].isFinite && he[i] >= p.hrKeepBpm } }

    func workSums(_ a: Int, _ b: Int) -> [Double] {
        var s = [Double](repeating: 0, count: workIdx.count)
        for i in a...b { for (k, c) in workIdx.enumerated() { s[k] += Double(probs[i][c]) } }
        return s
    }
    func argmax(_ v: [Double]) -> Int { var k = 0; for (i, x) in v.enumerated() where x > v[k] { k = i }; return k }
    func kind(_ a: Int, _ b: Int) -> String { wc[argmax(workSums(a, b))] }

    func intervals(_ score: [Double], on: [Double], off: [Double], blocked: [Bool]? = nil,
                   useKind: Bool = false, hold: [Bool]? = nil) -> [(Int, Int)] {
        var raw: [(Int, Int)] = []
        var active = false, start = 0
        for i in 0..<N {
            let s = (blocked?[i] ?? false) ? -1.0 : score[i]
            if !active && s >= on[i] { active = true; start = i }
            else if active && s < off[i] && !(hold?[i] ?? false) { raw.append((start, i - 1)); active = false }
        }
        if active { raw.append((start, N - 1)) }
        var merged: [(Int, Int)] = []
        for (a, b) in raw {
            var ok = false
            if let last = merged.last {
                ok = t[a] - (t[last.1] + WIN_S) <= p.maxGapS
                if ok, let bl = blocked, last.1 + 1 < a {
                    for i in (last.1 + 1)..<a where bl[i] { ok = false; break }
                }
                if ok && useKind {
                    let k1 = kind(last.0, last.1), k2 = kind(a, b)
                    ok = k1 == k2 || (gym.contains(k1) && gym.contains(k2))
                }
            }
            if ok { merged[merged.count - 1].1 = b } else { merged.append((a, b)) }
        }
        return merged
    }

    func finish(_ a: Int, _ b: Int, _ type: String, _ conf: Double) -> Session? {
        var medHr: Double? = nil
        if let hrE = hrElev {
            let he = hrE[a...b].filter { $0.isFinite }.sorted()
            if Double(he.count) >= 0.5 * Double(b - a + 1) {
                let m = he.count >> 1
                let med = he.count % 2 == 1 ? he[m] : (he[m - 1] + he[m]) / 2
                medHr = med
                if type != "walking" && med < p.minHrElevBpm { return nil }   // accel said exercise, heart disagrees
            }
        }
        var mean = [Double](repeating: 0, count: nC)
        let cnt = Double(b - a + 1)
        for i in a...b { for c in 0..<nC { mean[c] += Double(probs[i][c]) / cnt } }
        let breakdown = (0..<nC).sorted { mean[$0] > mean[$1] }.filter { mean[$0] >= 0.02 }
            .map { (classes[$0], round3(mean[$0])) }
        let st = t[a], en = t[b] + WIN_S
        return Session(start: st, end: en, durationS: en - st, type: type, confidence: round3(conf),
                       breakdown: breakdown, medianHrAboveRest: medHr.map(round1))
    }

    var sessions: [Session] = []
    var inWorkout = [Bool](repeating: false, count: N)
    for (a, b) in intervals(work, on: onT, off: offT, useKind: true, hold: hrElev == nil ? nil : keep) {
        if t[b] + WIN_S - t[a] < p.minWorkoutS { continue }
        let ws = workSums(a, b), k = argmax(ws), tot = ws.reduce(0, +)
        if var s = finish(a, b, wc[k], ws[k] / max(tot, 1e-9)) {
            if s.type == "sports", let cfg = card.sports, let rows = sportLogits,
               rows.count == t.count, let idx = card.classes.firstIndex(of: "sports"),
               let label = identifySport(logits: Array(rows[a...b]),
                                         parent: probs[a...b].map { $0[idx] }, config: cfg) {
                s.parentType = s.type
                s.type = label.type
                s.sportConfidence = label.confidence
            }
            sessions.append(s)
            for i in a...b { inWorkout[i] = true }
        }
    }
    if p.includeWalks {
        let onW = [Double](repeating: p.onThr, count: N), offW = [Double](repeating: p.offThr, count: N)
        for (a, b) in intervals(walk, on: onW, off: offW, blocked: inWorkout) {
            if t[b] + WIN_S - t[a] < p.minWalkS { continue }
            var wk = 0.0, act = 0.0
            for i in a...b {
                wk += Double(probs[i][walkIdx]); act += Double(probs[i][walkIdx])
                for c in workIdx { act += Double(probs[i][c]) }
            }
            let conf = wk / max(act, 1e-9)
            if conf < p.minWalkConf { continue }
            if let s = finish(a, b, "walking", conf) { sessions.append(s) }
        }
    }
    return sessions.sorted { $0.start < $1.start }
}
