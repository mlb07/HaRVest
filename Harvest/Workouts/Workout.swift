import Combine
import Foundation

enum WorkoutKind: String, CaseIterable, Identifiable {
    case running, cycling, swimming, walking, strength, hiking, rowing, yoga, pilates, hiit
    case elliptical, stairs, tennis, pickleball, soccer, basketball, baseball, golf, skiing, paddling, boxing, dance, mobility
    case other

    var id: Self { self }

    var supportsGPS: Bool {
        switch self {
        case .running, .cycling, .walking, .hiking, .skiing, .other: true
        default: false
        }
    }

    var gpsSpeedLimit: Double {
        switch self {
        case .walking, .hiking: 7
        case .running: 13
        case .cycling, .skiing: 35
        default: 25
        }
    }

    var title: String {
        switch self {
        case .strength: "Strength training"
        case .hiit: "HIIT"
        case .stairs: "Stair climbing"
        case .other: "Custom activity"
        default: rawValue.capitalized
        }
    }

    var icon: String {
        switch self {
        case .running: "figure.run"
        case .cycling: "bicycle"
        case .swimming: "figure.pool.swim"
        case .walking: "figure.walk"
        case .strength: "dumbbell"
        case .hiking: "figure.hiking"
        case .rowing, .paddling: "oar.2.crossed"
        case .yoga, .pilates, .mobility: "figure.mind.and.body"
        case .tennis, .pickleball: "tennis.racket"
        case .soccer: "soccerball"
        case .basketball: "basketball"
        case .baseball: "figure.baseball"
        case .golf: "figure.golf"
        case .skiing: "figure.skiing.downhill"
        case .boxing: "figure.boxing"
        case .dance: "figure.dance"
        default: "figure.mixed.cardio"
        }
    }
}

struct WorkoutActivity: Equatable {
    let kind: WorkoutKind
    let customTitle: String?

    init(_ kind: WorkoutKind, customTitle: String? = nil) {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A custom activity named like a built-in one, such as "Baseball" logged before
        // that type existed, becomes the built-in type.
        let named = kind == .other ? WorkoutKind.allCases.first {
            $0 != .other && $0.title.caseInsensitiveCompare(trimmed) == .orderedSame
        } : nil
        self.kind = named ?? kind
        self.customTitle = self.kind == .other && !trimmed.isEmpty ? String(trimmed.prefix(60)) : nil
    }

    var title: String { customTitle ?? kind.title }
}

struct WorkoutHeartRateProfile: Equatable {
    let restingBPM: Int
    let maximumBPM: Int

    init?(restingBPM: Int, maximumBPM: Int) {
        guard (25...120).contains(restingBPM), (80...240).contains(maximumBPM),
              maximumBPM >= restingBPM + 20 else { return nil }
        self.restingBPM = restingBPM
        self.maximumBPM = maximumBPM
    }
}

struct Workout: Identifiable, Equatable {
    let id: Int64
    let activity: WorkoutActivity
    let start: Date
    let end: Date?
    let heartRateProfile: WorkoutHeartRateProfile?
    let recordsRoute: Bool
    var isAutomatic = false

    func duration(at now: Date) -> TimeInterval {
        max(0, (end ?? now).timeIntervalSince(start))
    }
}

struct WorkoutHeartSample {
    let time: Date
    let bpm: Int
}

struct WorkoutSummary {
    let latest: WorkoutHeartSample?
    let recent: [WorkoutHeartSample]
    let averageBPM: Int?
    let peakBPM: Int?
    let measuredSeconds: TimeInterval
    let strain: Double?
    let route: WorkoutRoute?
    let zoneSeconds: [TimeInterval]
    /// Estimated calories above rest. Needs body details.
    var activeCalories: Double?

    init(samples: [WorkoutHeartSample], profile: WorkoutHeartRateProfile?, end: Date, route: WorkoutRoute? = nil) {
        self.route = route
        latest = samples.last
        recent = Array(samples.suffix(from: samples.firstIndex {
            end.timeIntervalSince($0.time) <= 300
        } ?? samples.endIndex))
        averageBPM = samples.isEmpty ? nil : Int((Double(samples.reduce(0) { $0 + $1.bpm }) /
                                                   Double(samples.count)).rounded())
        peakBPM = samples.map(\.bpm).max()

        let cardio = CardioLoad(samples: samples, profile: profile)
        measuredSeconds = cardio.seconds
        zoneSeconds = cardio.zoneSeconds
        strain = profile != nil && cardio.seconds > 0 ? WorkoutStrain.score(load: cardio.load) : nil
    }
}

enum WorkoutStrain {
    // Cardiovascular load checkpoints in order of increasing score. Interpolating
    // between these points gives Strain on the 0–21 scale.
    private static let wholeScoreLoads = [
        0.0, 0.00000662, 0.00001160, 0.00002060, 0.00003620, 0.00053407,
        0.00107911, 0.00165386, 0.00226540, 0.00292480, 0.00364918, 0.00446901,
        0.00545545, 0.00679477, 0.00865309, 0.01074586, 0.01313524, 0.01600073,
        0.01978419, 0.02454081, 0.02997906,
    ]
    private static let upperCheckpoints: [(load: Double, score: Double)] = [
        (0.03680767, 20.5), (0.04066353, 20.6), (0.05255037, 20.7),
        (0.14355505, 20.8), (0.34874366, 20.9), (0.70195765, 21),
    ]
    private static let checkpoints = wholeScoreLoads.enumerated().map {
        (load: $0.element, score: Double($0.offset))
    } + upperCheckpoints

    static func load(bpm: Double, seconds: TimeInterval, profile: WorkoutHeartRateProfile) -> Double {
        let reserve = min(1, max(0, (bpm - Double(profile.restingBPM)) /
                                    Double(profile.maximumBPM + 3 - profile.restingBPM)))
        guard reserve > 0.30 else { return 0 }
        return 16 * seconds / (1 + exp((1 - reserve) / 0.15)) / 691_200
    }

    /// Strain is worked out from 0 to 21, which the sleep planner relies on, and shown from 0 to 10.
    static func outOfTen(_ score: Double) -> Double { score * 10 / 21 }

    static func text(_ score: Double) -> String {
        outOfTen(score).formatted(.number.precision(.fractionLength(1)))
    }

    static func score(load: Double) -> Double {
        guard load > 0 else { return 0 }
        guard let upperIndex = checkpoints.firstIndex(where: { $0.load > load }) else { return 21 }
        let lower = checkpoints[upperIndex - 1]
        let upper = checkpoints[upperIndex]
        let fraction = (load - lower.load) / (upper.load - lower.load)
        return lower.score + fraction * (upper.score - lower.score)
    }
}

final class WorkoutLog: ObservableObject {
    @Published private(set) var active: Workout?
    @Published private(set) var saved: [Workout] = []
    @Published private(set) var automaticWorkoutsEnabled: Bool
    @Published private(set) var dayStrain: [DayStrain] = []
    @Published private(set) var cycleStrain: [DayStrain] = []
    @Published private(set) var body: BodyProfile?
    @Published private(set) var dayEnergy: [DayEnergy] = []
    var displayedStrain: [DayStrain] { cycleStrain.isEmpty ? dayStrain : cycleStrain }
    #if os(iOS)
    @Published private(set) var phoneMotionEnabled = PhoneMotion.authorized
    private let phoneMotion = PhoneMotion()
    var canEnablePhoneMotion: Bool { PhoneMotion.available && !phoneMotionEnabled }
    #endif
    @Published private(set) var summary: WorkoutSummary?
    @Published private(set) var error: String?
    @Published private(set) var profile: WorkoutHeartRateProfile?
    @Published private(set) var gpsStatus: WorkoutGPSStatus = .off
    @Published private(set) var routeSaveProblem: String?

    private static let automaticKey = "detectWorkouts"
    private let activityQueue = DispatchQueue(label: "local.harvest.activity-review", qos: .utility)
    private var lastActivityReview: Date?
    private var lastStrainReview: Date?
    private var lastHistoryReview: Date?
    private var loadedBody = false
    private var needsAllEnergy = true
    private var presentingActivity = false
    private var reviewingActivity = false
    private static let restingKey = "rideRestingHeartRate"
    private static let maximumKey = "rideMaximumHeartRate"
    private let directory: URL?
    private let defaults: UserDefaults
    private var store: HeartHistory?
    private var recorder: WorkoutLocationRecorder?
    private var pendingFixes: [Int64: [WorkoutGPSFix]] = [:]
    private var droppedFixes = false

    init(directory: URL?, defaults: UserDefaults, recoveryProfile: RecoveryProfile?) {
        self.directory = directory
        self.defaults = defaults
        automaticWorkoutsEnabled = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        let manualProfile = WorkoutHeartRateProfile(restingBPM: defaults.integer(forKey: Self.restingKey),
                                                  maximumBPM: defaults.integer(forKey: Self.maximumKey))
        let archivedProfile: WorkoutHeartRateProfile? = recoveryProfile.flatMap { archive in
            guard let peak = archive.ridePeakHeartRate,
                  (25...120).contains(archive.restingHeartRateBaseline) else { return nil }
            return WorkoutHeartRateProfile(restingBPM: Int(archive.restingHeartRateBaseline.rounded()), maximumBPM: peak)
        }
        profile = manualProfile ?? archivedProfile
    }

    func saveProfile(_ profile: WorkoutHeartRateProfile) {
        defaults.set(profile.restingBPM, forKey: Self.restingKey)
        defaults.set(profile.maximumBPM, forKey: Self.maximumKey)
        self.profile = profile
        lastStrainReview = nil
        lastActivityReview = nil
        reviewActivity(presenting: true)
    }

    func saveBody(_ body: BodyProfile) {
        do {
            try storage().saveAppRecord(body, key: HeartHistory.bodyKey)
            self.body = body
            loadedBody = true
            needsAllEnergy = true
            lastStrainReview = nil
            error = nil
            reviewActivity(presenting: true)
        } catch {
            self.error = "Your body details couldn’t be saved. Try again."
        }
    }

    private func loadBody() {
        guard !loadedBody, let store = try? storage() else { return }
        do {
            body = try store.appRecord(BodyProfile.self, key: HeartHistory.bodyKey)
            loadedBody = true
        } catch { return }
    }

    func setAutomaticWorkouts(_ enabled: Bool) {
        automaticWorkoutsEnabled = enabled
        defaults.set(enabled, forKey: Self.automaticKey)
        lastActivityReview = nil
        if enabled { reviewActivity(presenting: true) }
    }

    #if os(iOS)
    func enablePhoneMotion() {
        phoneMotion.query(start: Date().addingTimeInterval(-3600), end: Date()) { [weak self] _ in
            guard let self else { return }
            self.phoneMotionEnabled = PhoneMotion.authorized
            if self.phoneMotionEnabled {
                self.lastActivityReview = nil
                self.reviewActivity(presenting: true)
            }
        }
    }

    #endif

    func reviewActivity(presenting: Bool, at now: Date = Date()) {
        presentingActivity = presenting
        loadBody()
        let today = Calendar.current.startOfDay(for: now)
        let updateStrain = presenting && now.timeIntervalSince(lastStrainReview ?? .distantPast) >= 60
        let detect = automaticWorkoutsEnabled &&
            now.timeIntervalSince(lastActivityReview ?? .distantPast) >= 480
        guard !reviewingActivity, updateStrain || detect else { return }
        reviewingActivity = true
        let profile = self.profile
        let earliest = lastActivityReview.map { $0.addingTimeInterval(-6 * 3600) } ??
            now.addingTimeInterval(-36 * 3600)
        let start = max(earliest, now.addingTimeInterval(-36 * 3600))
        let previousDays = dayStrain.filter { $0.day < today }
        let previousCycleStart = cycleStrain.first?.day
        let refreshHistory = lastStrainReview == nil || dayStrain.first?.day != today ||
            now.timeIntervalSince(lastHistoryReview ?? .distantPast) >= 3600
        // Older days are worked out once, then only the last two, as late strap history can still fill them.
        let energyDays = needsAllEnergy || dayEnergy.first.map { $0.day != today } ?? true ? 14 : (refreshHistory ? 2 : 1)
        let body = self.body
        #if os(iOS)
        if detect, PhoneMotion.authorized {
            phoneMotion.query(start: start, end: now) { [weak self] evidence in
                self?.runReview(.init(now: now, start: start, profile: profile, detect: detect,
                                      updateStrain: updateStrain, refreshHistory: refreshHistory,
                                      previousDays: previousDays, previousCycleStart: previousCycleStart,
                                      presenting: presenting, body: body, energyDays: energyDays), corroboration: evidence)
            }
            return
        }
        #endif
        runReview(.init(now: now, start: start, profile: profile, detect: detect, updateStrain: updateStrain,
                        refreshHistory: refreshHistory, previousDays: previousDays, previousCycleStart: previousCycleStart,
                        presenting: presenting, body: body, energyDays: energyDays),
                  corroboration: [])
    }

    private struct Review {
        let now: Date
        let start: Date
        let profile: WorkoutHeartRateProfile?
        let detect: Bool
        let updateStrain: Bool
        let refreshHistory: Bool
        let previousDays: [DayStrain]
        let previousCycleStart: Date?
        let presenting: Bool
        let body: BodyProfile?
        let energyDays: Int
    }

    private func runReview(_ review: Review, corroboration: [PhoneWorkoutEvidence]) {
        let directory = self.directory
        activityQueue.async { [weak self] in
            let result = Result {
                let store = try HeartHistory(directory: directory)
                let strain = review.updateStrain ? try store.dayStrain(
                    now: review.now, profile: review.profile, count: review.refreshHistory ? 14 : 1) : nil
                if review.detect, let profile = review.profile {
                    let interval = DateInterval(start: review.start, end: review.now)
                    let heart = try store.workoutHeartSamples(in: interval, merged: true)
                    // Without the activity model, or its motion, workouts come from heart rate alone.
                    let named = (try? StrapActivity.shared.map {
                        try $0.labels(archive: MotionArchive(directory: directory), heart: heart,
                                      restingBPM: profile.restingBPM, in: interval)
                    }) ?? nil
                    let workouts = ActivityDetection.detect(heart: heart,
                        motion: try store.motionReadings(in: interval), profile: profile, before: review.now,
                        corroboration: corroboration, strapReferences: try store.strapPickleballReferences(before: review.now),
                        named: named ?? [])
                    try store.saveDetectedWorkouts(workouts, profile: profile)
                }
                var cycles = review.updateStrain ? try store.cycleStrain(
                    now: review.now, profile: review.profile, count: review.refreshHistory ? 8 : 1) : nil
                let startedCycle = cycles?.first?.day != review.previousCycleStart
                if review.updateStrain, startedCycle, !review.refreshHistory, let existing = cycles, !existing.isEmpty {
                    cycles = try store.cycleStrain(now: review.now, profile: review.profile, count: 8)
                }
                // Strain and workouts are kept even when the calorie estimate fails.
                let energy = review.updateStrain ? review.body.flatMap { body in
                    try? store.dayEnergy(now: review.now, body: body, heartRate: review.profile, count: review.energyDays)
                } : nil
                return (strain, cycles, startedCycle, energy)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reviewingActivity = false
                if case let .success((strain, cycles, startedCycle, energy)) = result {
                    if review.detect { self.lastActivityReview = review.now }
                    if review.updateStrain, self.profile == review.profile, let strain {
                        let days = review.refreshHistory ? strain : strain + review.previousDays
                        if self.dayStrain != days { self.dayStrain = days }
                        if let cycles {
                            let rebuilt = review.refreshHistory || startedCycle || cycles.isEmpty ? cycles :
                                cycles + self.cycleStrain.filter { row in cycles.allSatisfy { $0.id != row.id } }
                            if self.cycleStrain != rebuilt { self.cycleStrain = rebuilt }
                        }
                        self.lastStrainReview = review.now
                        if review.refreshHistory { self.lastHistoryReview = review.now }
                    }
                    if let energy, self.profile == review.profile, self.body == review.body {
                        let renewed = Set(energy.map(\.day))
                        let days = review.energyDays >= 14 ? energy :
                            energy + self.dayEnergy.filter { !renewed.contains($0.day) }
                        if self.dayEnergy != days { self.dayEnergy = days }
                        self.needsAllEnergy = false
                    }
                    if (review.presenting || self.presentingActivity) && review.detect { self.refresh(at: review.now) }
                } else {
                    // Bound retries if storage is unavailable before first unlock.
                    if review.detect { self.lastActivityReview = review.now }
                    if review.updateStrain { self.lastStrainReview = review.now }
                }
            }
        }
    }

    func reviewDetectedWorkout(_ workout: Workout, as kind: WorkoutKind?, customTitle: String? = nil) {
        do {
            try storage().reviewDetectedWorkout(workout, as: kind, customTitle: customTitle)
            refresh()
        } catch {
            self.error = "Couldn’t update the detected workout. Try again."
        }
    }

    #if HARVEST_WORKOUT_IMPORT
    func labelUnclassifiedWorkout(id: Int64, in interval: DateInterval, as activity: WorkoutActivity) throws -> Bool {
        let store = try storage()
        guard let workout = try store.savedWorkouts().first(where: {
            $0.id == id && $0.start == interval.start && $0.end == interval.end
        }) else { return false }
        if !workout.isAutomatic { return workout.activity == activity }
        guard workout.activity.kind == .other, workout.activity.customTitle == "Unclassified workout" else { return false }
        try store.reviewDetectedWorkout(workout, as: activity.kind, customTitle: activity.customTitle)
        refresh()
        return true
    }
    #endif

    func refresh(at now: Date = Date()) {
        flushGPS()
        do {
            let store = try storage()
            let active = try store.activeWorkout()
            let saved = try store.savedWorkouts()
            let summary = try active.map { try workoutSummary($0, at: now) }
            if self.active != active { self.active = active }
            if self.saved != saved { self.saved = saved }
            if active != nil || self.summary != nil { self.summary = summary }
            if error != nil { error = nil }
        } catch {
            self.error = "Workout history is unavailable. The app will retry."
        }
    }

    func resumeWorkout() {
        refresh()
        reviewActivity(presenting: true)
        updateRecorder()
    }

    func allowWorkoutGPS() { updateRecorder(requestPermission: true) }

    func start(_ activity: WorkoutActivity, recordRoute: Bool = false, at now: Date = Date()) {
        guard active == nil else { return }
        do {
            try storage().startWorkout(activity, at: now, profile: profile, recordsRoute: recordRoute)
            refresh(at: now)
            updateRecorder(requestPermission: true)
        } catch {
            refresh(at: now)
            if active == nil { self.error = "The workout couldn’t start. Try again." }
        }
    }

    func end(at now: Date = Date()) {
        guard let active else { return }
        do {
            try storage().endWorkout(active, at: now)
            updateRecorder(for: nil, requestPermission: false)
            refresh(at: now)
        } catch {
            self.error = "The workout couldn’t be ended. Try again."
        }
    }

    func workoutSummary(_ workout: Workout, at now: Date = Date()) throws -> WorkoutSummary {
        let end = workout.start.addingTimeInterval(workout.duration(at: now))
        let store = try storage()
        let samples = try store.workoutHeartSamples(in: DateInterval(start: workout.start, end: end), merged: workout.end != nil)
        let route = workout.recordsRoute ? WorkoutRoute(fixes: try store.workoutGPS(for: workout, before: end),
                                                        kind: workout.activity.kind) : nil
        var summary = WorkoutSummary(samples: samples, profile: workout.heartRateProfile, end: end, route: route)
        loadBody()
        if let body, end > workout.start {
            summary.activeCalories = try? store.dayEnergy(
                in: DateInterval(start: workout.start, end: end), body: body, heartRate: profile ?? workout.heartRateProfile,
                workouts: [workout], nights: [], naps: []).workouts[workout.id]
        }
        return summary
    }

    func saveCompletedWorkout(_ activity: WorkoutActivity, in interval: DateInterval) throws {
        try storage().saveCompletedWorkout(activity, in: interval, profile: profile)
        refresh()
    }

    func flushGPS() {
        guard !pendingFixes.isEmpty else { return }
        do {
            let store = try storage()
            for (id, fixes) in pendingFixes {
                try store.saveWorkoutGPS(fixes, workoutID: id)
                pendingFixes.removeValue(forKey: id)
            }
            routeSaveProblem = droppedFixes ? "Some GPS points were lost while storage was unavailable." : nil
        } catch {
            routeSaveProblem = "GPS points are waiting to be saved."
        }
    }

    private func updateRecorder(requestPermission: Bool = false) {
        updateRecorder(for: active, requestPermission: requestPermission)
    }

    private func updateRecorder(for workout: Workout?, requestPermission: Bool) {
        guard let workout, workout.recordsRoute else {
            recorder?.setWorkout(nil)
            return
        }
        if recorder == nil {
            let recorder = WorkoutLocationRecorder()
            recorder.onFixes = { [weak self] id, fixes in self?.receiveGPS(fixes, workoutID: id) }
            recorder.onStatus = { [weak self] status in
                guard let self, self.gpsStatus != status else { return }
                self.gpsStatus = status
            }
            self.recorder = recorder
        }
        recorder?.setWorkout(workout, requestPermission: requestPermission)
    }

    private func receiveGPS(_ fixes: [WorkoutGPSFix], workoutID: Int64) {
        var waiting = pendingFixes.removeValue(forKey: workoutID) ?? []
        waiting.append(contentsOf: fixes)
        if waiting.count > 2_000 {
            waiting.removeFirst(waiting.count - 2_000)
            droppedFixes = true
        }
        pendingFixes[workoutID] = waiting
        flushGPS()
    }

    func strengthBook() throws -> StrengthBook {
        try storage().appRecord(StrengthBook.self, key: "strength") ?? StrengthBook()
    }

    func saveStrengthBook(_ book: StrengthBook) throws {
        try storage().saveAppRecord(book, key: "strength")
    }

    private func storage() throws -> HeartHistory {
        if let store { return store }
        let opened = try HeartHistory(directory: directory)
        store = opened
        return opened
    }
}
