import Foundation

/// Decides when the strap streams nonstop motion: in workouts, while the wrist moves, and while the pulse
/// stays raised. After a still minute it stops, and short checks look for the next movement: every
/// 30 seconds by day and every minute at night.
struct WorkoutMotionCapture {
    static let lowBattery = 20
    static let exertionAboveResting = 27
    /// A strap lying still reads about 0.004.
    static let movement = 0.02
    static let stillness: TimeInterval = 60
    static let checkEvery: TimeInterval = 30
    static let checkReadings = 4

    private(set) var exertedMinutes: [Int] = []
    private(set) var streaming = false
    private(set) var lastMoved: Date?
    private(set) var lastReading: Date?

    /// Called with each new pulse reading.
    mutating func note(bpm: Int?, restingBPM: Int, at now: Date) {
        let minute = Self.minute(now)
        if let bpm, bpm >= restingBPM + Self.exertionAboveResting, exertedMinutes.last != minute {
            exertedMinutes.append(minute)
        }
        exertedMinutes.removeAll { $0 < minute - 10 }
    }

    /// Called with each live motion reading.
    mutating func note(activity: Double, at now: Date) {
        lastReading = now
        if activity >= Self.movement { lastMoved = now }
    }

    mutating func wanted(daytime: Bool, workoutActive: Bool, battery: Int?, at now: Date) -> Bool {
        let minute = Self.minute(now)
        if let battery, battery <= Self.lowBattery {
            streaming = false
        } else if workoutActive || isWithin(Self.stillness, of: lastMoved, at: now) {
            streaming = true
        } else if daytime, !isWithin(2 * Self.stillness, of: lastReading, at: now) {
            // Without readings nobody knows the wrist is still, so record rather than miss something.
            streaming = true
        } else if streaming {
            streaming = (exertedMinutes.last.map { minute - $0 <= 5 } ?? false)
        } else {
            streaming = exertedMinutes.filter { $0 >= minute - 3 }.count >= 3
        }
        return streaming
    }

    private func isWithin(_ limit: TimeInterval, of time: Date?, at now: Date) -> Bool {
        time.map { now.timeIntervalSince($0) < limit } ?? false
    }

    private static func minute(_ time: Date) -> Int { Int(floor(time.timeIntervalSince1970 / 60)) }
}

/// The class names used in labels.csv. Anything else
/// is left unlabelled in labels.csv and kept by name in workouts.csv.
enum TrainingLabel {
    static let classes: Set<String> = ["none", "walking", "running", "cycling", "stairs", "strength", "hiit", "jump_rope",
                                       "rowing", "elliptical", "sports", "basketball", "badminton", "table_tennis", "soccer",
                                       "catch"]

    static func name(for activity: WorkoutActivity) -> String? {
        if let title = activity.customTitle {
            let key = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let mapped = titled[key] { return mapped }
            if activity.kind == .other { return nil }
        }
        switch activity.kind {
        case .running: return "running"
        case .cycling: return "cycling"
        case .walking, .hiking: return "walking"
        case .strength: return "strength"
        case .rowing: return "rowing"
        case .hiit: return "hiit"
        case .elliptical: return "elliptical"
        case .stairs: return "stairs"
        case .basketball: return "basketball"
        case .soccer: return "soccer"
        // A sport the model has no name for yet.
        case .baseball, .tennis, .pickleball, .golf: return "sports"
        default: return nil
        }
    }

    static func name(for recording: MotionRecordingKind) -> String? {
        switch recording {
        case .walk: "walking"
        case .run: "running"
        case .stairs: "stairs"
        case .armsOnly: "none"
        case .stopAndGo, .other: nil
        }
    }

    private static let titled: [String: String] = [
        "baseball": "sports", "softball": "sports", "volleyball": "sports", "pickleball": "sports", "tennis": "sports",
        "golf": "sports", "football": "sports", "hockey": "sports", "lacrosse": "sports", "frisbee": "sports",
        "basketball": "basketball", "soccer": "soccer", "badminton": "badminton", "table tennis": "table_tennis",
        "ping pong": "table_tennis", "catch": "catch", "jump rope": "jump_rope",
        "gym": "strength", "weights": "strength", "weightlifting": "strength", "lifting": "strength",
        "powerlifting": "strength", "running": "running", "run": "running", "walk": "walking", "walking": "walking",
    ]
}

/// Writes labelled days: one folder per day named `<participant>_<date>` with accel.csv (t,x,y,z in g on the
/// strap clock), labels.csv, hr.csv and rest_hr.txt, plus workouts.csv with HaRVest's own names
/// and wear.csv with the wearer's wrist and hands.
enum TrainingExport {
    struct Labelled: Equatable {
        let start: Date
        let end: Date
        let name: String
        let label: String?
        let source: String
        var activity: WorkoutActivity? = nil
    }

    struct Summary: Equatable {
        var days = 0
        var labels = 0
        var samples = 0
        var skippedDays = 0
    }

    /// Workouts the wearer logged or confirmed, and finished labelled motion recordings.
    static func labels(workouts: [Workout], recordings: [MotionRecording]) -> [Labelled] {
        let logged = workouts.filter { !$0.isAutomatic }.compactMap { workout -> Labelled? in
            guard let end = workout.end, end > workout.start else { return nil }
            return .init(start: workout.start, end: end, name: workout.activity.title,
                         label: TrainingLabel.name(for: workout.activity), source: "workout", activity: workout.activity)
        }
        let recorded = recordings.compactMap { recording -> Labelled? in
            guard let end = recording.ended, end > recording.started else { return nil }
            return .init(start: recording.started, end: end, name: recording.kind.name,
                         label: TrainingLabel.name(for: recording.kind), source: "recording")
        }
        return (logged + recorded).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    /// Non-overlapping label rows. A row overlapping an earlier one is merged when the class
    /// matches and dropped when it doesn't, so a run recorded inside a run workout counts once.
    static func rows(_ labels: [Labelled], in day: DateInterval) -> [(start: Double, end: Double, label: String)] {
        var rows: [(start: Double, end: Double, label: String)] = []
        for item in labels {
            guard let label = item.label else { continue }
            let start = max(item.start, day.start).timeIntervalSince1970
            let end = min(item.end, day.end).timeIntervalSince1970
            guard end > start else { continue }
            if let last = rows.last, start < last.end {
                if last.label == label { rows[rows.count - 1].end = max(last.end, end) }
                continue
            }
            rows.append((start, end, label))
        }
        return rows
    }

    static func build(heart: HeartHistory, archive: MotionArchive, into root: URL, participant: String,
                      restingBPM: Int, wear: WearSettings = .init(), calendar: Calendar = .current) throws -> Summary {
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recordings = try archive.recordings()
        let all = labels(workouts: try heart.savedWorkouts(), recordings: recordings)
        var days: [Date] = []
        for item in all {
            var day = calendar.startOfDay(for: item.start)
            while day < item.end {
                if days.last != day && !days.contains(day) { days.append(day) }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }
        var summary = Summary()
        let dateName = DateFormatter()
        dateName.calendar = calendar
        dateName.timeZone = calendar.timeZone
        dateName.locale = Locale(identifier: "en_US_POSIX")
        dateName.dateFormat = "yyyy-MM-dd"
        for start in days.sorted() {
            guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
            let day = DateInterval(start: start, end: end)
            let rows = rows(all, in: day)
            let folder = root.appendingPathComponent("\(participant)_\(dateName.string(from: start))", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let written = try writeMotion(archive: archive, day: day, rows: rows,
                                          to: folder.appendingPathComponent("accel.csv"))
            // A day without motion inside a label is no use, so leave it out.
            guard written.labelled > 0 else {
                try FileManager.default.removeItem(at: folder)
                summary.skippedDays += 1
                continue
            }
            try write(["start,end,class"] + rows.map { "\(format($0.start)),\(format($0.end)),\($0.label)" },
                      to: folder.appendingPathComponent("labels.csv"))
            let pulse = try heart.workoutHeartSamples(in: day, merged: true)
            try write(["t,bpm"] + pulse.map { "\(format($0.time.timeIntervalSince1970)),\($0.bpm)" },
                      to: folder.appendingPathComponent("hr.csv"))
            try write(["\(restingBPM)"], to: folder.appendingPathComponent("rest_hr.txt"))
            let walked = recordings.filter { $0.started < day.end && ($0.ended ?? .distantPast) > day.start }
            try write(["start,end,kind,strap_wrist,counted_steps"] + walked.sorted { $0.started < $1.started }.map {
                "\(format($0.started.timeIntervalSince1970)),\(format(($0.ended ?? $0.started).timeIntervalSince1970)),\($0.kind.rawValue),\($0.wrist),\($0.countedSteps.map(String.init) ?? "")"
            }, to: folder.appendingPathComponent("steps.csv"))
            let named = all.filter { $0.end > day.start && $0.start < day.end }
            try write(["start,end,name,class,source,strap_arm"] + named.map {
                "\(format($0.start.timeIntervalSince1970)),\(format($0.end.timeIntervalSince1970)),\(csv($0.name)),\($0.label ?? ""),\($0.source),\($0.activity.flatMap(wear.strapArm) ?? "")"
            }, to: folder.appendingPathComponent("workouts.csv"))
            try write(["setting,value", "strap_wrist,\(wear.strapWrist)"] + SportHand.allCases.map {
                "\($0.rawValue),\(wear.hands[$0] ?? "")"
            }, to: folder.appendingPathComponent("wear.csv"))
            summary.days += 1
            summary.labels += rows.count
            summary.samples += written.samples
        }
        try write([
            "HaRVest training data from your strap. This is private health data: share it only with people you trust.",
            "",
            "One folder per day, named <participant>_<date>:",
            "accel.csv  t,x,y,z: every motion sample HaRVest kept, in g, t in Unix seconds on the strap clock.",
            "           Nonstop in workouts and while the wrist moves. While it is still, or the strap battery is low,",
            "           only short checks. A gap usually means no movement.",
            "labels.csv start,end,class: workouts the wearer logged or confirmed, and labelled motion recordings.",
            "           Sports the model has no name for (baseball, pickleball, tennis, golf) are \"sports\".",
            "           Arms-only recordings are \"none\". Unlabelled time is not rest.",
            "hr.csv     t,bpm: one pulse reading a second.",
            "rest_hr.txt resting pulse in bpm.",
            "steps.csv  start,end,kind,strap_wrist,counted_steps: motion recordings and the steps the wearer counted.",
            "workouts.csv: the same intervals with HaRVest's own names, including ones with no class.",
            "           strap_arm is what the strap's arm does there: playing or other, or lead or trail in golf and boxing.",
            "wear.csv   the strap's wrist and the wearer's side in each sport, as set when this was exported.",
            "",
            "Days without motion inside a label are left out: \(summary.skippedDays).",
        ], to: root.appendingPathComponent("README.txt"))
        return summary
    }

    /// Streams one day of motion to a CSV an hour at a time. Returns how many samples
    /// were written and how many fall inside a label.
    private static func writeMotion(archive: MotionArchive, day: DateInterval,
                                    rows: [(start: Double, end: Double, label: String)],
                                    to file: URL) throws -> (samples: Int, labelled: Int) {
        FileManager.default.createFile(atPath: file.path, contents: Data("t,x,y,z\n".utf8))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var written = (samples: 0, labelled: 0)
        var hour = day.start
        while hour < day.end {
            let next = min(hour.addingTimeInterval(3600), day.end)
            let packets = try archive.motion(receivedFrom: hour.addingTimeInterval(-150), to: next.addingTimeInterval(130))
            let samples = StrapActivity.samples(packets).filter {
                $0.t >= hour.timeIntervalSince1970 && $0.t < next.timeIntervalSince1970
            }.sorted { $0.t < $1.t }
            var text = ""
            text.reserveCapacity(samples.count * 40)
            for sample in samples {
                text += "\(format(sample.t)),\(value(sample.x)),\(value(sample.y)),\(value(sample.z))\n"
                written.samples += 1
                if rows.contains(where: { sample.t >= $0.start && sample.t < $0.end }) { written.labelled += 1 }
            }
            if !text.isEmpty { try handle.write(contentsOf: Data(text.utf8)) }
            hour = next
        }
        return written
    }

    private static func write(_ lines: [String], to file: URL) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    }

    private static func format(_ time: Double) -> String { String(format: "%.4f", time) }
    private static func value(_ g: Double) -> String { String(format: "%.6f", g) }
    private static func csv(_ text: String) -> String {
        text.contains(",") || text.contains("\"") ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }
}
