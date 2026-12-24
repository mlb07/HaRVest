import Foundation

enum SleepPhase: String, CaseIterable, Codable, Identifiable {
    case awake, light, deep, rem, asleep, unknown

    var id: Self { self }
    var title: String {
        switch self {
        case .rem: "REM"
        case .unknown: "Missing"
        case .asleep: "Asleep · stage unknown"
        default: rawValue.capitalized
        }
    }
}

struct SleepPhaseRun: Codable, Equatable, Identifiable {
    let offset: Int
    var minutes: Int
    let phase: SleepPhase
    var id: Int { offset }
}

struct SleepDetail: Codable, Equatable {
    let phases: [SleepPhaseRun]
    let elevatedPulseMinutes: Int?
    let disturbances: Int
    var manualTiming: Bool? = nil
    var estimatedFromHeartRateOnly: Bool? = nil
    var detectedWake: Date? = nil
    /// Breaths a minute, from the beat timing of the whole night.
    var breathingRate: Double? = nil

    func minutes(of phase: SleepPhase) -> Int {
        phases.reduce(0) { $0 + ($1.phase == phase ? $1.minutes : 0) }
    }
}

struct SleepNap: Identifiable, Equatable {
    let start: Date
    let end: Date
    let asleepMinutes: Int
    var isManual = false
    var id: Date { start }
}

struct OvernightHour: Equatable, Identifiable {
    let start: Date
    var heart = 0
    var motion = 0
    var together = 0
    var id: Date { start }
}

struct OvernightCapture: Equatable {
    let window: DateInterval
    let liveMinutes: Int
    let backgroundMinutes: Int
    let lockedMinutes: Int?
    let lockedHeartAndMotionMinutes: Int
    let wellSampledMinutes: Int
    let motionAndHeartMinutes: Int
    let longestLiveGap: DateInterval?
    let strapDrops: Int
    let strapReconnects: Int
    let heartStreamRestarts: Int
    let hourly: [OvernightHour]
}

enum NightHeartStream {
    enum Repair: Equatable { case restartStream, reconnect }

    static func repair(connectedFor: TimeInterval, silence: TimeInterval, recentSeconds: Int,
                       sinceLiveRequest: TimeInterval, sinceRestart: TimeInterval?,
                       sinceReconnect: TimeInterval) -> Repair? {
        guard connectedFor >= 30, sinceLiveRequest >= 10 else { return nil }
        if silence >= 90, let sinceRestart, sinceRestart >= 15, sinceReconnect >= 300 {
            return .reconnect
        }
        if silence >= 30, sinceRestart.map({ $0 >= 60 }) ?? true { return .restartStream }
        if connectedFor >= 60, recentSeconds < SleepMinute.minimumHeartSeconds,
           sinceRestart.map({ $0 >= 120 }) ?? true { return .restartStream }
        return nil
    }
}

struct SleepMinute {
    static let minimumHeartSeconds = 15
    /// One short check's worth. More readings would make a single stir look like a waking minute.
    static let motionReadings = 6

    let heartRate: Double?
    let motion: [Double]
    let pulseVariability: Double?
    let intervalVariability: Double?

    var usable: Bool { heartRate != nil && motion.count >= 4 }
    var hasSteadyPulseEvidence: Bool { pulseVariability != nil && intervalVariability != nil }
    var moving: Bool { motion.count >= 4 && (motion.max() ?? 0) > 0.055 }

    static func timeline(in window: DateInterval, heart: [OvernightReading],
                         motion: [MotionReading]) -> [Self] {
        let count = Int(window.duration / 60)
        guard count > 0 else { return [] }
        var pulse = Array(repeating: [Int: [Double]](), count: count)
        var beats = Array(repeating: [Double](), count: count)
        var movement = Array(repeating: [Double](), count: count)
        for reading in heart {
            let offset = reading.time.timeIntervalSince(window.start)
            guard offset >= 0, offset < Double(count * 60), (25...235).contains(reading.bpm) else { continue }
            let second = Int(offset)
            pulse[second / 60][second % 60, default: []].append(Double(reading.bpm))
            let usable = reading.intervals.filter { (300...1_900).contains($0) }
            beats[second / 60].append(contentsOf: usable)
        }
        for reading in motion {
            let offset = reading.time.timeIntervalSince(window.start)
            guard offset >= 0, offset < Double(count * 60), reading.activity.isFinite, reading.activity >= 0 else { continue }
            if movement[Int(offset) / 60].count < motionReadings { movement[Int(offset) / 60].append(reading.activity) }
        }
        return (0..<count).map { minute in
            let values = pulse[minute].values.compactMap(median)
            let rr = beats[minute]
            let pulseSD = values.count >= 30 ? dispersion(values) : nil
            return Self(heartRate: values.count >= minimumHeartSeconds ? median(values) : nil, motion: movement[minute],
                        pulseVariability: pulseSD,
                        intervalVariability: rr.count >= 24 ? dispersion(rr) : nil)
        }
    }

    private static func dispersion(_ values: [Double]) -> Double? {
        guard let center = median(values), center > 0 else { return nil }
        // Median absolute deviation reduces the influence of ectopic and noisy beats.
        return median(values.map { abs($0 - center) }).map { $0 / center }
    }
}

enum SleepInsights {
    static func describe(_ minutes: [SleepMinute], quiet: [Bool], awake: [Bool]) -> SleepDetail {
        let asleep = minutes.indices.filter { quiet[$0] }
        let cardio = asleep.filter {
            minutes[$0].pulseVariability != nil && minutes[$0].intervalVariability != nil
        }
        let enough = minutes.count >= 180 && cardio.count >= 100 && cardio.count * 10 >= asleep.count * 7
        let nightlyHR = median(asleep.compactMap { minutes[$0].heartRate })
        let pulseCenter = median(cardio.compactMap { minutes[$0].pulseVariability }) ?? 0
        let rrCenter = median(cardio.compactMap { minutes[$0].intervalVariability }) ?? 0
        let phases: [SleepPhase] = minutes.indices.map { index in
            if awake[index] { return .awake }
            guard quiet[index] else { return .unknown }
            guard enough, minutes[index].usable, let nightHR = nightlyHR, let heartRate = minutes[index].heartRate,
                  minutes[index].pulseVariability != nil, minutes[index].intervalVariability != nil else { return .asleep }
            let context = minutes[max(0, index - 2)..<min(minutes.count, index + 3)]
            guard context.filter(\.usable).count >= 4,
                  let pulse = median(context.compactMap(\.pulseVariability)),
                  let rr = median(context.compactMap(\.intervalVariability)),
                  let bpm = median(context.compactMap(\.heartRate)) else { return .asleep }
            // Experimental, person-relative state estimates. Keep the weaker
            // REM/deep labels conservative and require sustained evidence below.
            if index >= 35, pulseCenter > 0, rrCenter > 0, bpm >= nightHR + 1,
               pulse > pulseCenter * 1.30, rr > rrCenter * 1.15,
               heartRate <= nightHR + 12 { return .rem }
            if index < minutes.count * 3 / 4, bpm < nightHR - 2,
               pulse < pulseCenter * 0.85, rr <= max(rrCenter * 1.20, 0.015) { return .deep }
            return .light
        }
        let consolidated = runs(phases).flatMap { run -> [SleepPhase] in
            let isolated = (run.phase == .rem || run.phase == .deep) && run.minutes < 3
            return Array(repeating: isolated ? .asleep : run.phase, count: run.minutes)
        }
        let grouped = runs(consolidated)
        let elevated = nightlyHR.flatMap { reference in
            asleep.count >= 120 && asleep.count * 10 >= minutes.count * 7
                ? asleep.filter { index in
                    let local = minutes[max(0, index - 20)..<min(minutes.count, index + 21)]
                    let baseline = median(local.compactMap(\.heartRate)) ?? reference
                    return minutes[index].heartRate.map { $0 >= baseline + 9 } ?? false
                }.count : nil
        }
        return .init(phases: grouped, elevatedPulseMinutes: elevated,
                     disturbances: grouped.filter { $0.phase == .awake && $0.minutes >= 2 }.count)
    }

    private static func runs(_ phases: [SleepPhase]) -> [SleepPhaseRun] {
        var result: [SleepPhaseRun] = []
        for (offset, phase) in phases.enumerated() {
            if result.last?.phase == phase {
                result[result.count - 1].minutes += 1
            } else {
                result.append(.init(offset: offset, minutes: 1, phase: phase))
            }
        }
        return result
    }

    static func naps(in interval: DateInterval, heart: [OvernightReading], motion: [MotionReading],
                     excluding nights: [NightSleep], resting: Double?) -> [SleepNap] {
        let timeline = SleepMinute.timeline(in: interval, heart: heart, motion: motion)
        guard timeline.count >= 30 else { return [] }
        let baseline = resting ?? median(timeline.compactMap(\.heartRate)).map { $0 - 12 }
        guard let baseline else { return [] }
        var result: [SleepNap] = []
        var bout: [Int] = []
        func finish() {
            defer { bout.removeAll(keepingCapacity: true) }
            guard let first = bout.first, let last = bout.last, last - first + 1 >= 23, last - first < 115,
                  let local = median(bout.compactMap { timeline[$0].heartRate }) else { return }
            let before = timeline[max(0, first - 30)..<first].compactMap(\.heartRate)
            let after = timeline[(last + 1)..<min(timeline.count, last + 23)].compactMap(\.heartRate)
            guard before.count >= 8, after.count >= 6,
                  let prior = median(before), let later = median(after), min(prior, later) >= local + 7 else { return }
            let span = first...last
            let covered = span.filter { timeline[$0].heartRate.map { $0 <= baseline + 12 } ?? false }
            guard covered.count * 10 >= span.count * 8,
                  bout.filter({ timeline[$0].motion.count >= 3 }).count * 4 >= span.count else { return }
            let start = interval.start.addingTimeInterval(Double(first) * 60)
            let end = interval.start.addingTimeInterval(Double(last + 1) * 60)
            let couldBeNight = nights.contains { start < $0.wake.addingTimeInterval(30 * 60) &&
                end > $0.onset.addingTimeInterval(-30 * 60) }
            if !couldBeNight { result.append(.init(start: start, end: end, asleepMinutes: covered.count)) }
        }
        for (index, minute) in timeline.enumerated() {
            if let bpm = minute.heartRate, bpm <= baseline + 12,
               let maximum = minute.motion.max(), maximum <= 0.055 {
                if let last = bout.last, index - last > 4 { finish() }
                bout.append(index)
            } else if let last = bout.last, index - last > 4 { finish() }
        }
        finish()
        return result
    }
}
