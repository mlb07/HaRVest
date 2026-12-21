import Foundation

struct SleepPlan {
    let baseline: Int
    let debt: Int?
    let strainMinutes: Int?
    let napMinutes: Int
    let need: Int
    let bedtime: Date
    let wake: Date
}

struct SleepPerformance {
    let sufficiency: Double
    let efficiency: Double
    let consistency: Double?
    let lowArousal: Double?

    var score: Double? {
        guard let consistency, let lowArousal else { return nil }
        return 0.40 * sufficiency + 0.25 * efficiency + 0.20 * consistency + 0.15 * lowArousal
    }
}

enum SleepPlanner {
    static let minimumStrainCoverage: TimeInterval = 3 * 3600

    static func baseline(archive: RecoveryProfile?) -> Int {
        let fromArchive = archive?.sleepArchive?.compactMap(\.baselineCandidate) ?? []
        return Int((median(fromArchive) ?? 480).rounded()).clamped(to: 420...540)
    }

    static func plan(now: Date, wakeMinute: Int, nights: [NightSleep], naps: [SleepNap], strain: DayStrain?,
                     profile: RecoveryProfile?, calendar: Calendar = .current) -> SleepPlan? {
        let today = calendar.startOfDay(for: now)
        let target = DateComponents(hour: wakeMinute / 60, minute: wakeMinute % 60, second: 0)
        guard let tomorrowTarget = calendar.nextDate(after: now, matching: target, matchingPolicy: .nextTime) else {
            return nil
        }
        // Before the target wake time, schedule the next night's bedtime.
        let wake = calendar.isDate(tomorrowTarget, inSameDayAs: today)
            ? calendar.nextDate(after: tomorrowTarget, matching: target, matchingPolicy: .nextTime) ?? tomorrowTarget
            : tomorrowTarget
        let bedtimeDay = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: wake)) ?? today
        let base = baseline(archive: profile)
        let debt = recentDebt(nights: nights, priorTo: now, baseline: base, calendar: calendar)
        let exertion = strain.flatMap { day -> Int? in
            guard day.measuredSeconds >= minimumStrainCoverage, day.day == today, let score = day.score else { return nil }
            return strainMinutes(score)
        }
        let napMinutes = naps.filter { $0.start >= bedtimeDay && $0.end <= now }
            .reduce(0) { $0 + $1.asleepMinutes }
        let need = combinedNeed(baseline: base, debt: debt ?? 0, strain: exertion ?? 0, naps: napMinutes)
        return .init(baseline: base, debt: debt, strainMinutes: exertion, napMinutes: napMinutes, need: need,
                     bedtime: wake.addingTimeInterval(-Double(need) * 60), wake: wake)
    }

    static func performance(_ night: NightSleep, prior: [NightSleep], naps: [SleepNap], dayStrain: [DayStrain],
                            profile: RecoveryProfile?, calendar: Calendar = .current) -> SleepPerformance? {
        let span = night.asleepMinutes + night.awakeMinutes + night.unknownMinutes
        guard let minutes = night.minutesForRecovery, span > 0 else { return nil }
        let base = baseline(archive: profile)
        let debt = recentDebt(nights: prior, priorTo: night.onset, baseline: base, calendar: calendar) ?? 0
        let precedingDay = calendar.startOfDay(for: night.onset)
        let day = dayStrain.first { $0.day == precedingDay && $0.measuredSeconds >= minimumStrainCoverage }
        let strain = strainMinutes(day?.score ?? 0)
        let nap = min(120, naps.filter { $0.start >= precedingDay && $0.end <= night.onset }
            .reduce(0) { $0 + $1.asleepMinutes })
        let need = Double(combinedNeed(baseline: base, debt: debt, strain: strain, naps: nap))
        let regular = consistency(night: night, prior: prior, calendar: calendar)
        let arousal = night.detail?.elevatedPulseMinutes.map { max(0, 1 - Double($0) / (minutes * 0.20)) }
        return .init(sufficiency: min(1, minutes / need), efficiency: minutes / Double(span),
                     consistency: regular, lowArousal: arousal)
    }

    private static func strainMinutes(_ score: Double) -> Int {
        Int((max(0, score - 5) * 2.5).rounded())
    }

    private static func combinedNeed(baseline: Int, debt: Int, strain: Int, naps: Int) -> Int {
        (baseline + debt + strain - min(naps, 120)).clamped(to: 360...660)
    }

    private static func recentDebt(nights: [NightSleep], priorTo date: Date, baseline: Int,
                                   calendar: Calendar) -> Int? {
        guard let week = calendar.date(byAdding: .day, value: -7, to: date) else { return nil }
        let minutes = nights.filter { $0.wake <= date && $0.wake >= week }.compactMap(\.minutesForRecovery)
        guard minutes.count >= 2 else { return nil }
        let debt = minutes.reduce(0.0) { $0 + Double(baseline) - $1 }
        return Int((debt / Double(minutes.count)).rounded()).clamped(to: 0...90)
    }

    static func consistency(night: NightSleep, prior: [NightSleep], calendar: Calendar) -> Double? {
        let minutesPerDay = 1_440
        // Adapt the Sleep Regularity Index to the main sleep window. Brief wake
        // events within that window do not affect this timing measure.
        func sleepMinutes(_ sleep: NightSleep) -> Set<Int> {
            let clock = calendar.dateComponents([.hour, .minute], from: sleep.onset)
            let start = (clock.hour ?? 0) * 60 + (clock.minute ?? 0)
            let duration = Int(sleep.wake.timeIntervalSince(sleep.onset) / 60)
            return Set((0..<max(0, min(minutesPerDay, duration))).map { (start + $0) % minutesPerDay })
        }
        let wakeDay = calendar.startOfDay(for: night.wake)
        let earlierNights = prior.filter { $0.wake < night.onset && $0.minutesForRecovery != nil }
        let current = sleepMinutes(night)
        guard !current.isEmpty else { return nil }
        var mismatches = 0
        for offset in 1...4 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: wakeDay),
                  let previous = earlierNights.filter({ calendar.isDate($0.wake, inSameDayAs: day) })
                    .max(by: { $0.wake < $1.wake }) else { return nil }
            let mask = sleepMinutes(previous)
            guard !mask.isEmpty else { return nil }
            mismatches += current.symmetricDifference(mask).count
        }
        return max(0, 1 - 2 * Double(mismatches) / Double(4 * minutesPerDay))
    }
}

extension Int {
    fileprivate func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(range.upperBound, Swift.max(range.lowerBound, self))
    }
}

struct SleepNeedCalibration: Decodable {
    struct Validation: Decodable {
        let count: Int
        let referenceMAE: Double
        let candidateMAE: Double
    }

    let version: Int
    let debtBaselineMinutes: Double
    let debtHalfLifeDays: Double
    let intercept: Double
    let debtWeight: Double
    let strainWeight: Double
    let napWeight: Double
    let validation: Validation?

    var isUsable: Bool {
        version == 1 && (420...540).contains(debtBaselineMinutes) && debtHalfLifeDays == 1 &&
            (300...660).contains(intercept) &&
            [debtWeight, strainWeight, napWeight].allSatisfy { $0.isFinite && $0 >= 0 }
    }

    func estimate(at bedtime: Date, prior: [NightSleep], strain: Double, napMinutes: Int) -> Int {
        var total = 0.0
        var weights = 0.0
        for night in prior {
            guard let minutes = night.minutesForRecovery else { continue }
            let age = bedtime.timeIntervalSince(night.wake) / 86_400
            let weight = exp2(-age / debtHalfLifeDays)
            total += weight * (debtBaselineMinutes - minutes)
            weights += weight
        }
        let debt = min(180, max(0, weights > 0 ? total / weights : 0))
        let effort = 1.7 / (1 + exp((17 - strain) / 3.5))
        let estimate = intercept + debtWeight * debt + strainWeight * effort - napWeight * Double(napMinutes)
        return Int(min(720, max(360, estimate)).rounded())
    }
}

struct SleepNeedComparison: Identifiable, Codable, Equatable {
    let windowEnd: Date
    let bedtime: Date
    let modelVersion: Int
    let currentMinutes: Int
    let candidateMinutes: Int
    let priorNights: Int
    let strain: Double
    let strainSeconds: Double
    let cycleSeconds: Double
    let napMinutes: Int

    var id: Date { windowEnd }
}

enum SleepNeedComparisonStatus: Equatable {
    case awaitingCalibration, awaitingNight, awaitingHistory, awaitingStrain, ready, unavailable

    var message: String {
        switch self {
        case .awaitingCalibration: "A sleep-need calibration from your imported history is needed."
        case .awaitingNight: "Waiting for a complete night recorded by HaRVest."
        case .awaitingHistory: "The comparison needs two earlier nights with enough sleep data."
        case .awaitingStrain: "Waiting for enough heart-rate data between consecutive bedtimes."
        case .ready: "Both estimates are saved with the night."
        case .unavailable: "Comparison data is unavailable. HaRVest will retry."
        }
    }
}

extension SleepPlanner {
    static func needComparison(night: NightSleep, earlier: [NightSleep], naps: [SleepNap],
                               baseline: Int, calibration: SleepNeedCalibration,
                               heartProfile: WorkoutHeartRateProfile?, calendar: Calendar,
                               readings: (DateInterval) throws -> [WorkoutHeartSample])
        rethrows -> (SleepNeedComparison?, SleepNeedComparisonStatus) {
        guard night.minutesForRecovery != nil else { return (nil, .awaitingNight) }
        let earlier = earlier.filter {
            $0.wake <= night.onset && night.onset.timeIntervalSince($0.wake) < 10 * 86_400
        }
        let usable = earlier.filter { $0.minutesForRecovery != nil }
        guard usable.count >= 2 else { return (nil, .awaitingHistory) }
        guard let previous = earlier.max(by: { $0.wake < $1.wake }), previous.minutesForRecovery != nil,
              night.onset.timeIntervalSince(previous.onset) > 0,
              night.onset.timeIntervalSince(previous.onset) <= 36 * 3600,
              let heartProfile else { return (nil, .awaitingStrain) }
        let cycle = DateInterval(start: previous.onset, end: night.onset)
        let cardio = try CardioLoad(samples: readings(cycle), profile: heartProfile)
        guard cardio.seconds >= minimumStrainCoverage else { return (nil, .awaitingStrain) }
        let strain = WorkoutStrain.score(load: cardio.load)
        let napMinutes = min(120, naps.filter {
            $0.end <= night.onset && night.onset.timeIntervalSince($0.end) <= 20 * 3600
        }.reduce(0) { $0 + $1.asleepMinutes })
        let debt = recentDebt(nights: usable, priorTo: night.onset, baseline: baseline, calendar: calendar) ?? 0
        let current = combinedNeed(baseline: baseline, debt: debt, strain: strainMinutes(strain), naps: napMinutes)
        let candidate = calibration.estimate(at: night.onset, prior: usable, strain: strain, napMinutes: napMinutes)
        return (.init(windowEnd: night.endOfWindow, bedtime: night.onset, modelVersion: calibration.version,
                      currentMinutes: current, candidateMinutes: candidate, priorNights: usable.count,
                      strain: strain, strainSeconds: cardio.seconds, cycleSeconds: cycle.duration,
                      napMinutes: napMinutes), .ready)
    }
}

struct SleepNeedComparisonReview {
    let comparisons: [SleepNeedComparison]
    let latestStatus: SleepNeedComparisonStatus

    static func rebuild(in store: HeartHistory, sleep: [NightSleep], naps: [SleepNap], latest: Date,
                        lookbackDays: Int, profile: RecoveryProfile?, heartProfile: WorkoutHeartRateProfile?,
                        calendar: Calendar) throws -> Self {
        guard let calibration = profile?.sleepNeedCalibration, calibration.isUsable else {
            return .init(comparisons: [], latestStatus: .awaitingCalibration)
        }
        var comparisons = Dictionary(uniqueKeysWithValues: try store.sleepNeedComparisons(version: calibration.version)
            .map { ($0.id, $0) })
        let first = calendar.date(byAdding: .day, value: 1 - lookbackDays, to: calendar.startOfDay(for: latest)) ?? latest
        let baseline = SleepPlanner.baseline(archive: profile)
        var latestStatus = SleepNeedComparisonStatus.awaitingNight
        for night in sleep where night.endOfWindow >= first {
            let current = calendar.isDate(night.endOfWindow, inSameDayAs: latest)
            guard night.endOfWindow <= latest || current else { continue }
            let (comparison, status) = try SleepPlanner.needComparison(
                night: night, earlier: sleep, naps: naps, baseline: baseline, calibration: calibration,
                heartProfile: heartProfile, calendar: calendar
            ) { cycle in
                try store.workoutHeartSamples(in: cycle, merged: true)
            }
            if comparisons[night.id] != comparison {
                try store.saveSleepNeedComparison(comparison, windowEnd: night.id, version: calibration.version)
                comparisons[night.id] = comparison
            }
            if current { latestStatus = status }
        }
        return .init(comparisons: comparisons.values.sorted { $0.id > $1.id }, latestStatus: latestStatus)
    }
}
