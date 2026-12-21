import Foundation

/// A workout whoop-activity found in the strap's motion.
struct ActivityLabel: Equatable {
    let interval: DateInterval
    /// The model's own name, such as "badminton".
    let type: String
    let kind: WorkoutKind
    let title: String?

    /// Sports that look alike on the wrist. HaRVest's pickleball matcher, which
    /// learns from the wearer's own games, may still call one of these pickleball.
    var racketLike: Bool { ["sports", "badminton", "table_tennis", "other"].contains(type) }

    init?(type: String, interval: DateInterval) {
        guard let (kind, title) = Self.activity(for: type) else { return nil }
        self.interval = interval
        self.type = type
        self.kind = kind
        self.title = title
    }

    init?(_ session: Session) {
        guard session.end > session.start else { return nil }
        self.init(type: session.type, interval: DateInterval(
            start: Date(timeIntervalSince1970: session.start), end: Date(timeIntervalSince1970: session.end)))
    }

    /// Walks are not workouts here, so the model's walks are left out.
    static func activity(for type: String) -> (WorkoutKind, String?)? {
        switch type {
        case "running": (.running, nil)
        case "cycling": (.cycling, nil)
        case "stairs": (.stairs, nil)
        case "strength": (.strength, nil)
        case "hiit": (.hiit, nil)
        case "rowing": (.rowing, nil)
        case "elliptical": (.elliptical, nil)
        case "basketball": (.basketball, nil)
        case "soccer": (.soccer, nil)
        case "jump_rope": (.other, "Jump rope")
        case "catch": (.other, "Catch")
        // Badminton and table tennis are often confused with each other and with tennis.
        case "badminton", "table_tennis": (.other, "Racket sport")
        case "sports": (.other, "Sport")
        default: nil
        }
    }

    /// The label covering most of a heart-rate workout, if one covers at least half of it.
    static func best(_ labels: [ActivityLabel], for interval: DateInterval) -> ActivityLabel? {
        func overlap(_ label: ActivityLabel) -> TimeInterval {
            max(0, min(interval.end, label.interval.end).timeIntervalSince(max(interval.start, label.interval.start)))
        }
        guard let best = labels.max(by: { overlap($0) < overlap($1) }),
              overlap(best) >= 0.5 * interval.duration, interval.duration > 0 else { return nil }
        return best
    }
}

/// Runs whoop-activity over the motion the app archived. Each hour's windows are
/// scored once and kept until that hour's packets change.
final class StrapActivity {
    static let shared: StrapActivity? = ActivityModel.installed().map(StrapActivity.init)

    let model: ActivityModel
    private struct Window {
        let start: Double
        let probs: [Float]
        let sport: [Float]
        let rms: Double
    }
    private struct Hour {
        let packets: Int
        let newest: Int64
        let windows: [Window]
    }
    private var hours: [Int: Hour] = [:]
    private let lock = NSLock()

    init(model: ActivityModel) { self.model = model }

    var name: String { model.name }

    func labels(archive: MotionArchive, heart: [WorkoutHeartSample], restingBPM: Int,
                in interval: DateInterval) throws -> [ActivityLabel] {
        lock.lock()
        defer { lock.unlock() }
        let first = Int(floor(interval.start.timeIntervalSince1970 / 3600))
        let last = Int(floor(interval.end.timeIntervalSince1970 / 3600))
        guard last >= first else { return [] }
        var windows: [Window] = []
        for hour in first...last {
            let start = Double(hour) * 3600, end = start + 3600
            // The strap may send a packet up to two minutes after measuring it,
            // and a window needs ten seconds after its start.
            let from = Date(timeIntervalSince1970: start - 150), to = Date(timeIntervalSince1970: end + 130)
            let summary = try archive.motionSummary(receivedFrom: from, to: to)
            if let saved = hours[hour], saved.packets == summary.count, saved.newest == summary.newest {
                windows += saved.windows
                continue
            }
            let made = makeWindows(accel: Self.samples(try archive.motion(receivedFrom: from, to: to)),
                                   hopS: model.card.recommendedHopS ?? WhoopActivityConstants.gridSeconds)
            let size = WhoopActivityConstants.windowSamples * 3
            var scored: [Window] = []
            for i in 0..<made.count where made.starts[i] >= start && made.starts[i] < end {
                let result = try model.classify(Array(made.accel[(i * size)..<((i + 1) * size)]))
                scored.append(.init(start: made.starts[i], probs: result.probs, sport: result.sport, rms: motionRms(made, i)))
            }
            hours[hour] = Hour(packets: summary.count, newest: summary.newest, windows: scored)
            windows += scored
        }
        hours = hours.filter { $0.key >= first }
        windows = windows.filter { $0.start >= interval.start.timeIntervalSince1970 && $0.start < interval.end.timeIntervalSince1970 }
            .sorted { $0.start < $1.start }
        guard !windows.isEmpty else { return [] }

        let pulse = heart.map { HrSample(t: $0.time.timeIntervalSince1970, bpm: Double($0.bpm)) }
        let elevation = Self.elevation(windows.map(\.start), heart: pulse, restingBPM: Double(restingBPM))
        let times = windows.map(\.start)
        let refined = try model.refine(windows.map(\.probs), rms: windows.map(\.rms), hrElevation: elevation, times: times)
        return detectSessions(probs: refined, t: times, hrElev: pulse.isEmpty ? nil : elevation, card: model.card,
                              sportLogits: windows.map(\.sport)).compactMap(ActivityLabel.init)
    }

    /// Each window's median pulse above resting over its ten seconds, as whoop-activity's
    /// makeWindows computes it, with every second looked up in one pass.
    static func elevation(_ starts: [Double], heart: [HrSample], restingBPM: Double) -> [Double] {
        let seconds = WhoopActivityConstants.hrLength
        let lookups = starts.indices.flatMap { w in (0..<seconds).map { (w, starts[w] + Double($0)) } }
            .sorted { $0.1 < $1.1 }
        let values = hrAt1Hz(heart, times: lookups.map(\.1))
        var perWindow = [[Float]](repeating: [], count: starts.count)
        for (lookup, value) in zip(lookups, values) { perWindow[lookup.0].append(value) }
        return perWindow.map { values in
            guard values.count == seconds, values.allSatisfy(\.isFinite) else { return .nan }
            let sorted = values.map(Double.init).sorted()
            return (sorted[seconds / 2 - 1] + sorted[seconds / 2]) / 2 - restingBPM
        }
    }

    /// Motion samples in g on the strap's clock, from full (R10) and compact (0x33) packets.
    /// Only the strap that sent the most packets is used, so two straps never mix.
    static func samples(_ packets: [ArchivedMotion]) -> [AccelSample] {
        let counts = Dictionary(grouping: packets, by: \.strap).mapValues(\.count)
        guard let strap = counts.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return [] }
        var samples: [AccelSample] = []
        var compact: [CompactMotionPacket] = []
        for packet in packets where packet.strap == strap {
            let frame = packet.frame, received = Date(timeIntervalSince1970: packet.received)
            if frame.count == 1928, frame[4] == 0x2b, frame[5] == 10,
               let time = StrapClock.timestamp(frame, at: 11), StrapClock.observed(time, received: received) != nil {
                let spacing = MotionSegments.packetSeconds / 100
                for (i, value) in MotionSegments.samples(frame).enumerated() {
                    samples.append(.init(t: time + Double(i) * spacing, x: value.x, y: value.y, z: value.z))
                }
            } else if let slice = CompactMotionPacket(frame),
                      StrapClock.observed(Double(slice.second), received: received) != nil {
                compact.append(slice)
            }
        }
        return samples + compactSamples(compact)
    }

    /// A compact packet is a 0.1 s slice of ten 100 Hz samples. Its frame index counts
    /// slices (step 1) or samples (step 10) and the strap stamps only the whole second, so
    /// consecutive slices are laid end to end and the run is placed where every slice
    /// falls inside its stamped second. Lost slices (up to a second) leave a gap.
    static func compactSamples(_ packets: [CompactMotionPacket]) -> [AccelSample] {
        var samples: [AccelSample] = []
        var run: [(slice: CompactMotionPacket, offset: Double)] = []
        var unit: UInt16 = 0
        func place() {
            guard !run.isEmpty else { return }
            let low = run.map { Double($0.slice.second) - $0.offset }.max()!
            let high = run.map { Double($0.slice.second) + 1 - $0.offset }.min()!
            let base = low < high ? (low + high) / 2 : low
            for (slice, offset) in run {
                for (j, value) in slice.samples.enumerated() {
                    samples.append(.init(t: base + offset + Double(j) * 0.01, x: value.x, y: value.y, z: value.z))
                }
            }
            run = []
            unit = 0
        }
        for packet in packets {
            if let last = run.last {
                let step = packet.index &- last.slice.index
                let seconds = Int64(packet.second) - Int64(last.slice.second)
                if unit == 0, step == 1 || step == 10 { unit = step }
                if unit != 0, step > 0, step % unit == 0, step / unit <= 10, (0...2).contains(seconds) {
                    run.append((packet, last.offset + Double(step / unit) * 0.1))
                    continue
                }
                place()
            }
            run.append((packet, 0))
        }
        place()
        return samples
    }
}
