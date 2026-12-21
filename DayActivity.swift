import Foundation

struct DayStrain: Identifiable, Equatable {
    let day: Date
    let measuredSeconds: TimeInterval
    let elapsedSeconds: TimeInterval
    let score: Double?
    let zoneSeconds: [TimeInterval]

    var id: Date { day }
    var coverage: Double { elapsedSeconds > 0 ? min(1, measuredSeconds / elapsedSeconds) : 0 }
}

enum StrainIntent: String, CaseIterable, Identifiable {
    case light = "Easy", steady = "Steady", build = "Build"
    var id: Self { self }

    func target(recovery: Double, recent: [Double]) -> ClosedRange<Double> {
        let base = median(recent) ?? 10
        let adjustment = (recovery - 60) / 12
        let offset: Double = self == .light ? -2.5 : (self == .build ? 2 : 0)
        let center = min(18, max(4, base + adjustment + offset))
        return (center - 1.5)...(center + 1.5)
    }
}

struct CardioLoad {
    var seconds: TimeInterval = 0
    var load = 0.0
    var zoneSeconds = Array(repeating: 0.0, count: 6)

    init(samples: [WorkoutHeartSample], profile: WorkoutHeartRateProfile?) {
        var smoothed = samples.first.map { Double($0.bpm) } ?? 0
        for (previous, current) in zip(samples, samples.dropFirst()) {
            let interval = current.time.timeIntervalSince(previous.time)
            guard interval > 0 else { continue }
            guard interval <= 3 else {
                smoothed = Double(current.bpm)
                continue
            }
            let before = smoothed
            smoothed += (Double(current.bpm) - smoothed) * (1 - exp(-interval / 5))
            let bpm = (before + smoothed) / 2
            seconds += interval
            if let profile {
                load += WorkoutStrain.load(bpm: bpm, seconds: interval, profile: profile)
                zoneSeconds[profile.zone(for: bpm)] += interval
            }
        }
    }
}

extension WorkoutHeartRateProfile {
    func reserve(at bpm: Double) -> Double {
        (bpm - Double(restingBPM)) / Double(maximumBPM - restingBPM)
    }

    func zone(for bpm: Double) -> Int {
        [0.50, 0.60, 0.70, 0.80, 0.90].filter { reserve(at: bpm) >= $0 }.count
    }
}

struct DetectedWorkout {
    let start: Date
    let end: Date
    let kind: WorkoutKind?
    /// A name for an `.other` workout, such as "Racket sport".
    var title: String? = nil
}

struct PhoneWorkoutEvidence {
    let interval: DateInterval
    let kind: WorkoutKind
}

enum StrapPickleball {
    struct Reference {
        let end: Date
        let kind: WorkoutKind
        let signature: Signature
    }

    struct Signature {
        private let impact: Double
        private let turn: Double
        private let transient: Double
        private let rhythmicFraction: Double

        init?(window: DateInterval, motion: [MotionReading]) {
            guard window.duration >= 900 else { return nil }
            var minutes: [Int: [MotionPattern]] = [:]
            for sample in motion {
                let elapsed = sample.time.timeIntervalSince(window.start)
                guard (0..<window.duration).contains(elapsed), let pattern = sample.pattern,
                      let change = pattern.accelerationChange, change.isFinite,
                      pattern.impact.isFinite, pattern.rotation.isFinite else { continue }
                minutes[Int(elapsed / 60), default: []].append(pattern)
            }
            let usable = minutes.filter { $0.value.count >= 3 }
            let thirds = Dictionary(grouping: usable.keys) { min(2, Int(Double($0) * 180 / window.duration)) }
            guard usable.count >= max(8, Int(window.duration / 60 * 0.15)),
                  (0...2).allSatisfy({ (thirds[$0]?.count ?? 0) >= 2 }),
                  let impact = median(usable.values.compactMap { median($0.map(\.impact)) }),
                  let turn = median(usable.values.compactMap { median($0.map(\.rotation)) }),
                  let transient = median(usable.values.compactMap { median($0.compactMap(\.accelerationChange)) }),
                  let rhythmicFraction = median(usable.values.map({ samples in
                      Double(samples.filter { $0.cadence != nil }.count) / Double(samples.count)
                  })) else { return nil }
            self.impact = impact
            self.turn = turn
            self.transient = transient
            self.rhythmicFraction = rhythmicFraction
        }

        func distance(to other: Signature) -> Double {
            let differences = [(impact - other.impact) / 0.12, (turn - other.turn) / 0.25,
                               (transient - other.transient) / 12,
                               (rhythmicFraction - other.rhythmicFraction) / 0.30]
            return sqrt(differences.reduce(0) { $0 + $1 * $1 } / Double(differences.count))
        }
    }

    static func recognizes(window: DateInterval, motion: [MotionReading], references: [Reference]) -> Bool {
        // Fit only on earlier, confirmed sessions. An automatic result cannot
        // become its own training label. Tennis is the closest named contrast
        // available in the current activity taxonomy.
        let prior = references.filter { $0.end <= window.start }
        let positive = prior.filter { $0.kind == .pickleball }.map(\.signature)
        let contrast = prior.filter { $0.kind != .pickleball }
        guard positive.count >= 2, contrast.count >= 2, contrast.contains(where: { $0.kind == .tennis }),
              let current = Signature(window: window, motion: motion) else { return false }
        let otherSports = contrast.map(\.signature)
        let peerDistances = positive.indices.compactMap { index in
            positive.indices.filter { $0 != index }.map { positive[index].distance(to: positive[$0]) }.min()
        }
        guard let spread = peerDistances.max(), spread <= 0.90 else { return false }
        for (reference, peer) in zip(positive, peerDistances) {
            guard let competitor = otherSports.map({ reference.distance(to: $0) }).min(),
                  competitor > 1.4 * peer + 0.20 else { return false }
        }
        guard let match = positive.map({ current.distance(to: $0) }).min(),
              let rival = otherSports.map({ current.distance(to: $0) }).min() else { return false }
        return match <= min(0.90, 1.4 * spread + 0.20) && rival > 1.4 * match + 0.20
    }
}

enum ActivityDetection {
    struct Minute {
        let start: Date
        let bpm: Double
        let motion: [MotionReading]
    }

    static func detect(heart: [WorkoutHeartSample], motion: [MotionReading], profile: WorkoutHeartRateProfile,
                       before end: Date, corroboration: [PhoneWorkoutEvidence] = [],
                       strapReferences: [StrapPickleball.Reference] = [],
                       named: [ActivityLabel] = []) -> [DetectedWorkout] {
        let key: (Date) -> Int = { Int(floor($0.timeIntervalSince1970 / 60)) }
        let pulses = Dictionary(grouping: heart, by: { key($0.time) })
        let movement = Dictionary(grouping: motion, by: { key($0.time) })
        let minutes: [Minute] = pulses.keys.sorted().compactMap { time in
            let rows = pulses[time, default: []]
            guard rows.count >= 12, let bpm = median(rows.map { Double($0.bpm) }) else { return nil }
            return Minute(start: Date(timeIntervalSince1970: Double(time) * 60),
                          bpm: bpm, motion: movement[time, default: []])
        }

        var results: [DetectedWorkout] = []
        var bout: [Minute] = []
        for minute in minutes where profile.reserve(at: minute.bpm) >= 0.34 {
            if let last = bout.last, minute.start.timeIntervalSince(last.start) > 180 {
                if let detected = finish(bout, profile: profile, before: end, corroboration: corroboration,
                                         strapReferences: strapReferences, named: named) {
                    results.append(detected)
                }
                bout.removeAll(keepingCapacity: true)
            }
            bout.append(minute)
        }
        if let detected = finish(bout, profile: profile, before: end, corroboration: corroboration,
                                 strapReferences: strapReferences, named: named) {
            results.append(detected)
        }
        return (results + found(named, besides: results, motion: motion, before: end,
                                strapReferences: strapReferences)).sorted { $0.start < $1.start }
    }

    /// Workouts the activity model found where heart rate found none. A model workout
    /// can still grow until ten minutes pass without one (its longest pause), so wait
    /// for that before saving it.
    private static func found(_ named: [ActivityLabel], besides results: [DetectedWorkout], motion: [MotionReading],
                              before now: Date, strapReferences: [StrapPickleball.Reference]) -> [DetectedWorkout] {
        named.filter { label in
            now.timeIntervalSince(label.interval.end) >= 11 * 60 && results.allSatisfy {
                min($0.end, label.interval.end) <= max($0.start, label.interval.start)
            }
        }.map { label in
            if label.racketLike, !strapReferences.isEmpty,
               StrapPickleball.recognizes(window: label.interval,
                                          motion: motion.filter { label.interval.contains($0.time) },
                                          references: strapReferences) {
                return .init(start: label.interval.start, end: label.interval.end, kind: .pickleball)
            }
            return .init(start: label.interval.start, end: label.interval.end, kind: label.kind, title: label.title)
        }
    }

    private static func finish(_ bout: [Minute], profile: WorkoutHeartRateProfile, before now: Date,
                               corroboration: [PhoneWorkoutEvidence],
                               strapReferences: [StrapPickleball.Reference],
                               named: [ActivityLabel]) -> DetectedWorkout? {
        guard bout.count >= 12, let first = bout.first, let last = bout.last else { return nil }
        let end = last.start.addingTimeInterval(60)
        let span = end.timeIntervalSince(first.start)
        guard span >= 15 * 60, now.timeIntervalSince(end) >= 4 * 60,
              Double(bout.count) * 60 >= span * 0.7 else { return nil }

        for kind in [WorkoutKind.running, .cycling] {
            let seconds = corroboration.filter { $0.kind == kind }.reduce(0.0) { total, evidence in
                let overlap = min(end, evidence.interval.end).timeIntervalSince(max(first.start, evidence.interval.start))
                return total + max(0, overlap)
            }
            if seconds >= span * 0.55 {
                return .init(start: first.start, end: end, kind: kind)
            }
        }

        // The activity model names most workouts. Sports that look alike are left
        // for the wearer's own pickleball matcher first.
        let label = ActivityLabel.best(named, for: DateInterval(start: first.start, end: end))
        if let label, !label.racketLike {
            return .init(start: first.start, end: end, kind: label.kind, title: label.title)
        }

        let moving = bout.filter {
            $0.motion.count >= 3 && (median($0.motion.map(\.activity)) ?? 0) >= 0.022
        }
        let enoughMotion = moving.count >= max(4, bout.count / 4)
        if label == nil, enoughMotion {
            let signals = moving.compactMap(sport)
            let kinds: [WorkoutKind] = [.running, .cycling, .swimming]
            let votes = kinds.map { kind in (kind, signals.filter { $0 == kind }.count) }
            if let (kind, count) = votes.max(by: { $0.1 < $1.1 }),
               count >= 4, Double(count) >= Double(moving.count) * 0.60 {
                return .init(start: first.start, end: end, kind: kind)
            }
        }
        if !strapReferences.isEmpty,
           StrapPickleball.recognizes(window: .init(start: first.start, end: end),
                                     motion: bout.flatMap(\.motion), references: strapReferences) {
            return .init(start: first.start, end: end, kind: .pickleball)
        }
        if let label { return .init(start: first.start, end: end, kind: label.kind, title: label.title) }
        if !enoughMotion {
            // Separate missing motion from quiet sampled motion. A sustained
            // bout with sparse but strong movement can still be saved without
            // guessing a sport from pulse alone.
            let strenuousMinutes = bout.filter { profile.reserve(at: $0.bpm) >= 0.44 }.count
            let probes = bout.filter { minute in
                minute.motion.contains { $0.activity.isFinite && $0.activity >= 0.10 }
            }
            guard bout.count >= 20, strenuousMinutes >= 15,
                  probes.count >= 3, let firstProbe = probes.first, let lastProbe = probes.last,
                  lastProbe.start.timeIntervalSince(firstProbe.start) >= 12 * 60 else { return nil }
        }
        return .init(start: first.start, end: end, kind: nil)
    }

    private static func sport(_ minute: Minute) -> WorkoutKind? {
        let patterns = minute.motion.compactMap(\.pattern)
        guard patterns.count >= 3,
              let impact = median(patterns.map(\.impact)),
              let rotation = median(patterns.map(\.rotation)),
              let cadence = median(patterns.compactMap(\.cadence)) else { return nil }
        // Similar wrist motion can come from other activities. The label
        // remains reviewable even when there is a strong majority.
        if (1.55...3.4).contains(cadence), impact >= 0.10 { return .running }
        // A swinging arm repeats once per stride (two steps), so most runs read
        // 1.2-1.5 Hz here. Walking swings more gently, and ball sports are
        // rarely rhythmic, so require a strong and mostly steady swing.
        let rhythmic = patterns.filter { $0.cadence != nil }.count
        if (1.10..<1.55).contains(cadence), impact >= 0.40, rhythmic * 2 >= patterns.count { return .running }
        if (0.42...1.35).contains(cadence), rotation >= 0.66, impact < 0.15 { return .swimming }
        if (0.65...2.8).contains(cadence), rotation <= 0.38, (0.025...0.10).contains(impact) {
            return .cycling
        }
        return nil
    }
}

func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return (sorted[sorted.count / 2] + sorted[(sorted.count - 1) / 2]) / 2
}


#if os(iOS)
import CoreMotion

final class PhoneMotion {
    private let manager = CMMotionActivityManager()

    static var available: Bool { CMMotionActivityManager.isActivityAvailable() }
    static var authorized: Bool { CMMotionActivityManager.authorizationStatus() == .authorized }

    func query(start: Date, end: Date, completion: @escaping ([PhoneWorkoutEvidence]) -> Void) {
        guard Self.available, start < end else {
            completion([])
            return
        }
        manager.queryActivityStarting(from: start, to: end, to: .main) { rows, _ in
            let rows = (rows ?? []).sorted { $0.startDate < $1.startDate }
            let evidence: [PhoneWorkoutEvidence] = rows.indices.compactMap { index in
                let row = rows[index]
                guard row.confidence != .low, !row.automotive, !row.stationary, row.running != row.cycling else { return nil }
                let first = max(start, row.startDate)
                let last = min(end, index + 1 < rows.count ? rows[index + 1].startDate : end)
                guard last > first else { return nil }
                return .init(interval: .init(start: first, end: last), kind: row.running ? .running : .cycling)
            }
            completion(evidence)
        }
    }
}
#endif
