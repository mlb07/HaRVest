#if os(iOS)
import Foundation
import HealthKit
import SwiftUI

final class AppleHealthSync: ObservableObject {
    @Published private(set) var status: String?
    @Published private(set) var enabled: Bool
    @Published private(set) var busy = false

    static var supported: Bool {
        Bundle.main.object(forInfoDictionaryKey: "HarvestHealthKit") as? String == "YES" && HKHealthStore.isHealthDataAvailable()
    }

    private let store = HKHealthStore()
    private let directory: URL?
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "local.harvest.apple-health", qos: .utility)
    private let sleep = HKCategoryType(.sleepAnalysis)
    private let heart = HKQuantityType(.heartRate)
    private let resting = HKQuantityType(.restingHeartRate)
    private let pulseUnit = HKUnit.count().unitDivided(by: .minute())
    private var lastAttempt: Date?

    init(directory: URL?, defaults: UserDefaults) {
        self.directory = directory
        self.defaults = defaults
        enabled = Self.supported && defaults.bool(forKey: "harvest.appleHealthSync")
    }

    func setEnabled(_ value: Bool) {
        guard Self.supported else { return }
        if !value {
            enabled = false
            defaults.set(false, forKey: "harvest.appleHealthSync")
            return
        }
        Task { @MainActor in
            do {
                try await store.requestAuthorization(toShare: [sleep, heart, resting, HKWorkoutType.workoutType()], read: [])
                let types: [HKSampleType] = [sleep, heart, resting, HKWorkoutType.workoutType()]
                enabled = types.contains { store.authorizationStatus(for: $0) == .sharingAuthorized }
                defaults.set(enabled, forKey: "harvest.appleHealthSync")
                if enabled { refresh(force: true) }
                else { status = "Apple Health access was declined." }
            } catch { status = "Apple Health access couldn’t open." }
        }
    }

    func refresh(force: Bool = false) {
        let now = Date()
        guard Self.supported, enabled, !busy,
              force || now.timeIntervalSince(lastAttempt ?? .distantPast) >= 3600 else { return }
        busy = true
        lastAttempt = now
        let cursor = defaults.object(forKey: "harvest.appleHealthPulseCursor") as? Date ?? now.addingTimeInterval(-86_400)
        let start = max(cursor, now.addingTimeInterval(-86_400))
        let directory = self.directory
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let history = try HeartHistory(directory: directory)
                let pulse = try history.workoutHeartSamples(in: .init(start: start, end: now), merged: true)
                let nights = try history.sleepNights().filter { now.timeIntervalSince($0.wake) <= 14 * 86_400 }
                let recovery = try history.recoveryNights().filter { now.timeIntervalSince($0.windowEnd) <= 14 * 86_400 }
                let workouts = try history.savedWorkouts().filter {
                    !$0.isAutomatic && ($0.end.map { now.timeIntervalSince($0) <= 14 * 86_400 } ?? false)
                }
                Task { @MainActor in
                    do {
                        let version = Int(now.timeIntervalSince1970)
                        let authorized = { (type: HKSampleType) in self.store.authorizationStatus(for: type) == .sharingAuthorized }
                        var samples: [HKSample] = []
                        if authorized(self.heart) {
                            samples += pulse.map { row in
                                HKQuantitySample(type: self.heart, quantity: .init(unit: self.pulseUnit, doubleValue: Double(row.bpm)),
                                    start: row.time, end: row.time, metadata: Self.metadata("pulse", row.time, version: 1))
                            }
                        }
                        if authorized(self.resting) {
                            samples += recovery.map { row in
                                HKQuantitySample(type: self.resting, quantity: .init(unit: self.pulseUnit, doubleValue: row.restingHeartRate),
                                    start: row.windowEnd, end: row.windowEnd, metadata: Self.metadata("resting", row.windowEnd, version: version))
                            }
                        }
                        let sleepAuthorized = authorized(self.sleep)
                        var sleepReceipts = self.defaults.dictionary(forKey: "harvest.appleHealthSleepIDs") as? [String: [String]] ?? [:]
                        var obsoleteSleepIDs: [String] = []
                        if sleepAuthorized {
                            for night in nights {
                                let key = String(Int(night.endOfWindow.timeIntervalSince1970))
                                let sleepRuns = night.minutesForRecovery == nil ? [] : night.detail?.phases ?? []
                                let known = sleepRuns.filter { [.asleep, .light, .deep, .rem].contains($0.phase) }
                                var ids: [String] = []
                                for run in known {
                                    let time = night.onset.addingTimeInterval(Double(run.offset * 60))
                                    let end = time.addingTimeInterval(Double(run.minutes * 60))
                                    let id = "harvest.sleep.\(key).\(run.offset)"
                                    ids.append(id)
                                    samples.append(HKCategorySample(type: self.sleep,
                                        value: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
                                        start: time, end: end, metadata: [HKMetadataKeySyncIdentifier: id,
                                                                         HKMetadataKeySyncVersion: version]))
                                }
                                obsoleteSleepIDs += (sleepReceipts[key] ?? []).filter { !ids.contains($0) }
                                sleepReceipts[key] = ids
                            }
                        }
                        if authorized(HKWorkoutType.workoutType()) {
                            samples += workouts.compactMap { workout -> HKWorkout? in
                                guard let end = workout.end, end > workout.start else { return nil }
                                return HKWorkout(activityType: Self.kind(workout.activity.kind), start: workout.start, end: end,
                                    workoutEvents: nil, totalEnergyBurned: nil, totalDistance: nil,
                                    metadata: Self.metadata("workout-\(workout.id)", workout.start, version: version))
                            }
                        }
                        defer { self.busy = false }
                        guard self.enabled else { return }
                        for offset in stride(from: 0, to: samples.count, by: 500) {
                            guard self.enabled else { return }
                            try await self.store.save(Array(samples[offset..<min(offset + 500, samples.count)]))
                        }
                        if sleepAuthorized, self.enabled {
                            if !obsoleteSleepIDs.isEmpty {
                                let predicate = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier,
                                                                             allowedValues: obsoleteSleepIDs)
                                _ = try await self.store.deleteObjects(of: self.sleep, predicate: predicate)
                            }
                            self.defaults.set(sleepReceipts, forKey: "harvest.appleHealthSleepIDs")
                        }
                        if authorized(self.heart) {
                            self.defaults.set(now, forKey: "harvest.appleHealthPulseCursor")
                        }
                        self.status = "Apple Health updated."
                    } catch {
                        self.busy = false
                        self.status = "Apple Health couldn’t finish syncing. HaRVest will try again."
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.busy = false
                    self?.status = "HaRVest couldn’t open readings for Apple Health."
                }
            }
        }
    }

    private static func metadata(_ kind: String, _ time: Date, version: Int) -> [String: Any] {
        [HKMetadataKeySyncIdentifier: "harvest.\(kind).\(Int(time.timeIntervalSince1970))", HKMetadataKeySyncVersion: version]
    }

    private static func kind(_ activity: WorkoutKind) -> HKWorkoutActivityType {
        switch activity {
        case .running: .running
        case .cycling: .cycling
        case .swimming: .swimming
        case .walking: .walking
        case .hiking: .hiking
        case .strength: .traditionalStrengthTraining
        case .rowing: .rowing
        case .yoga: .yoga
        case .pilates: .pilates
        case .hiit: .highIntensityIntervalTraining
        case .pickleball: .pickleball
        case .baseball: .baseball
        case .basketball: .basketball
        case .soccer: .soccer
        case .tennis: .tennis
        case .golf: .golf
        default: .other
        }
    }
}

struct AppleHealthScreen: View {
    @ObservedObject var health: AppleHealthSync

    var body: some View {
        List {
            if AppleHealthSync.supported {
                Section {
                    Toggle("Sync to Apple Health", isOn: Binding(get: { health.enabled }, set: health.setEnabled))
                    Button(health.busy ? "Syncing…" : "Sync now") { health.refresh(force: true) }
                        .disabled(!health.enabled || health.busy)
                    if let status = health.status { Text(status).foregroundStyle(.secondary) }
                } footer: {
                    Text("Shares permitted heart rate, resting pulse, supported sleep intervals, and confirmed workouts when HaRVest is open.")
                }
            } else {
                ContentUnavailableView("Apple Health capability unavailable", systemImage: "heart.text.clipboard",
                                       description: Text("This iPhone build requires a signing profile with HealthKit to sync."))
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Apple Health")
    }
}
#endif
