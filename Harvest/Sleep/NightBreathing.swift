import Accelerate
import Foundation

/// Follows breathing through a night from the way it speeds and slows the pulse.
enum NightBreathing {
    private static let rates = BreathingNetwork.rates
    private static let samples = 240
    private static let step = 30.0

    /// Middle breathing rate of the night. Nil when too little of it is clear, when the rate
    /// jumps around, or when an irregular pulse could pass for breathing.
    static func rate(in window: DateInterval, heart: [OvernightReading]) -> Double? {
        let all = windows(in: window, heart: heart), clear = all.compactMap { $0 }.sorted()
        guard clear.count >= 6, Double(clear.count) >= 0.35 * Double(all.count),
              part(0.9, of: clear) - part(0.1, of: clear) <= 8 else { return nil }
        // Every beat counts here: cleaning would hide the irregular ones.
        let (times, intervals) = timeline(in: window, heart: heart)
        guard zigzag(times, intervals) >= -0.6 else { return nil }
        return median(clear)
    }

    /// How strongly long and short beats alternate, from -1 (every beat) to 1 (never).
    static func zigzag(_ times: [Double], _ intervals: [Double]) -> Double {
        var pairs: [(Double, Double)] = []
        for index in times.indices.dropFirst(2) where times[index] - times[index - 1] < 4 && times[index - 1] - times[index - 2] < 4 {
            pairs.append((intervals[index - 1] - intervals[index - 2], intervals[index] - intervals[index - 1]))
        }
        guard pairs.count > 1 else { return 0 }
        let count = Double(pairs.count), a = pairs.reduce(0) { $0 + $1.0 } / count, b = pairs.reduce(0) { $0 + $1.1 } / count
        let both = pairs.reduce(0) { $0 + ($1.0 - a) * ($1.1 - b) }
        let size = (pairs.reduce(0) { $0 + pow($1.0 - a, 2) } * pairs.reduce(0) { $0 + pow($1.1 - b, 2) }).squareRoot()
        return size > 0 ? both / size : 0
    }

    private static func part(_ share: Double, of sorted: [Double]) -> Double {
        let at = share * Double(sorted.count - 1), low = Int(at)
        return low + 1 < sorted.count ? sorted[low] + (at - Double(low)) * (sorted[low + 1] - sorted[low]) : sorted[low]
    }

    /// Breaths a minute for each five minutes. Nil where breathing is not clear.
    static func windows(in window: DateInterval, heart: [OvernightReading]) -> [Double?] {
        let count = Int(window.duration / 300)
        guard count > 0 else { return [] }
        let none = [Double?](repeating: nil, count: count)
        let (times, intervals) = steady(timeline(in: window, heart: heart))
        let centers = Array(stride(from: 30.0, to: Double(count) * 300 - 29, by: step))
        var power = [[Double]](repeating: [], count: centers.count)
        var pulse = [Double](repeating: 0, count: centers.count)
        var low = 0
        for (index, center) in centers.enumerated() {
            while low < times.count, times[low] < center - 30 { low += 1 }
            var high = low
            while high < times.count, times[high] < center + 30 { high += 1 }
            if high - low > 5, let typical = median(Array(intervals[low..<high])) { pulse[index] = 60 / typical }
            guard high - low >= 25 else { continue }
            let t = Array(times[low..<high]), r = Array(intervals[low..<high])
            guard r.reduce(0, +) >= 48, zip(t, t.dropFirst()).allSatisfy({ $1 - $0 <= 4 }) else { continue }
            power[index] = spectrum(resampled(t, r.map { log($0) }, from: center - 30))
        }
        guard let network = BreathingNetwork.shared, let beliefs = network.beliefs(power: power, pulse: pulse) else { return none }

        return (0..<count).map { block in
            let part = centers.indices.filter {
                !power[$0].isEmpty && centers[$0] >= Double(block) * 300 && centers[$0] < Double(block + 1) * 300
            }
            guard part.count >= 4 else { return nil }
            let belief = rates.indices.map { rate in part.reduce(0) { $0 + beliefs[$1][rate] } / Double(part.count) }
            // The strongest two breaths a minute, then the middle of what is around it.
            let around = rates.indices.map { belief[max(0, $0 - 4)...min(rates.count - 1, $0 + 4)].reduce(0, +) }
            let peak = rates[around.firstIndex(of: around.max()!)!]
            let near = rates.indices.filter { abs(rates[$0] - peak) <= 1.5 }
            let rate = near.reduce(0) { $0 + rates[$1] * belief[$1] } / near.reduce(0) { $0 + belief[$1] }
            let sure = rates.indices.reduce(0) { $0 + (abs(rates[$1] - rate) <= 1 ? belief[$1] : 0) }
            return sure >= network.certainty ? rate : nil
        }
    }

    /// Beat times rebuilt from each packet's clock and the intervals inside it.
    static func timeline(in window: DateInterval, heart: [OvernightReading]) -> (times: [Double], intervals: [Double]) {
        var times: [Double] = [], intervals: [Double] = []
        for reading in heart {
            let stamp = reading.time.timeIntervalSince(window.start)
            guard stamp >= 0, stamp < window.duration + 5 else { continue }
            for value in reading.intervals where value > 250 && value < 2_200 {
                let interval = value / 1000
                if let last = times.last, abs(last + interval - stamp) <= 1.5 {
                    let next = last + interval
                    times.append(next + 0.02 * (stamp - 0.8 - next))
                } else {
                    times.append(stamp)
                }
                intervals.append(interval)
            }
        }
        return (times, intervals)
    }

    /// Drops intervals that do not fit their neighbors: missed, doubled or noisy beats.
    static func steady(_ beats: (times: [Double], intervals: [Double])) -> (times: [Double], intervals: [Double]) {
        let intervals = beats.intervals, last = intervals.count - 1
        let kept = intervals.indices.filter { index in
            let nearby = (index - 4...index + 4).map { intervals[min(max($0, 0), last)] }.sorted()
            let value = intervals[index]
            return value > 0.35 && value < 1.9 && abs(value - nearby[4]) < 0.25 * nearby[4]
        }
        // Packets can arrive slightly out of order; interpolation needs rising times.
        let ordered = kept.map { (beats.times[$0], intervals[$0]) }.sorted { $0.0 < $1.0 }
        return (ordered.map(\.0), ordered.map(\.1))
    }

    /// Four readings a second across one minute, with slow drift removed.
    private static func resampled(_ t: [Double], _ y: [Double], from start: Double) -> [Double] {
        var next = 0
        let line = (0..<samples).map { index -> Double in
            let at = start + Double(index) / 4
            while next < t.count, t[next] < at { next += 1 }
            if next == 0 { return y[0] }
            if next == t.count { return y[t.count - 1] }
            return y[next - 1] + (y[next] - y[next - 1]) * (at - t[next - 1]) / max(t[next] - t[next - 1], 1e-9)
        }
        return line.indices.map { index in
            line[index] - (index - 16...index + 16).reduce(0) { $0 + line[min(max($1, 0), samples - 1)] } / 33
        }
    }

    private static let waves: (cosine: [Double], sine: [Double]) = {
        var cosine: [Double] = [], sine: [Double] = []
        for rate in rates {
            for index in 0..<samples {
                let window = 0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(samples - 1))
                let angle = 2 * .pi * rate / 60 * Double(index) / 4
                cosine.append(window * cos(angle)); sine.append(window * sin(angle))
            }
        }
        return (cosine, sine)
    }()

    private static func spectrum(_ y: [Double]) -> [Double] {
        let center = Double(samples - 1) / 2, mean = y.reduce(0, +) / Double(samples)
        var top = 0.0, bottom = 0.0
        for (index, value) in y.enumerated() { let x = Double(index) - center; top += x * (value - mean); bottom += x * x }
        let flat = y.enumerated().map { $1 - mean - top / bottom * (Double($0) - center) }
        var re = [Double](repeating: 0, count: rates.count), im = re
        vDSP_mmulD(waves.cosine, 1, flat, 1, &re, 1, vDSP_Length(rates.count), 1, vDSP_Length(samples))
        vDSP_mmulD(waves.sine, 1, flat, 1, &im, 1, vDSP_Length(rates.count), 1, vDSP_Length(samples))
        return zip(re, im).map { $0 * $0 + $1 * $1 }
    }
}
