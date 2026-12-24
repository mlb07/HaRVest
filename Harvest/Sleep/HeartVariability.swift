import Accelerate
import Foundation

/// Beat-to-beat variability (RMSSD) in 5-minute blocks.
///
/// Three things spoil it on a wrist: packets joined wrongly, short noisy moments when the
/// wrist moves, and a few milliseconds of timing noise on every beat. Each is handled here.
enum HeartVariability {
    struct Block: Equatable {
        let index: Int
        let milliseconds: Double
    }

    static let blockLength = 300.0
    private static let pairsNeeded = 60
    /// Beats left out on each side of one that doesn't fit its neighbors.
    private static let margin = 10
    /// The most timing noise, in milliseconds a beat, that is ever taken out.
    private static let mostNoise = 12.0

    /// Blocks with enough clean beats. Empty when the signal is too noisy to trust.
    static func blocks(_ readings: [OvernightReading], from start: Date) -> [Block] {
        let beats = joined(readings, from: start)
        let count = beats.intervals.count
        guard count > 1 else { return [] }

        let misfit = misfits(beats.intervals)
        let clean = widened(misfit).map { !$0 }
        // A block with more than one misfit in ten beats is mostly noise.
        var fit: [Int: (beats: Int, misfits: Int)] = [:]
        for index in 0..<count {
            let block = Int((beats.times[index] / blockLength).rounded(.down))
            fit[block, default: (0, 0)].beats += 1
            if misfit[index] { fit[block]!.misfits += 1 }
        }

        var sums: [Int: (total: Double, pairs: Int)] = [:]
        for index in 1..<count where clean[index] && clean[index - 1] && !beats.breaks[index] {
            let block = Int((beats.times[index] / blockLength).rounded(.down))
            let step = beats.intervals[index] - beats.intervals[index - 1]
            sums[block, default: (0, 0)].total += step * step
            sums[block]!.pairs += 1
        }
        let raw = sums.filter { $0.value.pairs >= pairsNeeded && fit[$0.key]!.misfits * 10 <= fit[$0.key]!.beats }
            .map { Block(index: $0.key, milliseconds: ($0.value.total / Double($0.value.pairs)).squareRoot()) }
            .filter { $0.milliseconds > 0 }
            .sorted { $0.index < $1.index }
        guard let typical = middle(raw.map(\.milliseconds)) else { return [] }

        let usable = clean.indices.map { clean[$0] && !beats.breaks[$0] }
        guard let noise = timingNoise(beats.intervals, usable: usable) else { return raw }
        // Independent timing errors add six times their square to the squared RMSSD.
        // Some fast variation is real, so only the part above the usual share comes out.
        let added = 6 * noise * noise, whole = typical * typical
        if noise > 15, added > whole / 10 { return [] }
        let kept = min(1, max(0.15, 1.2 - 2.6 * added / whole))
        let removed = min((1 - kept) * whole, 6 * mostNoise * mostNoise)
        let factor = ((whole - removed) / whole).squareRoot()
        return raw.map { Block(index: $0.index, milliseconds: $0.milliseconds * factor) }
    }

    /// Beats in order, with a clock that follows the packets. A packet without a beat is
    /// normal at a slow pulse, so only a real mismatch in time counts as a break.
    static func joined(_ readings: [OvernightReading], from start: Date)
        -> (times: [Double], intervals: [Double], breaks: [Bool]) {
        var times: [Double] = [], intervals: [Double] = [], breaks: [Bool] = []
        for reading in readings {
            let stamp = reading.time.timeIntervalSince(start)
            for value in reading.intervals where value > 250 && value < 2_500 {
                if let last = times.last, abs(last + value / 1000 - stamp) <= 1.5 {
                    let next = last + value / 1000
                    times.append(next + 0.02 * (stamp - 0.8 - next))
                    breaks.append(false)
                } else {
                    times.append(stamp)
                    breaks.append(true)
                }
                intervals.append(value)
            }
        }
        return (times, intervals, breaks)
    }

    /// Missed, doubled and early beats differ by 20% or more from the middle of nine.
    private static func misfits(_ intervals: [Double]) -> [Bool] {
        let last = intervals.count - 1
        return intervals.indices.map { index in
            let value = intervals[index]
            let nearby = (index - 4...index + 4).map { intervals[min(max($0, 0), last)] }.sorted()[4]
            return value <= 300 || value >= 2_000 || abs(value / nearby - 1) >= 0.2
        }
    }

    private static func widened(_ marks: [Bool]) -> [Bool] {
        var result = marks
        for index in marks.indices where marks[index] {
            for near in max(0, index - margin)...min(marks.count - 1, index + margin) { result[near] = true }
        }
        return result
    }

    /// Timing noise a beat, in milliseconds, from the fastest changes in clean stretches of
    /// 32 beats. Breathing and other real rhythms are mostly slower than that.
    private static func timingNoise(_ intervals: [Double], usable: [Bool]) -> Double? {
        let length = 32
        guard intervals.count >= length else { return nil }
        var levels: [Double] = []
        var stretch = [Double](repeating: 0, count: length)
        for start in stride(from: 0, through: intervals.count - length, by: length / 2) {
            guard usable[start..<start + length].allSatisfy({ $0 }) else { continue }
            let mean = vDSP.mean(intervals[start..<start + length])
            var slope = 0.0
            for index in 0..<length { slope += (intervals[start + index] - mean) * Self.position[index] }
            slope /= Self.positionPower
            for index in 0..<length {
                stretch[index] = (intervals[start + index] - mean - slope * Self.position[index]) * Self.hann[index]
            }
            var level = 0.0
            for wave in Self.waves {
                let real = vDSP.dot(stretch, wave.cosine), imaginary = vDSP.dot(stretch, wave.sine)
                level += (real * real + imaginary * imaginary) / Self.hannPower / wave.gain
            }
            levels.append(level / Double(Self.waves.count))
        }
        guard levels.count >= 20 else { return nil }
        levels.sort()
        let place = Double(levels.count - 1) * 0.25, low = Int(place)
        let high = min(low + 1, levels.count - 1)
        return (levels[low] + (levels[high] - levels[low]) * (place - Double(low))).squareRoot()
    }

    private static let position = (0..<32).map { Double($0) - 15.5 }
    private static let positionPower = position.reduce(0) { $0 + $1 * $1 }
    private static let hann = (0..<32).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / 31) }
    private static let hannPower = hann.reduce(0) { $0 + $1 * $1 }
    /// Frequencies from 0.38 to 0.5 changes a beat. An error in one beat's time shortens one
    /// interval and lengthens the next, which is the gain at each frequency.
    private static let waves: [(cosine: [Double], sine: [Double], gain: Double)] = (0...16).compactMap { step in
        let frequency = Double(step) / 32
        guard frequency >= 0.38 else { return nil }
        let angles = (0..<32).map { 2 * .pi * frequency * Double($0) }
        return (angles.map(cos), angles.map(sin), 2 - 2 * cos(2 * .pi * frequency))
    }

    private static func middle(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted(), half = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[half - 1] + sorted[half]) / 2 : sorted[half]
    }
}
