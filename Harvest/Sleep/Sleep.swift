import Foundation

struct MotionReading {
    let time: Date
    let activity: Double
    var pattern: MotionPattern? = nil
}

struct NightSleep: Identifiable, Equatable {
    let endOfWindow: Date
    let onset: Date
    let wake: Date
    let asleepMinutes: Int
    let awakeMinutes: Int
    let unknownMinutes: Int
    let uncertainTiming: Bool
    let detail: SleepDetail?
    var id: Date { endOfWindow }
    var isPartial: Bool { uncertainTiming || unknownMinutes > 0 }

    init(endOfWindow: Date, onset: Date, wake: Date, asleepMinutes: Int,
         awakeMinutes: Int, unknownMinutes: Int, uncertainTiming: Bool = false,
         detail: SleepDetail? = nil) {
        self.endOfWindow = endOfWindow
        self.onset = onset
        self.wake = wake
        self.asleepMinutes = asleepMinutes
        self.awakeMinutes = awakeMinutes
        self.unknownMinutes = unknownMinutes
        self.uncertainTiming = uncertainTiming
        self.detail = detail
    }

    var minutesForRecovery: Double? {
        let total = asleepMinutes + awakeMinutes + unknownMinutes
        guard !uncertainTiming, total > 0, asleepMinutes >= 180, asleepMinutes <= 600,
              Double(unknownMinutes) / Double(total) <= 0.15 else { return nil }
        return Double(asleepMinutes)
    }
}

enum SleepEstimate {
    private enum Minute { case quiet, active, unknown }

    static func adjusted(window: DateInterval, bounds: DateInterval, heart: [OvernightReading],
                         motion: [MotionReading], restingReference: Double?) -> NightSleep {
        let minutes = SleepMinute.timeline(in: bounds, heart: heart, motion: motion)
        let reference = restingReference ?? median(minutes.compactMap(\.heartRate)).map { $0 - 5 } ?? 55
        let states = minutes.map { classify($0, reference: reference) }
        var detail = describe(minutes, states: states)
        detail.manualTiming = true
        detail.breathingRate = NightBreathing.rate(in: bounds, heart: heart)
        return .init(endOfWindow: window.end, onset: bounds.start, wake: bounds.end,
                     asleepMinutes: states.filter { $0 == .quiet }.count,
                     awakeMinutes: states.filter { $0 == .active }.count,
                     unknownMinutes: states.filter { $0 == .unknown }.count, detail: detail)
    }

    static func estimate(window: DateInterval, heart: [OvernightReading],
                         motion: [MotionReading], restingReference: Double?, detectedWake: Date? = nil,
                         observedThrough: Date? = nil) -> NightSleep? {
        let end = detectedWake ?? observedThrough ?? window.end
        guard end.timeIntervalSince(window.start) >= 120 * 60 else { return nil }
        let rates = heart.map(\.bpm).sorted()
        guard !rates.isEmpty else { return nil }
        let reference = restingReference ?? Double(rates[rates.count / 5])
        guard (30...120).contains(reference) else { return nil }
        let timeline = SleepMinute.timeline(in: .init(start: window.start, end: end), heart: heart, motion: motion)
        let count = timeline.count
        let initial = timeline.map { classify($0, reference: reference) }
        // One brief wrist movement surrounded by stable sleep is not enough to
        // call a sustained awakening. Require a calm pulse before bridging it.
        var minutes = initial
        for index in 1..<(count - 1) where initial[index] == .active {
            if initial[index - 1] == .quiet && initial[index + 1] == .quiet,
               let bpm = timeline[index].heartRate, bpm <= reference + 10 {
                minutes[index] = .quiet
            }
        }
        // A sustained quiet run anchors a sleep segment. A gap bounded by two
        // such runs can still be part of the same night, but stays unclassified.
        let width = 15
        let supports = (0...count-width).compactMap { start -> Int? in
            let part = minutes[start..<(start + width)]
            return part.filter { $0 == .quiet }.count >= 12 ? start : nil
        }
        var bouts: [Range<Int>] = []
        for support in supports {
            if let last = bouts.last,
               support <= last.upperBound + 25 ||
                (support <= last.upperBound + 120 &&
                 minutes[last.upperBound..<support].filter({ $0 == .active }).count <= 5) {
                bouts[bouts.count - 1] = last.lowerBound..<(support + width)
            } else {
                bouts.append(support..<(support + width))
            }
        }
        guard let best = bouts.max(by: {
            minutes[$0].filter { $0 == .quiet }.count < minutes[$1].filter { $0 == .quiet }.count
        }) else { return nil }
        guard let first = best.first(where: { minutes[$0] == .quiet }),
              let last = best.last(where: { minutes[$0] == .quiet }) else { return nil }
        let bout = minutes[first...last]
        let quiet = bout.filter { $0 == .quiet }.count
        guard quiet >= 120 else { return nil }
        let motionSupported = bout.indices.filter { minutes[$0] == .quiet && timeline[$0].usable }.count
        if motionSupported < 30 {
            let prior = timeline[max(0, first - 75)..<first].compactMap(\.heartRate)
            let sleeping = bout.indices.filter { minutes[$0] == .quiet }.compactMap { timeline[$0].heartRate }
            // A low, steady pulse alone also occurs while awake. Require a
            // sustained drop from earlier in the evening for pulse-only nights.
            guard prior.count >= 20, let priorRate = median(prior), let sleepRate = median(sleeping),
                  priorRate >= sleepRate + 7 else { return nil }
        }
        if detectedWake != nil && count - last - 1 > 20 { return nil }
        // Detect missing coverage at either end. Gaps here cannot be included
        // in the count between the first and last supported sleep minutes.
        let usesPulseOnly = motionSupported < quiet
        func covered(_ indices: Range<Int>) -> Int {
            indices.filter { minutes[$0] != .unknown || (usesPulseOnly && timeline[$0].pulseVariability != nil) }.count
        }
        let uncertain = covered(max(0, first - 15)..<first) < 10 ||
            (detectedWake == nil && covered((last + 1)..<min(count, last + 16)) < 10)
        let final = detectedWake == nil ? last : count - 1
        let states = Array(minutes[first...final])
        var detail = describe(Array(timeline[first...final]), states: states)
        detail.detectedWake = detectedWake
        let night = DateInterval(start: window.start.addingTimeInterval(Double(first) * 60),
                                 end: window.start.addingTimeInterval(Double(final + 1) * 60))
        detail.breathingRate = NightBreathing.rate(in: night, heart: heart)
        return NightSleep(endOfWindow: window.end, onset: night.start, wake: night.end,
                          asleepMinutes: quiet, awakeMinutes: states.filter { $0 == .active }.count,
                          unknownMinutes: states.filter { $0 == .unknown }.count,
                          uncertainTiming: uncertain, detail: detail)
    }

    private static func classify(_ minute: SleepMinute, reference: Double) -> Minute {
        guard let bpm = minute.heartRate else { return .unknown }
        if minute.usable { return !minute.moving && bpm <= reference + 16 ? .quiet : .active }
        if (minute.motion.max() ?? 0) > 0.055 || (minute.pulseVariability != nil && bpm > reference + 16) {
            return .active
        }
        return minute.hasSteadyPulseEvidence && bpm <= reference + 14 ? .quiet : .unknown
    }

    private static func describe(_ minutes: [SleepMinute], states: [Minute]) -> SleepDetail {
        let quiet = states.map { $0 == .quiet }
        var detail = SleepInsights.describe(minutes, quiet: quiet, awake: states.map { $0 == .active })
        if zip(minutes, quiet).contains(where: { !$0.0.usable && $0.1 }) {
            detail.estimatedFromHeartRateOnly = true
        }
        return detail
    }

    static func detectedWake(in observed: DateInterval, earliest: Date, heart: [OvernightReading],
                             motion: [MotionReading], phoneLocked: [Int: Bool],
                             restingReference: Double?) -> Date? {
        let minutes = SleepMinute.timeline(in: observed, heart: heart, motion: motion)
        let start = max(120, Int(ceil(earliest.timeIntervalSince(observed.start) / 60)))
        let confirmation = 12
        guard minutes.count >= start + confirmation else { return nil }
        // Later morning activity can look like a second wake. Keep the first
        // confirmed wake unless the subsequent recording shows a return to rest.
        for index in start...(minutes.count - confirmation) {
            let before = minutes[(index - 30)..<index].compactMap(\.heartRate)
            guard before.count >= 24, let baseline = median(before),
                  restingReference.map({ baseline <= $0 + 13 }) ?? true else { continue }
            let rise = baseline + 8
            func active(_ minute: SleepMinute) -> Bool {
                minute.moving || (minute.heartRate.map { $0 >= rise } ?? false)
            }
            // Start at the first observed change, not partway through a rise.
            guard active(minutes[index]), minutes[index - 1].heartRate != nil,
                  !active(minutes[index - 1]) else { continue }
            let after = index..<(index + confirmation)
            let stayedActive = after.filter { active(minutes[$0]) }.count >= 10
            let unlockedAfterRise = (index - 10..<index).filter { phoneLocked[$0] == true }.count >= 7 &&
                (index..<index + 5).filter { active(minutes[$0]) }.count >= 3 &&
                (index + 4..<index + confirmation).filter { phoneLocked[$0] == false }.count >= 6
            guard stayedActive || unlockedAfterRise else { continue }

            let followUp = (index + confirmation)..<minutes.count
            var resumedSleep = 0
            for next in followUp {
                let minute = minutes[next]
                let quiet = minute.heartRate.map { $0 <= baseline + 5 } ?? false
                let corroborated = phoneLocked[next] == true || (minute.usable && !minute.moving)
                resumedSleep = quiet && corroborated ? resumedSleep + 1 : 0
                if resumedSleep >= 25 { break }
            }
            if resumedSleep < 25 { return observed.start.addingTimeInterval(Double(index) * 60) }
        }
        return nil
    }

    static func stillResting(at end: Date, heart: [OvernightReading],
                             motion: [MotionReading], restingReference: Double?) -> Bool {
        let interval = DateInterval(start: end.addingTimeInterval(-20 * 60), end: end)
        let minutes = SleepMinute.timeline(in: interval, heart: heart, motion: motion)
        guard let reference = restingReference ?? median(minutes.compactMap(\.heartRate)) else { return false }
        let states = minutes.map { classify($0, reference: reference) }
        return states.filter { $0 == .quiet }.count >= 17 &&
            states.suffix(5).filter { $0 == .quiet }.count >= 4
    }
}
