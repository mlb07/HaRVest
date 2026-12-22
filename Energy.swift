import Foundation

/// Body details for the calorie estimate. They are kept in the app's own database.
struct BodyProfile: Codable, Equatable {
    enum Sex: String, Codable, CaseIterable, Identifiable {
        case male, female
        var id: Self { self }
    }

    struct WeighIn: Codable, Equatable {
        let day: Date
        let kilograms: Double
    }

    let sex: Sex
    let birthDate: Date
    let heightCentimeters: Double
    let bodyFatPercent: Double?
    /// Oldest first, so an earlier day keeps the weight it had.
    let weighIns: [WeighIn]

    init?(sex: Sex, birthDate: Date, heightCentimeters: Double, bodyFatPercent: Double? = nil,
          weighIns: [WeighIn], now: Date = Date()) {
        let years = now.timeIntervalSince(birthDate) / 31_557_600
        guard (18...100).contains(years), (120...230).contains(heightCentimeters),
              bodyFatPercent.map({ (3...65).contains($0) }) ?? true,
              !weighIns.isEmpty, weighIns.allSatisfy({ (35...300).contains($0.kilograms) }) else { return nil }
        self.sex = sex
        self.birthDate = birthDate
        self.heightCentimeters = heightCentimeters
        self.bodyFatPercent = bodyFatPercent
        self.weighIns = weighIns.sorted { $0.day < $1.day }
    }

    func age(at time: Date) -> Double { max(18, time.timeIntervalSince(birthDate) / 31_557_600) }

    func kilograms(at time: Date) -> Double {
        (weighIns.last { $0.day <= time } ?? weighIns[0]).kilograms
    }

    /// From sex, age, height and weight, or from lean mass when body fat is known.
    func restingCaloriesPerDay(at time: Date) -> Double {
        let weight = kilograms(at: time)
        if let bodyFatPercent { return 370 + 21.6 * weight * (1 - bodyFatPercent / 100) }
        return 10 * weight + 6.25 * heightCentimeters - 5 * age(at: time) + (sex == .male ? 5 : -161)
    }

    /// The same details with a weight for this day, replacing one already saved for it.
    func weighing(_ kilograms: Double, on time: Date, calendar: Calendar = .current) -> [WeighIn] {
        weighIns.filter { !calendar.isDate($0.day, inSameDayAs: time) } +
            [.init(day: calendar.startOfDay(for: time), kilograms: kilograms)]
    }
}

struct EnergyMinute: Equatable {
    var bpm: Double?
    /// Movement energy from the wrist, in joules per minute per kilogram.
    var motion: Double?
    var asleep = false
    var kind: WorkoutKind?
    /// Ground speed in meters per second.
    var speed: Double?
}

/// Energy above rest, in joules per minute per kilogram of body weight.
///
/// Each minute weighs heart rate against wrist movement.
struct EnergyModel {
    static let joulesPerCalorie = 4184.0
    /// One MET above rest: 3.5 ml of oxygen per minute per kilogram at 20.9 J each.
    static let met = 73.15
    /// Share of the day's energy left after digesting food. What was eaten is unknown, so this is the usual
    /// 10% of everything burned, true for someone who eats about what they burn.
    static let afterDigestion = 0.9
    static let asleepShareOfRest = 0.95

    let sex: BodyProfile.Sex
    let age: Double
    let resting: Double
    let heartRate: WorkoutHeartRateProfile?

    init(body: BodyProfile, heartRate: WorkoutHeartRateProfile?, at time: Date) {
        sex = body.sex
        age = body.age(at: time)
        resting = body.restingCaloriesPerDay(at: time) * Self.joulesPerCalorie / 1440 / body.kilograms(at: time)
        self.heartRate = heartRate
    }

    /// Energy from heart rate above its sleeping level.
    func heart(_ bpm: Double) -> Double? {
        guard let heartRate else { return nil }
        let asleep = Double(heartRate.restingBPM)
        let man = sex == .male ? 1.0 : 0
        let slope = 6.22 - 0.003 * age + 0.28 * man - 0.0062 * asleep
        return max(0, slope * (min(bpm, Double(heartRate.maximumBPM)) - asleep) +
                      0.21 * age + 3.9 * man - 0.97 * asleep - 31.8)
    }

    /// Movement energy from the strength of wrist movement within a second, in g.
    static func motion(activity: Double) -> Double { min(600, max(0, 466.47 * activity - 12.25)) }

    /// Movement energy from how far the strap turned between seconds. A weak guide, so it is held low.
    static func motion(turning: Double) -> Double { min(120, max(0, 245.93 * turning + 10.15)) }

    /// Level ground: a walking equation up to 2 m/s, then a running equation.
    func ground(speed: Double) -> Double {
        guard speed >= 2 else {
            return max(0, (1.44 + 1.94 * pow(max(0, speed), 0.43) + 0.24 * pow(max(0, speed), 4)) * 60 - resting)
        }
        return 0.2 * speed * 60 * 20.9
    }

    /// Nil when nothing was measured in the minute.
    func active(_ minute: EnergyMinute) -> Double? {
        if minute.asleep { return minute.bpm == nil && minute.motion == nil ? nil : 0 }
        let heart = minute.bpm.flatMap(heart)
        if let kind = minute.kind {
            if let speed = minute.speed, [.walking, .running, .hiking].contains(kind) {
                return heart.map { ($0 + ground(speed: speed)) / 2 } ?? ground(speed: speed)
            }
            guard let heart else { return (kind.met - 1) * Self.met }
            // Lifting raises heart rate more than energy use.
            if kind == .strength { return min(heart, 5 * Self.met) }
            if kind.wristMisleads { return heart }
        }
        guard let heart, let heartRate, let bpm = minute.bpm else { return minute.motion }
        let asleep = Double(heartRate.restingBPM)
        let raised = bpm > asleep + 27
        guard let motion = minute.motion else { return raised ? heart : 0 }
        let share: Double
        if motion > 30 {
            share = bpm > asleep + 0.5 * (Double(heartRate.maximumBPM) - asleep) ? 0.9 : 0.5
        } else {
            share = raised ? 0.5 : (motion > 0 ? 0.1 : 0)
        }
        return share * heart + (1 - share) * motion
    }
}

extension WorkoutKind {
    /// Typical energy cost, used only without a pulse.
    var met: Double {
        switch self {
        case .running, .basketball: 7.5
        case .cycling, .hiit, .soccer: 7
        case .tennis: 6.8
        case .skiing: 6.3
        case .pickleball: 6
        case .swimming, .boxing: 5.8
        case .hiking: 5.3
        case .rowing, .elliptical, .baseball, .paddling, .dance: 5
        case .golf: 4.5
        case .walking, .other: 3.8
        case .strength: 3.5
        case .stairs: 9.3
        case .pilates: 2.8
        case .yoga, .mobility: 2.3
        }
    }

    /// The wrist stays still, or moves for other reasons, while the body works.
    var wristMisleads: Bool {
        switch self {
        case .cycling, .rowing, .elliptical, .stairs, .swimming, .paddling, .strength: true
        default: false
        }
    }
}

struct DayEnergy: Identifiable, Equatable {
    let day: Date
    /// Everything the body burns without moving, digesting food included.
    let resting: Double
    let active: Double
    let measuredMinutes: Int
    let elapsedMinutes: Int
    /// Active calories for each saved workout.
    let workouts: [Int64: Double]
    /// Active calories in each hour from the start of the day.
    let hours: [Double]

    var id: Date { day }
    var total: Double { resting + active }
    var coverage: Double { elapsedMinutes > 0 ? Double(measuredMinutes) / Double(elapsedMinutes) : 0 }

    init(interval: DateInterval, minutes: [EnergyMinute], workoutIDs: [Int64?], body: BodyProfile,
         heartRate: WorkoutHeartRateProfile?) {
        let model = EnergyModel(body: body, heartRate: heartRate, at: interval.start)
        let scale = body.kilograms(at: interval.start) / EnergyModel.joulesPerCalorie
        var resting = 0.0, active = 0.0, measured = 0
        var workouts: [Int64: Double] = [:]
        var hours = Array(repeating: 0.0, count: (minutes.count + 59) / 60)
        for (index, minute) in minutes.enumerated() {
            // The last minute of an unfinished day counts only as far as it has gone.
            let share = min(1, max(0, interval.duration / 60 - Double(index)))
            resting += model.resting * scale * share * (minute.asleep ? EnergyModel.asleepShareOfRest : 1)
            if minute.bpm != nil || minute.motion != nil || minute.speed != nil { measured += 1 }
            guard let above = model.active(minute) else { continue }
            let calories = above * scale * share
            active += calories
            hours[index / 60] += calories
            if let id = workoutIDs[index] { workouts[id, default: 0] += calories }
        }
        day = interval.start
        self.resting = (resting + active) / EnergyModel.afterDigestion - active
        self.active = active
        measuredMinutes = measured
        elapsedMinutes = minutes.count
        self.workouts = workouts
        self.hours = hours
    }
}

enum EnergyMinutes {
    static let pulseStep = 5
    static let largestPulseJump = 10.0

    /// Whether a minute's pulse jumps around more than a heart can. Such a minute goes by movement instead.
    static func isErratic(_ buckets: [HeartBucket]) -> Bool {
        let rows = buckets.sorted { $0.time < $1.time }
        let jumps = zip(rows, rows.dropFirst()).compactMap { first, next -> Double? in
            guard next.time.timeIntervalSince(first.time) <= Double(2 * pulseStep) else { return nil }
            return abs(Double(next.bpmSum) / Double(next.samples) - Double(first.bpmSum) / Double(first.samples))
        }.sorted()
        guard !jumps.isEmpty else { return false }
        return (jumps[(jumps.count - 1) / 2] + jumps[jumps.count / 2]) / 2 > largestPulseJump
    }

    /// Fills pulse gaps of up to three minutes in a straight line. Longer gaps stay empty.
    static func bridged(_ bpm: [Double?], longest: Int = 3) -> [Double?] {
        var result = bpm
        var previous: Int?
        for index in bpm.indices where bpm[index] != nil {
            if let previous, index - previous > 1, index - previous - 1 <= longest,
               let first = bpm[previous], let last = bpm[index] {
                for gap in (previous + 1)..<index {
                    result[gap] = first + (last - first) * Double(gap - previous) / Double(index - previous)
                }
            }
            previous = index
        }
        return result
    }

    /// Speed in each minute that a route covers for at least half its length.
    static func speeds(route: WorkoutRoute, start: Date, count: Int) -> [Double?] {
        var meters = Array(repeating: 0.0, count: count)
        var seconds = Array(repeating: 0.0, count: count)
        for segment in route.segments {
            for (from, to) in zip(segment, segment.dropFirst()) {
                let begin = from.time.timeIntervalSince(start), end = to.time.timeIntervalSince(start)
                guard end > begin, end > 0 else { continue }
                let pace = from.distance(to: to) / (end - begin)
                var minute = max(0, Int(begin / 60))
                while minute < count, Double(minute) * 60 < end {
                    let covered = min(end, Double(minute + 1) * 60) - max(begin, Double(minute) * 60)
                    if covered > 0 {
                        meters[minute] += pace * covered
                        seconds[minute] += covered
                    }
                    minute += 1
                }
            }
        }
        return zip(meters, seconds).map { $1 >= 30 ? $0 / $1 : nil }
    }
}

extension HeartHistory {
    static let bodyKey = "body"

    func dayEnergy(in interval: DateInterval, body: BodyProfile, heartRate: WorkoutHeartRateProfile?,
                   workouts: [Workout], nights: [NightSleep], naps: [SleepNap]) throws -> DayEnergy {
        let count = max(0, Int((interval.duration / 60).rounded(.up)))
        var minutes = Array(repeating: EnergyMinute(), count: count)
        var workoutIDs = [Int64?](repeating: nil, count: count)
        func index(_ time: Date) -> Int? {
            let minute = Int(floor(time.timeIntervalSince(interval.start) / 60))
            return minutes.indices.contains(minute) ? minute : nil
        }
        func each(_ start: Date, _ end: Date, _ body: (Int) -> Void) {
            // A minute belongs to whatever covers its middle.
            let first = Int((start.timeIntervalSince(interval.start) / 60 - 0.5).rounded(.up))
            let last = Int((end.timeIntervalSince(interval.start) / 60 - 0.5).rounded(.up))
            for minute in max(0, first)..<max(max(0, first), min(count, last)) { body(minute) }
        }

        var bpm = [Double?](repeating: nil, count: count)
        var erratic = Set<Int>()
        // Buckets are aligned to the clock, as every supported time zone starts its days on a whole minute.
        let pulse = try buckets(from: interval.start, to: interval.end, seconds: EnergyMinutes.pulseStep).filter { $0.samples > 0 }
        for (minute, rows) in Dictionary(grouping: pulse, by: { index($0.time.addingTimeInterval(2.5)) }) {
            guard let minute else { continue }
            let mean = Double(rows.reduce(0) { $0 + $1.bpmSum }) / Double(rows.reduce(0) { $0 + $1.samples })
            if EnergyMinutes.isErratic(rows) { erratic.insert(minute) } else if (25...240).contains(mean) { bpm[minute] = mean }
        }
        for (minute, value) in EnergyMinutes.bridged(bpm).enumerated() where !erratic.contains(minute) { minutes[minute].bpm = value }

        func means(_ readings: [MotionReading]) -> [(sum: Double, count: Int)] {
            var totals = Array(repeating: (sum: 0.0, count: 0), count: count)
            for reading in readings {
                guard let minute = index(reading.time) else { continue }
                totals[minute].sum += reading.activity
                totals[minute].count += 1
            }
            return totals
        }
        // Resting probes come every third minute, so each one also covers its neighbors.
        let bursts = means(try motionReadings(in: interval, includingBackfill: false))
        let turning = means(try orientationChanges(in: interval))
        for minute in minutes.indices {
            let steady = bursts[minute].count >= 20
            let near = steady ? bursts[minute...minute] : bursts[max(0, minute - 1)...min(count - 1, minute + 1)]
            let readings = near.reduce(0) { $0 + $1.count }
            if readings > 0 {
                minutes[minute].motion = EnergyModel.motion(activity: near.reduce(0) { $0 + $1.sum } / Double(readings))
            } else if turning[minute].count >= 20 {
                minutes[minute].motion = EnergyModel.motion(turning: turning[minute].sum / Double(turning[minute].count))
            }
        }

        for (start, end) in nights.map({ ($0.onset, $0.wake) }) + naps.map({ ($0.start, $0.end) }) {
            each(start, end) { minutes[$0].asleep = true }
        }
        for workout in workouts {
            let end = workout.end ?? interval.end
            guard workout.start < interval.end, end > interval.start else { continue }
            let route = workout.recordsRoute ?
                WorkoutRoute(fixes: try workoutGPS(for: workout, before: end), kind: workout.activity.kind) : nil
            let speeds = route.map { EnergyMinutes.speeds(route: $0, start: interval.start, count: count) }
            each(workout.start, end) { minute in
                minutes[minute].asleep = false
                minutes[minute].kind = workout.activity.kind
                minutes[minute].speed = speeds?[minute]
                workoutIDs[minute] = workout.id
            }
        }
        return DayEnergy(interval: interval, minutes: minutes, workoutIDs: workoutIDs, body: body, heartRate: heartRate)
    }

    /// Newest first. Earlier days without any readings are left out.
    func dayEnergy(now: Date, body: BodyProfile, heartRate: WorkoutHeartRateProfile?, count: Int,
                   calendar: Calendar = .current) throws -> [DayEnergy] {
        let today = calendar.startOfDay(for: now)
        let workouts = try savedWorkouts() + [try activeWorkout()].compactMap { $0 }
        let nights = try sleepNights(), naps = try naps()
        return try (0..<count).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today),
                  let next = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            let energy = try dayEnergy(in: DateInterval(start: day, end: min(next, now)), body: body, heartRate: heartRate,
                                       workouts: workouts, nights: nights, naps: naps)
            return offset == 0 || energy.measuredMinutes > 0 ? energy : nil
        }
    }
}
