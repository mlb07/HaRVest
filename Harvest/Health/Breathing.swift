import Foundation

struct BreathingEstimate: Identifiable {
    let at: Date
    let rate: Double
    let duration: Double
    var id: Date { at }
}

/// Estimates a dominant modulation of inter-beat intervals during a stable window.
/// Packet timestamps approximate the most recent beat. Gen4 device timestamps
/// preserve spacing across Bluetooth delivery delays.
enum Breathing {
    static let window: TimeInterval = 300

    struct Beat {
        let time: Double
        let interval: Double
    }

    static func estimate(_ readings: [OvernightReading]) -> BreathingEstimate? {
        guard let last = readings.last else { return nil }
        let clock = last.deviceTime
        let endpoint = clock ?? last.time.timeIntervalSince1970
        var beats: [Beat] = []
        var rejected = 0
        var previousPacket: Double?
        for reading in readings where last.time.timeIntervalSince(reading.time) <= window {
            let time = clock == nil ? reading.time.timeIntervalSince1970 : reading.deviceTime
            guard let time, time <= endpoint, endpoint - time <= window,
                  previousPacket.map({ time > $0 }) ?? true else { continue }
            previousPacket = time
            var t = time
            var packet: [Beat] = []
            for interval in reading.intervals.reversed() {
                guard interval.isFinite, (300...2000).contains(interval) else {
                    rejected += 1
                    // Cannot timestamp any earlier interval in this packet reliably.
                    break
                }
                packet.append(.init(time: t, interval: interval))
                t -= interval / 1000
            }
            beats += packet.reversed()
        }
        guard let result = estimateBeats(beats, now: Date(timeIntervalSince1970: endpoint),
                                         rejected: rejected) else { return nil }
        return .init(at: last.time, rate: result.rate, duration: result.duration)
    }

    static func estimateBeats(_ beats: [Beat], now: Date, rejected: Int = 0) -> BreathingEstimate? {
        let ordered = beats.sorted { $0.time < $1.time }
        guard let first = ordered.first, let last = ordered.last else { return nil }
        let duration = last.time - first.time
        guard duration >= 270, duration <= window + 5,
              (0...4).contains(now.timeIntervalSince1970 - last.time) else { return nil }
        let intervals = ordered.map(\.interval).sorted()
        let mid = intervals[intervals.count / 2]
        guard mid > 0, ordered.count >= Int(0.68 * duration * 1000 / mid) else { return nil }
        let usable = ordered.filter { (300...2000).contains($0.interval) && abs($0.interval - mid) < mid * 0.20 }
        var distinct: [Beat] = []
        for beat in usable {
            if distinct.last.map({ beat.time - $0.time >= 0.25 }) ?? true { distinct.append(beat) }
        }
        guard Double(distinct.count) >= Double(ordered.count + rejected) * 0.8,
              zip(distinct, distinct.dropFirst()).allSatisfy({ $1.time - $0.time <= 4 }) else { return nil }

        let middle = first.time + duration / 2
        guard let combined = peak(distinct), let early = peak(distinct.filter { $0.time < middle }),
              let late = peak(distinct.filter { $0.time >= middle }),
              abs(early - late) <= 2, abs(combined - early) <= 2, abs(combined - late) <= 2 else { return nil }
        return .init(at: now, rate: combined, duration: duration)
    }

    private static func peak(_ points: [Beat]) -> Double? {
        guard points.count >= 32, let first = points.first, let last = points.last,
              last.time - first.time >= 110 else { return nil }
        let origin = first.time
        let count = Double(points.count)
        let mean = points.reduce(0) { $0 + $1.interval } / count
        let t = points.map { $0.time - origin }
        let tMean = t.reduce(0, +) / count
        let varianceT = t.reduce(0) { $0 + pow($1 - tMean, 2) }
        let cov = zip(t, points).reduce(0) { sum, pair in
            sum + (pair.0 - tMean) * (pair.1.interval - mean)
        }
        let slope = cov / varianceT
        let halfSpan = max(1, (last.time - origin) / 2)
        let center = halfSpan
        let samples = zip(t, points).map { time, beat -> (Double, Double) in
            let weight = 0.5 + 0.5 * cos(.pi * (time - center) / halfSpan)
            return (time, (beat.interval - mean - (time - tMean) * slope) * weight)
        }
        let variance = samples.reduce(0) { $0 + $1.1 * $1.1 }
        guard variance / count >= 4 else { return nil }

        let bins: [(Double, Double)] = (12...60).map { step in
            let rate = Double(step) / 2
            let omega = 2 * Double.pi * rate / 60
            var re = 0.0, im = 0.0
            for (time, value) in samples {
                re += value * cos(omega * time)
                im += value * sin(omega * time)
            }
            return (rate, (re * re + im * im) * 2 / (count * variance))
        }
        guard let main = bins.max(by: { $0.1 < $1.1 }), main.1 >= 0.23,
              main.0 > 6, main.0 < 30 else { return nil }
        // With one sample per beat, rates above half the heart rate fold back
        // into the search band. Reject a peak whose mirror could also be in
        // the supported 6–30 breaths/min range.
        let intervals = points.map(\.interval).sorted()
        let heartRate = 60_000 / intervals[intervals.count / 2]
        guard main.0 < heartRate / 2, heartRate - main.0 > 30 else { return nil }
        let second = bins.filter { abs($0.0 - main.0) >= 2.5 }.map(\.1).max() ?? 0
        return main.1 >= 1.7 * second ? main.0 : nil
    }
}
