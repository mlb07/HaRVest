import Foundation

struct RecoveryModel: Decodable {
    let center: [Double]
    let scale: [Double]
    let weights: [Double]
    let link: String?

    func score(_ values: [Double]) -> Double? {
        guard center.count == values.count, scale.count == values.count,
              weights.count == values.count + 1, scale.allSatisfy({ $0 > 0 }),
              values.allSatisfy(\.isFinite) else { return nil }
        let logit = values.indices.reduce(weights[0]) {
            $0 + weights[$1 + 1] * (values[$1] - center[$1]) / scale[$1]
        }
        guard logit.isFinite else { return nil }
        if link == "linear" { return 100 * min(1, max(0, logit)) }
        return 100 / (1 + exp(-min(30, max(-30, logit))))
    }
}

struct RecoveryProfile: Decodable {
    struct Archive: Decodable, Identifiable {
        let day: String
        let score: Int
        let hrv: Double
        let restingHeartRate: Double
        let sleepMinutes: Double
        var id: String { day }
    }

    struct SleepArchive: Decodable, Identifiable {
        let start: Date
        let end: Date
        let minutes: Double
        let isNap: Bool
        let light: Double?
        let deep: Double?
        let rem: Double?
        let awake: Double?
        let need: Double?
        let debt: Double?
        let efficiency: Double?
        let consistency: Double?
        let performance: Double?

        var id: Date { start }
        var baselineCandidate: Double? {
            guard !isNap, let need, let debt, (360...660).contains(need), (0...240).contains(debt) else { return nil }
            return max(420, need - debt)
        }

        enum CodingKeys: String, CodingKey {
            case start, end, minutes, isNap, light, deep, rem, awake, need, debt, efficiency, consistency, performance
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            start = Date(timeIntervalSince1970: try values.decode(Double.self, forKey: .start))
            end = Date(timeIntervalSince1970: try values.decode(Double.self, forKey: .end))
            minutes = try values.decode(Double.self, forKey: .minutes)
            isNap = try values.decode(Bool.self, forKey: .isNap)
            light = try values.decodeIfPresent(Double.self, forKey: .light)
            deep = try values.decodeIfPresent(Double.self, forKey: .deep)
            rem = try values.decodeIfPresent(Double.self, forKey: .rem)
            awake = try values.decodeIfPresent(Double.self, forKey: .awake)
            need = try values.decodeIfPresent(Double.self, forKey: .need)
            debt = try values.decodeIfPresent(Double.self, forKey: .debt)
            efficiency = try values.decodeIfPresent(Double.self, forKey: .efficiency)
            consistency = try values.decodeIfPresent(Double.self, forKey: .consistency)
            performance = try values.decodeIfPresent(Double.self, forKey: .performance)
        }
    }

    struct Evaluation: Decodable {
        let error: Double
        let matchingBands: Int
        let count: Int
    }

    let version: Int
    let wakeMinute: Int
    let hrvBaseline: Double
    let restingHeartRateBaseline: Double
    let ridePeakHeartRate: Int?
    let overnight: RecoveryModel
    let withSleep: RecoveryModel
    let evaluation: [String: Evaluation]
    let history: [Archive]
    var sleepArchive: [SleepArchive]? = nil
    var sleepNeedCalibration: SleepNeedCalibration? = nil
    var journalArchive: [JournalAnswer]? = nil

    static func installed() -> Self? {
        guard let url = Bundle.main.url(forResource: "RecoveryProfile", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let profile = try? JSONDecoder().decode(Self.self, from: data),
              profile.version == 1, (0..<1440).contains(profile.wakeMinute),
              profile.hrvBaseline > 0, profile.restingHeartRateBaseline > 0 else { return nil }
        return profile
    }
}

struct OvernightReading {
    let time: Date
    let bpm: Int
    let intervals: [Double]
    let deviceTime: Double?

    init(time: Date, bpm: Int, intervals: [Double], deviceTime: Double? = nil) {
        self.time = time
        self.bpm = bpm
        self.intervals = intervals
        self.deviceTime = deviceTime
    }
}

struct NightRecovery: Identifiable, Equatable {
    let windowEnd: Date
    let hrv: Double
    let restingHeartRate: Double
    let observedMinutes: Int
    let hrvWindows: Int
    let score: Double
    let historicalBaseline: Bool
    let sleepMinutes: Double?
    var id: Date { windowEnd }
}

struct NightHRV: Identifiable, Equatable {
    let windowEnd: Date
    let milliseconds: Double
    let usableWindows: Int
    var id: Date { windowEnd }
}

struct RecentHRV {
    let end: Date
    let milliseconds: Double
}

/// Reconstructs completed nights from the database, independently of whether
/// the strap is connected. Running again incorporates late history and updates
/// the baseline of subsequent nights in chronological order.
struct OvernightReview {
    let sleep: [NightSleep]
    let recovery: [NightRecovery]
    let hrv: [NightHRV]
    let latestWindow: DateInterval?
    let latestCoverage: NightCoverage?
    let waitingForWake: Bool

    static func rebuild(in history: HeartHistory, now: Date, wakeMinute: Int,
                        profile: RecoveryProfile?, calendar: Calendar = .current, lookbackDays: Int = 14,
                        checkWake: Bool = true) throws -> Self {
        var sleep = try history.sleepNights()
        var recovery = try history.recoveryNights()
        var hrv = try history.hrvNights()
        let completed = RecoveryMath.overnightWindow(now: now, wakeMinute: wakeMinute, calendar: calendar)
        let early = RecoveryMath.earlyWakeWindow(now: now, wakeMinute: wakeMinute, calendar: calendar)
        var latestWindow = early.flatMap { window in
            sleep.contains { $0.endOfWindow == window.end } ? window : nil
        } ?? completed
        var latestCoverage: NightCoverage?
        var waitingForWake = false
        var windows = (0..<lookbackDays).reversed().compactMap { offset -> DateInterval? in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else { return nil }
            return RecoveryMath.overnightWindow(now: day, wakeMinute: wakeMinute, calendar: calendar)
        }
        if checkWake {
            if let early {
                windows.append(early)
            } else if let completed, !windows.contains(completed) {
                windows.append(completed)
            }
        }
        for window in windows {
            let pending = window.end > now
            var observed = DateInterval(start: window.start, end: min(window.end, now))
            var heart = try history.overnightReadings(in: observed)
            let coverage = RecoveryMath.estimateInputs(heart, in: observed)
            if window.end == latestWindow?.end, !pending { latestCoverage = coverage }
            guard !heart.isEmpty else { continue }

            let oldSleep = sleep.first { abs($0.endOfWindow.timeIntervalSince(window.end)) < 12 * 3600 }
            let oldRecovery = recovery.first { abs($0.windowEnd.timeIntervalSince(window.end)) < 12 * 3600 }
            let oldHRV = hrv.first { abs($0.windowEnd.timeIntervalSince(window.end)) < 12 * 3600 }
            var motion = try history.motionReadings(in: observed)
            let reference = coverage.inputs?.heartRate ?? profile?.restingHeartRateBaseline
            let edit = try history.sleepEdit(windowEnd: oldSleep?.endOfWindow ?? window.end)
            var nightSleep: NightSleep?
            if let edit {
                guard edit.end <= now else { continue }
                if edit.end > observed.end {
                    let tail = DateInterval(start: observed.end, end: edit.end)
                    heart += try history.overnightReadings(in: tail)
                    motion += try history.motionReadings(in: tail)
                    observed = .init(start: observed.start, end: edit.end)
                }
                nightSleep = SleepEstimate.adjusted(window: window, bounds: edit, heart: heart, motion: motion,
                                                    restingReference: reference)
            } else {
                let earliest = window.end.addingTimeInterval(-RecoveryMath.earlyWakeLead)
                func confirmedSleep() throws -> NightSleep? {
                    let lock = try history.phoneLockMinutes(in: observed, since: earliest.addingTimeInterval(-10 * 60))
                    return SleepEstimate.detectedWake(in: observed, earliest: earliest, heart: heart, motion: motion,
                                                      phoneLocked: lock, restingReference: reference).flatMap {
                        SleepEstimate.estimate(window: window, heart: heart, motion: motion,
                                               restingReference: reference, detectedWake: $0)
                    }
                }
                nightSleep = try confirmedSleep()
                if pending {
                    guard nightSleep != nil else { continue }
                } else if nightSleep == nil {
                    let estimate = SleepEstimate.estimate(window: window, heart: heart, motion: motion,
                                                          restingReference: reference)
                    if let estimate, window.end.timeIntervalSince(estimate.wake) <= 8 * 60,
                       SleepEstimate.stillResting(at: window.end, heart: heart, motion: motion,
                                                  restingReference: reference) {
                        let deadline = window.end.addingTimeInterval(RecoveryMath.lateWakeLimit)
                        let tail = DateInterval(start: window.end, end: min(now, deadline))
                        heart += try history.overnightReadings(in: tail)
                        motion += try history.motionReadings(in: tail)
                        observed = .init(start: window.start, end: tail.end)
                        nightSleep = try confirmedSleep()
                        if nightSleep == nil {
                            if now < deadline,
                               tail.duration < 12 * 60 ||
                                SleepEstimate.stillResting(at: tail.end, heart: heart, motion: motion,
                                                           restingReference: reference) {
                                if window.end == completed?.end { waitingForWake = true }
                                continue
                            }
                            nightSleep = SleepEstimate.estimate(window: window, heart: heart, motion: motion,
                                                               restingReference: reference, observedThrough: tail.end)
                        }
                    }
                    nightSleep = nightSleep ?? estimate
                }
            }
            if pending, nightSleep != nil { latestWindow = window }
            // Once sleep is identified, keep daytime beats outside that sleep
            // window from biasing resting HR and HRV. If it has insufficient
            // coverage, the longer recording up to wake can still support Recovery.
            let throughWake = nightSleep?.detail?.detectedWake ?? edit?.end ?? (pending ? nightSleep?.wake : nil)
            let fallback = throughWake.map {
                RecoveryMath.estimateInputs(heart, in: .init(start: window.start, end: $0))
            } ?? (observed.end > window.end ? RecoveryMath.estimateInputs(heart, in: observed) : coverage)
            let recoveryCoverage: NightCoverage
            if let nightSleep, nightSleep.minutesForRecovery != nil {
                let scoped = RecoveryMath.estimateInputs(heart, in: .init(start: nightSleep.onset, end: nightSleep.wake))
                recoveryCoverage = scoped.inputs != nil || fallback.inputs == nil ? scoped : fallback
            } else {
                recoveryCoverage = fallback
            }
            if window.end == latestWindow?.end { latestCoverage = recoveryCoverage }
            let nightRecovery = profile.flatMap {
                RecoveryMath.compute(recoveryCoverage, until: window.end, prior: recovery, profile: $0,
                                     sleep: nightSleep)
            }
            // A recorded night can belong to an earlier local wake time or
            // time zone. Keep its key rather than adding a second entry.
            let revisedSleep = oldSleep.map { $0.endOfWindow == window.end } ?? true
            let revisedRecovery = oldRecovery.map { $0.windowEnd == window.end } ?? true
            let saveSleep = revisedSleep && nightSleep != oldSleep ? nightSleep : nil
            let saveRecovery = revisedRecovery && nightRecovery != oldRecovery ? nightRecovery : nil
            let nightHRV = recoveryCoverage.overnightHRV.map {
                NightHRV(windowEnd: window.end, milliseconds: $0, usableWindows: recoveryCoverage.windows)
            }
            let revisedHRV = oldHRV.map { $0.windowEnd == window.end } ?? true
            let saveHRV = revisedHRV && nightHRV != oldHRV ? nightHRV : nil
            try history.saveNight(sleep: saveSleep, recovery: saveRecovery, hrv: saveHRV)
            if let saveSleep {
                sleep.removeAll { $0.endOfWindow == window.end }
                sleep.append(saveSleep)
            }
            if let saveRecovery {
                recovery.removeAll { $0.windowEnd == window.end }
                recovery.append(saveRecovery)
            }
            if let saveHRV {
                hrv.removeAll { $0.windowEnd == window.end }
                hrv.append(saveHRV)
            }
        }
        return Self(sleep: sleep.sorted { $0.endOfWindow > $1.endOfWindow },
                    recovery: recovery.sorted { $0.windowEnd > $1.windowEnd },
                    hrv: hrv.sorted { $0.windowEnd > $1.windowEnd },
                    latestWindow: latestWindow, latestCoverage: latestCoverage, waitingForWake: waitingForWake)
    }
}

struct NightCoverage {
    let minutes: Int
    let windows: Int
    let inputs: Inputs?
    var overnightHRV: Double?

    struct Inputs {
        let hrv: Double
        let heartRate: Double
    }
}

enum RecoveryMath {
    static let nightLength: TimeInterval = 11 * 3600
    // Begin looking three hours before the target wake time. The nominal end
    // stays stable so an early result and the scheduled review use the same row.
    static let earlyWakeLead: TimeInterval = 4.5 * 3600
    static let lateWakeLimit: TimeInterval = 3 * 3600

    static func earlyWakeWindow(now: Date, wakeMinute: Int, calendar: Calendar = .current) -> DateInterval? {
        let window = overnightWindow(now: now.addingTimeInterval(earlyWakeLead), wakeMinute: wakeMinute,
                                     calendar: calendar)
        return window.flatMap { $0.end > now ? $0 : nil }
    }

    static func overnightWindow(now: Date, wakeMinute: Int, calendar: Calendar = .current) -> DateInterval? {
        let day = calendar.startOfDay(for: now)
        func cutoff(_ date: Date) -> Date? {
            calendar.date(bySettingHour: wakeMinute / 60, minute: wakeMinute % 60,
                          second: 0, of: date, matchingPolicy: .nextTime)
        }
        guard let today = cutoff(day) else { return nil }
        let end: Date
        if today <= now {
            end = today
        } else {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: day),
                  let cutoff = cutoff(yesterday) else { return nil }
            end = cutoff
        }
        return DateInterval(start: end.addingTimeInterval(-nightLength), end: end)
    }

    static func estimateInputs(_ readings: [OvernightReading], in window: DateInterval) -> NightCoverage {
        let (stableMinutes, estimates) = qualifiedHeartWindows(readings, in: window)
        var overnightHRV: Double?
        if estimates.count >= 8, let first = estimates.first, let last = estimates.last,
           last.block - first.block >= 36 {
            overnightHRV = median(estimates.map(\.milliseconds))
        }
        var inputs: NightCoverage.Inputs?
        if stableMinutes.count >= 240, let overnightHRV {
            let minutes = stableMinutes.map { median($0.map(Double.init)) }.sorted()
            let quietMinutes = Array(minutes.prefix(max(1, minutes.count / 4)))
            inputs = .init(hrv: overnightHRV, heartRate: median(quietMinutes))
        }
        return NightCoverage(minutes: stableMinutes.count, windows: estimates.count,
                             inputs: inputs, overnightHRV: overnightHRV)
    }

    static func latestHRV(_ readings: [OvernightReading], in completeWindows: DateInterval) -> RecentHRV? {
        guard let latest = qualifiedHeartWindows(readings, in: completeWindows).windows.last else { return nil }
        let end = completeWindows.start.addingTimeInterval(Double(latest.block + 1) * 300)
        return RecentHRV(end: end, milliseconds: latest.milliseconds)
    }

    private static func qualifiedHeartWindows(_ readings: [OvernightReading], in window: DateInterval)
        -> (minutes: [[Int]], windows: [(block: Int, milliseconds: Double)]) {
        var heartByMinute: [Int: [Int]] = [:]
        var heartSecondsByMinute: [Int: Set<Int>] = [:]
        var squaredDifferencesByBlock: [Int: [Double]] = [:]
        var previous: OvernightReading?
        for reading in readings where reading.time >= window.start && reading.time < window.end {
            let seconds = Int(reading.time.timeIntervalSince(window.start))
            guard (25...235).contains(reading.bpm) else { continue }
            if heartSecondsByMinute[seconds / 60, default: []].insert(seconds).inserted {
                heartByMinute[seconds / 60, default: []].append(reading.bpm)
            }
            guard !reading.intervals.isEmpty else {
                // A packet without a beat can be normal at low rest HR. A larger time
                // break is checked explicitly when the next beat arrives.
                continue
            }

            let block = seconds / 300
            var values = reading.intervals
            if let prior = previous, let last = prior.intervals.last {
                let gap = reading.time.timeIntervalSince(prior.time)
                let represented = values.reduce(0, +) / 1000
                if gap >= 0.2, gap <= 2.5, abs(gap - represented) <= 0.5,
                   Int(prior.time.timeIntervalSince(window.start)) / 300 == block {
                    values.insert(last, at: 0)
                }
            }
            previous = reading
            for (earlier, later) in zip(values, values.dropFirst()) {
                guard (300...2000).contains(earlier), (300...2000).contains(later),
                      abs(earlier - later) / max(earlier, later) <= 0.25 else { continue }
                squaredDifferencesByBlock[block, default: []].append(pow(earlier - later, 2))
            }
        }
        let stableMinutes = heartByMinute.values.filter { $0.count >= 15 }
        let estimates: [(block: Int, milliseconds: Double)] = squaredDifferencesByBlock.compactMap { block, differences in
            guard differences.count >= 60,
                  (0..<5).filter({ (heartByMinute[block * 5 + $0]?.count ?? 0) >= 15 }).count >= 4
            else { return nil }
            let estimate = sqrt(differences.reduce(0, +) / Double(differences.count))
            return estimate > 0 ? (block, estimate) : nil
        }.sorted { $0.block < $1.block }
        return (Array(stableMinutes), estimates)
    }

    static func compute(_ coverage: NightCoverage, until end: Date,
                        prior: [NightRecovery], profile: RecoveryProfile, sleep: NightSleep? = nil) -> NightRecovery? {
        guard let input = coverage.inputs else { return nil }
        let recent = prior.filter { $0.windowEnd < end && end.timeIntervalSince($0.windowEnd) <= 28 * 86400 }
        let archived = recent.count < 10
        let baselineHRV = archived ? profile.hrvBaseline : median(recent.map(\.hrv))
        let baselineHR = archived ? profile.restingHeartRateBaseline : median(recent.map(\.restingHeartRate))
        let features = [log(input.hrv), input.heartRate, log(input.hrv / baselineHRV), input.heartRate - baselineHR]
        let sleepMinutes = sleep?.minutesForRecovery
        let withSleep = sleepMinutes.flatMap { duration in
            profile.withSleep.score(Array(features.prefix(2)) + [duration] + Array(features.suffix(2)))
        }
        guard let score = withSleep ?? profile.overnight.score(features) else { return nil }
        return NightRecovery(windowEnd: end, hrv: input.hrv, restingHeartRate: input.heartRate,
                             observedMinutes: coverage.minutes, hrvWindows: coverage.windows,
                             score: score, historicalBaseline: archived,
                             sleepMinutes: withSleep == nil ? nil : sleepMinutes)
    }

    private static func median(_ values: [Double]) -> Double {
        precondition(!values.isEmpty)
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
