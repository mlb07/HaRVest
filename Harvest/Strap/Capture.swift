import Combine
import CoreBluetooth
import Foundation

struct NearbyStrap: Identifiable {
    let peripheral: CBPeripheral
    let name: String
    var id: UUID { peripheral.identifier }
}

struct DashboardHistory {
    let heart: [HeartBucket]
    let strain: DayStrain
    let sleep: NightSleep?
    let recovery: NightRecovery?
    let hrv: Double?
    let energy: DayEnergy?
}

struct StrapBatteryReading: Codable, Equatable {
    let percent: Int
    let checkedAt: Date

    func needsRefresh(at time: Date, foreground: Bool, onOpen: Bool = false) -> Bool {
        let age = time.timeIntervalSince(checkedAt)
        let interval: TimeInterval = onOpen ? 60 : (foreground ? 300 : 900)
        return age < 0 || age >= interval
    }
}

enum StrapReconnectAction: Equatable {
    case waitForSystem, requestConnection, retryLater, stop

    static func afterDrop(selected: Bool, paused: Bool, bluetoothOn: Bool, wasConnected: Bool,
                          systemIsReconnecting: Bool) -> Self {
        guard selected, !paused, bluetoothOn else { return .stop }
        if systemIsReconnecting { return .waitForSystem }
        return wasConnected ? .requestConnection : .retryLater
    }
}

final class Capture: NSObject, ObservableObject {
    @Published private(set) var status = "Starting Bluetooth"
    @Published private(set) var nearby: [NearbyStrap] = []
    @Published private(set) var scanning = false
    @Published private(set) var connected = false
    @Published private(set) var collecting = false
    @Published private(set) var paused: Bool
    /// Set while disconnecting or forgetting waits for the strap to turn motion off.
    @Published private(set) var leaving: LeaveRequest?
    @Published private(set) var pairedName: String?
    @Published private(set) var bpm: Int?
    @Published private(set) var batteryReading: StrapBatteryReading?
    @Published private(set) var refreshingBattery = false
    @Published private(set) var batteryMessage: String?
    #if targetEnvironment(simulator)
    private let simulatedStrap = ProcessInfo.processInfo.arguments.contains("--demo-strap")
    private let simulatedStrapID = UUID(uuidString: "381EF38A-2AED-4B9A-9121-51C69A88911E")!
    private var simulation: AnyCancellable?
    #else
    private let simulatedStrap = false
    #endif
    var battery: Int? { batteryReading?.percent }
    @Published private(set) var alarmMessage: String?
    @Published private(set) var alarmBusy = false
    @Published private(set) var requestedWristAlarm: Date?
    @Published private(set) var lastWristVibration: Date?
    private var queuedAlarmCommands: [(Command, [UInt8])] = []
    private var proposedWristAlarm: Date?
    private var alarmDeadline: DispatchWorkItem?
    @Published private(set) var lastReading: Date?
    @Published private(set) var days: [HeartDay] = []
    @Published private(set) var chart: [HeartBucket] = []
    @Published private(set) var historyError: String?
    @Published private(set) var backfillStatus: String?
    @Published private(set) var advanceStrapHistory: Bool
    @Published private(set) var recoveryNights: [NightRecovery] = []
    @Published private(set) var hrvNights: [NightHRV] = []
    @Published private(set) var recoveryCoverage: NightCoverage?
    @Published private(set) var latestRecoveryWindow: Date?
    @Published private(set) var recoveryError: Bool = false
    @Published private(set) var sleepNights: [NightSleep] = []
    @Published private(set) var skinTemperatures: [NightSkinTemperature] = []
    @Published private(set) var sleepNaps: [SleepNap] = []
    @Published private(set) var sleepNeedComparisons: [SleepNeedComparison] = []
    @Published private(set) var sleepNeedComparisonStatus = SleepNeedComparisonStatus.awaitingNight
    @Published private(set) var overnightCapture: OvernightCapture?
    @Published private(set) var wakeTargetMinute: Int
    @Published private(set) var sleepEditError: String?
    private var lastNapReview: Date?
    private var reviewingNaps = false
    @Published private(set) var strapEvents: [StrapConnectionEvent] = []
    @Published private(set) var vitals: VitalsSnapshot?
    @Published private(set) var recentSensorCoverage: RecentSensorCoverage?
    @Published private(set) var opticalSamplingEnabled: Bool
    private var lastVitalTokens: [VitalSignalKind: String] = [:]
    private var lastBreathingCheck: Date?
    @Published private(set) var motionRecording: MotionRecording?
    @Published private(set) var motionRecordings: [MotionRecording] = []
    @Published private(set) var motionMessage: String?
    @Published private(set) var motionArchiveBytes: Int64 = 0
    @Published private(set) var motionExport: URL?
    @Published private(set) var exportingMotion = false
    @Published private(set) var streamingMotion = false
    @Published private(set) var trainingExport: URL?
    @Published private(set) var exportingTraining = false
    @Published private(set) var trainingMessage: String?
    private var workoutCapture = WorkoutMotionCapture()
    private var steadyMotionStarted: Date?
    private var motionStoppedAt: Date?
    /// Nonstop motion makes room for the strap's stored readings once an hour.
    private var motionYieldsUntil: Date?
    private var motionArchive: MotionArchive?
    private lazy var stepCounter = StepCounter.installed()
    private var countingSteps = false
    var countsSteps: Bool { stepCounter != nil }
    private var lastFullMotionAt: Date?
    private var motionRequestedAt: Date?
    private var rawSampling = false
    private var motionStream = MotionStream()
    private var motionCommand = Command.rawMotion
    private var compactMotionSecond: CompactMotionSecond?
    private var compactMotionRetryAfter: Date?
    private var rawStartedAt: Date?
    private var rawBurstLimit: TimeInterval = 10
    private var rawMotionReadings = 0
    private var rearmHeartAfterMotion = false
    private var rawSampleDeadline: DispatchWorkItem?
    private var lastRawMinute: Int?
    private var lastMotionPacket: UInt64?
    private var activityFrames: [StrapMovement] = []
    private var lastActivityFrameAt: Date?
    private var vendorBattery: Int?
    private var vendorBatteryRequestedAt: Date?
    private var pendingBatteryRefresh = false
    private var batteryRefreshDeadline: DispatchWorkItem?
    private var heartSeconds: Set<Int> = []
    private var sleepCutoffMinute: Int { (wakeTargetMinute + 90) % 1440 }
    let recoveryProfile: RecoveryProfile?
    private var lastRecoveryCheck: Date?
    private var lastComparedHeartProfile: WorkoutHeartRateProfile?
    private var lastBackgroundNightCheck: Date?
    private var lastWakeCheck: Date?
    private var waitingForWake = false
    private var protectedDataUnavailable: Bool?
    private let nightReviewQueue = DispatchQueue(label: "local.straplog.night-review", qos: .utility)
    private var reviewingNight = false
    private var overnightHistoryRevision: UInt64 = 0
    private var reviewedHistoryRevision: UInt64 = 0
    private var scheduledNightReview: Date?
    private var nightReviewTimer: DispatchWorkItem?

    private static let service = uuid("0001")
    private static let command = uuid("0002")
    private static let responses = uuid("0003")
    private static let events = uuid("0004")
    private static let data = uuid("0005")
    private static let heartService = CBUUID(string: "180D")
    private static let heartRate = CBUUID(string: "2A37")
    private static let idKey = StoredData.pairedIDKey
    private static let nameKey = StoredData.pairedNameKey
    private static let pauseKey = "collectionPaused"
    private static let motionOnKey = "harvest.motionMayBeOn"
    private static let leavingKey = "harvest.leaving"
    private static let participantKey = "harvest.trainingParticipant"
    private static let opticalKey = "opticalSamplingEnabled"
    private static let advanceHistoryKey = "advanceStrapHistory"
    private static let compactMotionCleanupKey = "liveIMUCleanupPending"
    private static func batteryKey(_ id: UUID) -> String { "strapBattery.\(id.uuidString)" }

    private enum Command: UInt8 {
        case linkValid = 1, battery = 26, live = 3, rawMotion = 63, compactMotion = 106
        case historyRange = 34, historyRequest = 22, historyAdvance = 23, historyAbort = 20
        case alarmClock = 10, alarmSet = 66, alarmRead = 67, alarmTest = 68, alarmCancel = 69

        var belongsToAlarm: Bool {
            self == .alarmClock || self == .alarmSet || self == .alarmRead || self == .alarmTest || self == .alarmCancel
        }

        var belongsToBackfill: Bool {
            self == .historyRange || self == .historyRequest || self == .historyAdvance || self == .historyAbort
        }
    }

    private let defaults: UserDefaults
    private let storeDirectory: URL?
    private var history: HeartHistory?
    #if os(iOS)
    let lockScreenStatus = LockScreenStatus()
    private(set) lazy var appleHealth = AppleHealthSync(directory: storeDirectory, defaults: defaults)
    var lockScreenSnapshot: StrapStatusAttributes.ContentState {
        .init(battery: battery, batteryCheckedAt: batteryReading?.checkedAt,
              connected: connected, lastReading: lastReading, hrv: currentOvernightHRV,
              recoveryScore: recoveryNights.first { $0.windowEnd == latestRecoveryWindow }.map { Int($0.score.rounded()) },
              bpm: collecting ? bpm : nil)
    }
    #endif

    var currentOvernightHRV: Double? {
        hrvNights.first { $0.windowEnd == latestRecoveryWindow }?.milliseconds
    }

    private func refreshLockScreen() {
        #if os(iOS)
        lockScreenStatus.update(lockScreenSnapshot)
        #endif
    }

    private(set) lazy var backup = HarvestBackup(directory: storeDirectory, defaults: defaults)
    private(set) lazy var workoutLog = WorkoutLog(directory: storeDirectory, defaults: defaults,
                                            recoveryProfile: recoveryProfile)
    private var liveSamples = LiveSampleBuffer()
    private var presentationActive: Bool
    private var pairedID: UUID?
    private var candidateID: UUID?
    private var strap: CBPeripheral?
    private var writer: CBCharacteristic?
    private var subscriptions: [CBCharacteristic] = []
    private var subscribing: CBUUID?
    private var decoder = StrapFrames()
    private var eventDecoder = StrapFrames()
    private var responseDecoder = StrapFrames()
    private var backfill: StrapHistorySync?
    private var backfillMismatches = 0
    private var strapClock = StrapClock.Check()
    private var backfillStarted: Date?
    private var backfillProgress: Date?
    private var backfillImported = 0
    private var backfillMotion = 0
    private var backfillSchedule: DispatchWorkItem?
    private var nextBackfillAt: Date?
    private var backfillDeadline: DispatchWorkItem?
    private var pendingHistoryWrite: (command: Command, payload: [UInt8])?
    private var action: Command?
    private var sequence: UInt8 = 0
    private var collectionEnabled = false
    private var discoveringGATT = false
    private var closing = false
    private var closingReason: String?
    private var connectionDeadline: DispatchWorkItem?
    private var awaitingSystemReconnectSince: Date?
    private var retry: DispatchWorkItem?
    private var reconnectFailures = 0
    private var scanDeadline: DispatchWorkItem?
    private var refreshed: Date?
    private var readingRevision: UInt64 = 0
    private var linkMaintenance: DispatchWorkItem?
    private var lastLinkActivity: Date?
    private var lastVendorHeart: Date?
    private var lastLiveRequest: Date?
    private var lastFreshHeartAt: Date?
    private var lastNightCadenceCheck: Date?
    private var lastNightStreamRestart: Date?
    private var lastNightStreamReconnect: Date?
    private var recordedLink = false
    private var lastLostStrap: UUID?
    private var awaitingHeartAfterReconnect = false
    private var linkOpenedAt: Date?
    private var motionRetryAfter: Date?
    private var motionTimeouts = 0

    private lazy var central: CBCentralManager = {
        #if os(iOS)
        CBCentralManager(delegate: self, queue: .main,
                         options: [CBCentralManagerOptionRestoreIdentifierKey: "local.harvest.central"])
        #else
        CBCentralManager(delegate: self, queue: .main)
        #endif
    }()

    init(directory: URL? = nil, defaults: UserDefaults = .standard,
         recoveryProfile: RecoveryProfile? = RecoveryProfile.installed(), presentationActive: Bool = true) {
        StoredData.adoptEarlierSettings(defaults)
        self.recoveryProfile = recoveryProfile
        self.storeDirectory = directory
        self.defaults = defaults
        self.presentationActive = presentationActive
        let wake = defaults.object(forKey: "harvest.wakeTarget") as? Int
        wakeTargetMinute = wake.flatMap { (0..<1440).contains($0) ? $0 : nil } ??
            recoveryProfile?.wakeMinute ?? 420
        requestedWristAlarm = defaults.object(forKey: "harvest.lastWristAlarm") as? Date
        lastWristVibration = defaults.object(forKey: "harvest.wristVibration") as? Date
        paused = defaults.bool(forKey: Self.pauseKey)
        leaving = defaults.string(forKey: Self.leavingKey).flatMap(LeaveRequest.init)
        motionStream = MotionStream(mayBeOn: defaults.bool(forKey: Self.motionOnKey))
        opticalSamplingEnabled = defaults.object(forKey: Self.opticalKey) as? Bool ?? true
        pairedName = defaults.string(forKey: Self.nameKey)
        let storedID = defaults.string(forKey: Self.idKey).flatMap(UUID.init(uuidString:))
        pairedID = storedID
        batteryReading = storedID.flatMap { id in
            defaults.data(forKey: Self.batteryKey(id)).flatMap { try? JSONDecoder().decode(StrapBatteryReading.self, from: $0) }
        }
        advanceStrapHistory = storedID.map {
            defaults.string(forKey: Self.advanceHistoryKey) == $0.uuidString
        } ?? false
        super.init()
        resumeMotionRecording()
        #if targetEnvironment(simulator)
        if simulatedStrap { startSimulation() }
        #endif
        if !simulatedStrap { _ = central }
        if presentationActive { refreshHistory() }
    }

    var canScan: Bool { !simulatedStrap && central.state == .poweredOn && strap == nil && pairedID == nil }

    #if targetEnvironment(simulator)
    private func startSimulation() {
        let start = Date()
        pairedName = "Simulated strap"
        batteryReading = .init(percent: 52, checkedAt: start)
        if workoutLog.profile == nil, let profile = WorkoutHeartRateProfile(restingBPM: 55, maximumBPM: 187) {
            workoutLog.saveProfile(profile)
        }
        simulateDelivery(at: start, since: start)
        simulation = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] now in self?.simulateDelivery(at: now, since: start) }
    }

    private func simulateDelivery(at now: Date, since start: Date) {
        let elapsed = max(0, now.timeIntervalSince(start))
        let receiving = Int(elapsed) % 120 < 105
        if receiving != connected {
            connected = receiving
            let kind: StrapConnectionEvent.Kind = receiving ? (elapsed < 1 ? .connected : .reconnected) : .disconnected
            saveConnectionEvent(.init(strap: simulatedStrapID, time: now, kind: kind))
        }
        collecting = receiving
        status = receiving ? "Simulated strap · recording" : "Simulated strap · reconnecting"
        if receiving {
            let rate = Int((72 + 4 * sin(elapsed / 8) + 2 * sin(elapsed / 3)).rounded())
            bpm = rate
            lastReading = now
            let stamp = floor(now.timeIntervalSince1970)
            let beat = 60_000 / Double(rate)
            liveSamples.append(.heart(.init(bpm: rate, intervals: [beat], deviceTime: stamp),
                                      observed: Date(timeIntervalSince1970: stamp), deduplicate: true,
                                      background: !presentationActive, protectedDataUnavailable: false))
            flushLiveSamples()
            reviewHeartDelivery(at: now)
        } else {
            bpm = nil
        }
        refreshLockScreen()
    }
    #endif

    func scan() {
        guard canScan, !scanning else { return }
        nearby = central.retrieveConnectedPeripherals(withServices: [Self.service]).map {
            NearbyStrap(peripheral: $0, name: $0.name ?? "Strap")
        }
        scanning = true
        status = nearby.isEmpty ? "Looking for nearby straps" : "Select your strap"
        central.scanForPeripherals(withServices: [Self.service])
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.scanning else { return }
            self.stopScanning()
        }
        scanDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: deadline)
    }

    func stopScanning() {
        guard scanning else { return }
        endScan()
        status = nearby.isEmpty ? "No strap found. Bring it closer and try again." : "Select your strap"
    }

    func connect(_ candidate: NearbyStrap) {
        guard canScan else { return }
        endScan()
        candidateID = candidate.id
        track(candidate.peripheral, label: "Connecting to \(candidate.name)")
    }

    func pause() {
        guard !paused, pairedID != nil else { return }
        leave(.pause)
    }

    func resume() {
        guard paused || leaving != nil, pairedID != nil else { return }
        setLeaving(nil)
        setPaused(false)
        if strap == nil { reconnect() }
        else if collectionEnabled { status = "Connected · waiting for readings" }
    }

    func forget() { leave(.forget) }

    /// Motion can stay on after a dropped link. If it might be on, wait until the strap accepts "off".
    private func leave(_ request: LeaveRequest) {
        stopMotionRecording()
        guard motionMayBeOn else { return finishLeaving(request) }
        setLeaving(request)
        setPaused(false)    // A paused strap needs one more connection to turn motion off.
        endSteadyMotion()
        rawSampleDeadline?.cancel()
        flushCompactMotion()
        rawSampling = false
        bpm = nil
        collecting = false
        status = "Turning motion off. Keep the strap near this iPhone."
        if collectionEnabled, writer != nil { if action == nil { sendMotionOff() } }
        else if strap == nil { reconnect() }
    }

    /// Leaves without an answer from the strap. The next connection still turns motion off first.
    func leaveWithoutStrap() {
        guard let leaving else { return }
        finishLeaving(leaving)
    }

    private var motionMayBeOn: Bool { motionStream.mayBeOn || defaults.bool(forKey: Self.compactMotionCleanupKey) }

    private func sendMotionOff() {
        send(defaults.bool(forKey: Self.compactMotionCleanupKey) ? .compactMotion : .rawMotion)
    }

    private func setLeaving(_ request: LeaveRequest?) {
        leaving = request
        defaults.set(request?.rawValue, forKey: Self.leavingKey)
    }

    private func finishLeaving(_ request: LeaveRequest) {
        setLeaving(nil)
        switch request {
        case .pause:
            setPaused(true)
            endScan()
            close(reason: motionMayBeOn ? "Strap disconnected. Motion may still be on until HaRVest connects again."
                : "Strap disconnected. Motion is off.")
        case .forget:
            setPaused(false)
            StoredData.forgetPairedStrap(defaults)
            advanceStrapHistory = false
            defaults.removeObject(forKey: Self.advanceHistoryKey)
            pairedID = nil
            batteryReading = nil
            candidateID = nil
            pairedName = nil
            reconnectFailures = 0
            nearby = []
            endScan()
            close(reason: motionMayBeOn ? "Strap forgotten. Motion may still be on until HaRVest connects again."
                : "Done. Motion is off and the strap is forgotten.")
        }
    }

    /// Someone swiped the app away. Nothing can run afterward, so ask for motion off now.
    func prepareToExit() {
        flushLiveSamples()
        guard motionMayBeOn, writer != nil, strap?.state == .connected else { return }
        rawSampling = false
        action = nil
        sendMotionOff()
    }

    func setOpticalSampling(_ enabled: Bool) {
        opticalSamplingEnabled = enabled
        defaults.set(enabled, forKey: Self.opticalKey)
        updateMotionSampling(at: Date())
    }

    func setAdvanceStrapHistory(_ enabled: Bool) {
        guard let pairedID else { return }
        advanceStrapHistory = enabled
        if enabled { defaults.set(pairedID.uuidString, forKey: Self.advanceHistoryKey) }
        else { defaults.removeObject(forKey: Self.advanceHistoryKey) }
        if !enabled && backfill != nil {
            stopBackfill("Full backfill is off")
        } else if enabled {
            scheduleBackfill(after: 1)
        }
    }

    func setPresentationActive(_ active: Bool) {
        let wasActive = presentationActive
        presentationActive = active
        if active {
            if !wasActive { overnightHistoryRevision &+= 1 }
            flushLiveSamples()
            refreshHistory()
            if batteryReading?.needsRefresh(at: Date(), foreground: true, onOpen: true) ?? true {
                requestBatteryIfIdle(at: Date())
            }
            workoutLog.reviewActivity(presenting: true)
            backup.refresh()
            #if os(iOS)
            appleHealth.refresh()
            #endif
            refreshLockScreen()
            if !wasActive && !simulatedStrap {
                if let strap, awaitingSystemReconnectSince != nil {
                    resumePendingReconnect(to: strap, scheduleCheck: true)
                } else if strap == nil { reconnect() }
            }
        } else {
            nightReviewTimer?.cancel()
            scheduledNightReview = nil
        }
    }

    func flushLiveSamples() {
        guard !liveSamples.pending.isEmpty else { return }
        do {
            if history == nil { history = try HeartHistory(directory: storeDirectory) }
            if let history {
                let changesCompletedNight = (lastRecoveryCheck ?? latestRecoveryWindow).map { end in
                    let start = end.addingTimeInterval(-RecoveryMath.nightLength)
                    return liveSamples.pending.contains { start <= $0.observed && $0.observed < end }
                } ?? false
                try liveSamples.flush(to: history)
                if changesCompletedNight { overnightHistoryRevision &+= 1 }
            }
            if liveSamples.dropped > 0 {
                historyError = "Some live readings were missed while storage was unavailable."
            }
        } catch {
            historyError = "Live readings are waiting to be saved."
        }
    }

    func setProtectedDataUnavailable(_ unavailable: Bool) {
        protectedDataUnavailable = unavailable
    }

    func journalBook() throws -> JournalBook {
        if history == nil { history = try HeartHistory(directory: storeDirectory) }
        return try history?.appRecord(JournalBook.self, key: "journal") ?? JournalBook()
    }

    func saveJournal(_ book: JournalBook) throws {
        if history == nil { history = try HeartHistory(directory: storeDirectory) }
        try history?.saveAppRecord(book, key: "journal")
    }

    func refreshHistory() {
        guard presentationActive else { return }
        do {
            if history == nil { history = try HeartHistory(directory: storeDirectory) }
            let now = Date()
            days = try history?.days(now: now) ?? []
            chart = try history?.buckets(from: now.addingTimeInterval(-3600),
                                        to: now.addingTimeInterval(0.01), seconds: 60) ?? []
            vitals = try history?.vitalsSnapshot()
            recentSensorCoverage = try history?.recentSensorCoverage(at: now)
            refreshStrapEvents()
            if liveSamples.dropped == 0 && liveSamples.pending.isEmpty { historyError = nil }
            refreshed = now
            refreshRecovery(now: now)
            reviewNaps(at: now)
        } catch {
            historyError = "History could not be opened. It will retry when the app can access it."
        }
    }

    func heartHistory(in window: DateInterval, bucketSeconds: Int) async throws -> [HeartBucket] {
        let directory = storeDirectory
        return try await Task.detached(priority: .userInitiated) {
            try HeartHistory(directory: directory).buckets(from: window.start, to: window.end, seconds: bucketSeconds)
        }.value
    }

    func heartReading(near time: Date, in window: DateInterval) throws -> WorkoutHeartSample? {
        if history == nil { history = try HeartHistory(directory: storeDirectory) }
        return try history?.heartReading(near: time, in: window)
    }

    func heartReading(inMinute minute: Date, in window: DateInterval) throws -> WorkoutHeartSample? {
        if history == nil { history = try HeartHistory(directory: storeDirectory) }
        return try history?.heartReading(inMinute: minute, in: window)
    }

    func dashboardHistory(in day: DateInterval, profile: WorkoutHeartRateProfile?,
                          body: BodyProfile?) async throws -> DashboardHistory {
        let directory = storeDirectory
        return try await Task.detached(priority: .userInitiated) {
            let store = try HeartHistory(directory: directory)
            let heart = try store.buckets(from: day.start, to: day.end, seconds: 900)
            func belongsToDay(_ date: Date) -> Bool { day.start <= date && date < day.end }
            let sleep = try store.sleepNights().first { belongsToDay($0.endOfWindow) }
            let recovery = try store.recoveryNights().first { belongsToDay($0.windowEnd) }
            let hrv = try store.hrvNights().first { belongsToDay($0.windowEnd) }?.milliseconds
            let energy = try body.map {
                try store.dayEnergy(in: day, body: $0, heartRate: profile, workouts: try store.savedWorkouts(),
                                    nights: try store.sleepNights(), naps: try store.naps())
            }.flatMap { $0.measuredMinutes > 0 ? $0 : nil }
            return DashboardHistory(heart: heart, strain: try store.dayStrain(in: day, profile: profile),
                                    sleep: sleep, recovery: recovery, hrv: hrv, energy: energy)
        }.value
    }

    /// Signals from one night that stand out from the wearer's last four weeks.
    func unusualSignals(on windowEnd: Date) -> [NightSignals] {
        NightSignals.unusual(on: windowEnd, nights: [
            .skinTemperature: skinTemperatures.filter { $0.strap == skinTemperatures.first { $0.windowEnd == windowEnd }?.strap }
                .map { ($0.windowEnd, $0.celsius) },
            .restingPulse: recoveryNights.map { ($0.windowEnd, $0.restingHeartRate) },
            .breathing: sleepNights.compactMap { night in night.detail?.breathingRate.map { (night.endOfWindow, $0) } },
            .heartRateVariability: hrvNights.map { ($0.windowEnd, $0.milliseconds) },
        ])
    }

    func latestLiveHRV(now: Date = Date()) throws -> RecentHRV? {
        if history == nil { history = try HeartHistory(directory: storeDirectory) }
        let end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 300) * 300)
        let range = DateInterval(start: end.addingTimeInterval(-1_800), end: end)
        guard let history else { return nil }
        return RecoveryMath.latestHRV(try history.overnightReadings(in: range, liveOnly: true), in: range)
    }

    private func refreshRecovery(now: Date, allowBackground: Bool = false) {
        let foreground = presentationActive
        guard foreground || allowBackground else { return }
        let calendar = Calendar.current
        let wakeMinute = sleepCutoffMinute
        guard let completed = RecoveryMath.overnightWindow(now: now, wakeMinute: wakeMinute,
                                                           calendar: calendar) else { return }
        let morning = RecoveryMath.earlyWakeWindow(now: now, wakeMinute: wakeMinute, calendar: calendar) != nil
        let canCheckWake = morning || waitingForWake
        if foreground { scheduleNightReview(after: now, calendar: calendar, wakeMinute: wakeMinute) }
        let heartProfile = workoutLog.profile
        let reviewCompleted = lastRecoveryCheck != completed.end ||
            reviewedHistoryRevision != overnightHistoryRevision || lastComparedHeartProfile != heartProfile
        let checkWake = canCheckWake &&
            (reviewCompleted || now.timeIntervalSince(lastWakeCheck ?? .distantPast) >= 120)
        guard !reviewingNight, reviewCompleted || checkWake else { return }

        reviewingNight = true
        if checkWake { lastWakeCheck = now }
        let revision = overnightHistoryRevision
        let profile = recoveryProfile
        let directory = storeDirectory
        let paired = pairedID
        nightReviewQueue.async { [weak self] in
            let result = Result {
                let store = try HeartHistory(directory: directory)
                let review = try OvernightReview.rebuild(in: store, now: now, wakeMinute: wakeMinute,
                                                         profile: profile, calendar: calendar,
                                                         lookbackDays: reviewCompleted ? (foreground ? 14 : 1) : 0,
                                                         checkWake: checkWake)
                let naps = try store.naps()
                let hasResult = reviewCompleted || review.latestCoverage != nil
                let latest = review.latestWindow ?? completed
                let comparison = hasResult ? Result {
                    try SleepNeedComparisonReview.rebuild(in: store, sleep: review.sleep, naps: naps,
                        latest: latest.end, lookbackDays: reviewCompleted && foreground ? 14 : 1,
                        profile: profile, heartProfile: heartProfile, calendar: calendar)
                } : nil
                let capture: OvernightCapture?
                if hasResult {
                    let end = min(latest.end, now)
                    capture = try store.overnightCapture(in: .init(start: latest.start, end: end), pairedStrap: paired)
                } else {
                    capture = nil
                }
                // Stored records can arrive hours later, so this is worked out again at each review.
                let skin = try store.skinTemperatures(for: review.sleep)
                return (review, latest.end, capture, naps, comparison, skin)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reviewingNight = false
                switch result {
                case let .success((review, windowEnd, audit, naps, comparison, skin)):
                    let changedWindow = self.latestRecoveryWindow != windowEnd
                    self.latestRecoveryWindow = windowEnd
                    self.sleepNights = review.sleep
                    self.sleepNaps = naps
                    self.skinTemperatures = skin
                    self.recoveryNights = review.recovery
                    self.hrvNights = review.hrv
                    self.refreshLockScreen()
                    switch comparison {
                    case .success(let result)?:
                        self.sleepNeedComparisons = result.comparisons
                        self.sleepNeedComparisonStatus = result.latestStatus
                    case .failure?:
                        self.sleepNeedComparisonStatus = .unavailable
                    case nil:
                        if changedWindow { self.sleepNeedComparisonStatus = .awaitingNight }
                    }
                    self.lastComparedHeartProfile = heartProfile
                    if changedWindow || review.latestCoverage != nil || reviewCompleted {
                        self.recoveryCoverage = review.latestCoverage
                        self.overnightCapture = audit
                    }
                    self.reviewedHistoryRevision = revision
                    self.lastRecoveryCheck = completed.end
                    if reviewCompleted || checkWake { self.waitingForWake = review.waitingForWake }
                    self.recoveryError = false
                    if case .failure? = comparison {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                            self?.requestSleepNeedReview()
                        }
                    }
                    // Data may have arrived while the store was being reviewed.
                    if self.presentationActive { self.refreshRecovery(now: Date()) }
                case .failure:
                    self.recoveryError = true
                    if self.presentationActive {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                            self?.refreshRecovery(now: Date())
                        }
                    }
                }
            }
        }
    }

    private func requestSleepNeedReview() {
        overnightHistoryRevision &+= 1
        refreshRecovery(now: Date())
    }

    func setWakeTarget(_ time: Date) {
        let components = Calendar.current.dateComponents([.hour, .minute], from: time)
        guard let hour = components.hour, let minute = components.minute else { return }
        let target = hour * 60 + minute
        guard wakeTargetMinute != target else { return }
        wakeTargetMinute = target
        defaults.set(target, forKey: "harvest.wakeTarget")
        overnightHistoryRevision &+= 1
        refreshRecovery(now: Date())
    }

    func editSleep(_ night: NightSleep, start: Date?, end: Date?) {
        do {
            if history == nil { history = try HeartHistory(directory: storeDirectory) }
            let interval: DateInterval?
            if let start, let end, start < end {
                let lastEditable = min(Date(), night.endOfWindow.addingTimeInterval(RecoveryMath.lateWakeLimit))
                guard start >= night.endOfWindow.addingTimeInterval(-RecoveryMath.nightLength),
                      end <= lastEditable, end.timeIntervalSince(start) >= 60 * 60 else { return }
                interval = .init(start: start, end: end)
            } else {
                interval = nil
            }
            try history?.saveSleepEdit(windowEnd: night.endOfWindow, interval: interval)
            sleepEditError = nil
            overnightHistoryRevision &+= 1
            refreshRecovery(now: Date())
        } catch {
            sleepEditError = "Couldn’t change the sleep window. Try again."
        }
    }

    func saveManualNap(start: Date, end: Date) {
        let minutes = Int(end.timeIntervalSince(start) / 60)
        guard end <= Date(), (5...150).contains(minutes) else { return }
        editNaps { try $0.saveNap(.init(start: start, end: end, asleepMinutes: minutes, isManual: true)) }
    }

    func dismissNap(_ nap: SleepNap) {
        editNaps { try $0.dismissNap(nap) }
    }

    private func editNaps(_ update: (HeartHistory) throws -> Void) {
        do {
            if history == nil { history = try HeartHistory(directory: storeDirectory) }
            if let history {
                try update(history)
                let updated = try history.naps()
                if sleepNaps != updated {
                    sleepNaps = updated
                    requestSleepNeedReview()
                }
                sleepEditError = nil
            }
        } catch {
            sleepEditError = "Couldn’t save that nap change. Try again."
        }
    }

    private func reviewNaps(at now: Date) {
        guard !reviewingNaps, now.timeIntervalSince(lastNapReview ?? .distantPast) >= 300 else { return }
        let directory = storeDirectory
        let resting = recoveryProfile?.restingHeartRateBaseline ?? workoutLog.profile.map { Double($0.restingBPM) }
        let range = DateInterval(start: now.addingTimeInterval(-24 * 3600), end: now)
        reviewingNaps = true
        lastNapReview = now
        nightReviewQueue.async { [weak self] in
            let result = Result {
                let store = try HeartHistory(directory: directory)
                let heart = try store.overnightReadings(in: range)
                let motion = try store.motionReadings(in: range)
                let naps = SleepInsights.naps(in: range, heart: heart, motion: motion,
                                              excluding: try store.sleepNights(), resting: resting)
                for nap in naps { try store.saveNap(nap) }
                return try store.naps()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reviewingNaps = false
                if case let .success(naps) = result, self.sleepNaps != naps {
                    self.sleepNaps = naps
                    self.requestSleepNeedReview()
                }
            }
        }
    }

    private func scheduleNightReview(after now: Date, calendar: Calendar, wakeMinute: Int) {
        let cutoff = DateComponents(hour: wakeMinute / 60, minute: wakeMinute % 60, second: 0)
        guard let next = calendar.nextDate(after: now, matching: cutoff, matchingPolicy: .nextTime),
              next != scheduledNightReview else { return }
        nightReviewTimer?.cancel()
        scheduledNightReview = next
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scheduledNightReview = nil
            self.refreshHistory()
        }
        nightReviewTimer = timer
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + next.timeIntervalSince(now) + 1, execute: timer)
    }

    private func isOvernight(_ time: Date) -> Bool {
        let night = RecoveryMath.overnightWindow(
            now: time.addingTimeInterval(RecoveryMath.nightLength), wakeMinute: sleepCutoffMinute
        )
        return night.map { time >= $0.start && time < $0.end } ?? false
    }

    private func openMotionArchive() throws -> MotionArchive {
        if let motionArchive { return motionArchive }
        let archive = try MotionArchive(directory: storeDirectory)
        motionArchive = archive
        return archive
    }

    private func resumeMotionRecording() {
        // Leave the file alone until there is something in it.
        guard defaults.bool(forKey: "harvest.motionRecordingOpen") else { return }
        motionRecording = try? openMotionArchive().resumable(at: Date())
        if motionRecording == nil { defaults.removeObject(forKey: "harvest.motionRecordingOpen") }
    }

    func startMotionRecording(_ kind: MotionRecordingKind, wrist: String) {
        guard motionRecording == nil, connected else { return }
        do {
            motionRecording = try openMotionArchive().begin(kind, wrist: wrist, at: Date())
            defaults.set(true, forKey: "harvest.motionRecordingOpen")
            motionMessage = nil
            lastFullMotionAt = nil
            motionRequestedAt = nil
            updateMotionSampling(at: Date())
        } catch { motionMessage = "The recording couldn’t be started." }
    }

    func stopMotionRecording() { finishMotionRecording(nil) }

    private func finishMotionRecording(_ message: String?) {
        guard let recording = motionRecording else { return }
        do { try openMotionArchive().end(recording.id, at: Date()) }
        catch {
            motionMessage = "The recording couldn’t be closed. Try again."
            return
        }
        motionRecording = nil
        defaults.removeObject(forKey: "harvest.motionRecordingOpen")
        motionMessage = message
        refreshMotionRecordings()
        // The normal sampling rules now see an overlong burst and end it.
        updateMotionSampling(at: Date())
    }

    func setCountedSteps(_ steps: Int?, for id: Int64) {
        do { try openMotionArchive().setCountedSteps(steps.flatMap { $0 >= 0 ? $0 : nil }, for: id) }
        catch { motionMessage = "The step count couldn’t be saved." }
        refreshMotionRecordings()
    }

    func refreshMotionRecordings() {
        guard let archive = try? openMotionArchive() else { return }
        motionRecordings = ((try? archive.recordings()) ?? []).filter { $0.ended != nil }
        motionArchiveBytes = archive.bytes
        motionExport = nil
        countRecordedSteps()
    }

    /// Counts finished recordings one at a time, away from the main thread.
    private func countRecordedSteps() {
        guard !countingSteps, let archive = motionArchive, let counter = stepCounter,
              let recording = motionRecordings.first(where: { $0.estimator != counter.name }) else { return }
        countingSteps = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let saved = (try? archive.setEstimate(counter.count(archive.frames(in: recording)), by: counter.name,
                                                  for: recording.id)) != nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.countingSteps = false
                self.motionRecordings = ((try? archive.recordings()) ?? []).filter { $0.ended != nil }
                // After a failed save, wait for the next refresh instead of trying again at once.
                if saved { self.countRecordedSteps() }
            }
        }
    }

    func exportMotion() {
        guard !exportingMotion, let archive = try? openMotionArchive() else { return }
        exportingMotion = true
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("HaRVest Motion.sqlite")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let saved = (try? archive.export(to: destination)) != nil
            DispatchQueue.main.async {
                self?.exportingMotion = false
                self?.motionExport = saved ? destination : nil
                if !saved { self?.motionMessage = "The motion file couldn’t be prepared." }
            }
        }
    }

    /// A random code that stays the same, so every export from this phone is one person.
    private var trainingParticipant: String {
        if let code = defaults.string(forKey: Self.participantKey) { return code }
        let code = "harvest" + UUID().uuidString.prefix(6).lowercased()
        defaults.set(code, forKey: Self.participantKey)
        return code
    }

    func exportTrainingData() {
        guard !exportingTraining, let archive = try? openMotionArchive() else { return }
        exportingTraining = true
        trainingMessage = nil
        let directory = storeDirectory, participant = trainingParticipant, wear = WearSettings(defaults)
        let resting = workoutLog.profile?.restingBPM ??
            recoveryProfile.map { Int($0.restingHeartRateBaseline.rounded()) } ?? 60
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HaRVest Training Data", isDirectory: true)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var message: String?
            var file: URL?
            do {
                let summary = try TrainingExport.build(heart: HeartHistory(directory: directory), archive: archive,
                                                       into: folder, participant: participant, restingBPM: resting, wear: wear)
                if summary.days == 0 {
                    message = "Nothing to export yet. Log or confirm a workout while wearing the strap first."
                } else {
                    file = try Self.zipped(folder)
                    message = "\(summary.days) \(summary.days == 1 ? "day" : "days") with \(summary.labels) labelled \(summary.labels == 1 ? "stretch" : "stretches")."
                }
            } catch { message = "The training data couldn’t be prepared. Check the iPhone’s free space." }
            DispatchQueue.main.async {
                self?.exportingTraining = false
                self?.trainingExport = file
                self?.trainingMessage = message
            }
        }
    }

    /// iOS zips a folder when it is read for uploading.
    private static func zipped(_ folder: URL) throws -> URL {
        let destination = folder.deletingLastPathComponent().appendingPathComponent("HaRVest Training Data.zip")
        var failure: Error?
        var coordinated: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinated) { zip in
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: zip, to: destination)
            } catch { failure = error }
        }
        if let error = coordinated ?? failure { throw error }
        return destination
    }

    private func archiveMotion(_ frame: [UInt8], received: Date) {
        guard acceptsLiveSamples, let strap else { return }
        do {
            let isNew = try openMotionArchive().save(frame, strap: strap.identifier, received: received)
            if isNew, frame[4] == 0x2b, motionRecording != nil || steadyMotionStarted != nil {
                lastFullMotionAt = received
                motionRecording?.packets += 1
            }
        } catch { motionMessage = "Some raw motion couldn’t be saved. Check the iPhone’s free space." }
    }

    /// A labelled recording, a workout or a moving wrist replaces the short checks with a nonstop stream.
    private func continueStream(since started: Date, at now: Date, finish: (String) -> Void) {
        let ready = (linkOpenedAt.map { now.timeIntervalSince($0) >= 20 } ?? false) &&
            (motionRetryAfter.map { now >= $0 } ?? true)
        let step = MotionRecordingControl.next(
            elapsed: now.timeIntervalSince(started), battery: battery, linkReady: ready,
            streaming: rawSampling, compact: motionCommand == .compactMotion,
            sinceRequest: now.timeIntervalSince(motionRequestedAt ?? .distantPast),
            sincePacket: now.timeIntervalSince(lastFullMotionAt ?? .distantPast)
        )
        switch step {
        case .finish(let message):
            finish(message)
        case .stopCompact:
            flushCompactMotion()
            rawSampling = false
            send(.compactMotion)
        case .start, .restart:
            if step == .start {
                rawStartedAt = now
                rawMotionReadings = 0
            }
            motionCommand = .rawMotion
            rawSampling = true
            lastRawMinute = Int(now.timeIntervalSince1970 / 60)
            motionRequestedAt = now
            rawSampleDeadline?.cancel()
            send(.rawMotion, payload: [1])
        case .wait, .keep:
            break
        }
    }

    private func endSteadyMotion() {
        steadyMotionStarted = nil
        streamingMotion = false
    }

    private func updateMotionSampling(at now: Date) {
        guard collectionEnabled, !closing, leaving == nil, action == nil, backfill == nil,
              pendingHistoryWrite == nil else { return }
        guard InstallExpiry.motionAllowed(expires: InstallExpiry.installed, at: now) else {
            // An app that is about to stop opening couldn't turn motion off later.
            finishMotionRecording("Recording stopped because this copy of HaRVest is about to expire.")
            endSteadyMotion()
            rawSampleDeadline?.cancel()
            flushCompactMotion()
            rawSampling = false
            if motionMayBeOn { sendMotionOff() }
            return
        }
        if let motionRecording {
            continueStream(since: motionRecording.started, at: now) { [weak self] in self?.finishMotionRecording($0) }
            return
        }
        let resting = workoutLog.profile?.restingBPM ??
            recoveryProfile.map { Int($0.restingHeartRateBaseline.rounded()) } ?? 60
        workoutCapture.note(bpm: bpm, restingBPM: resting, at: now)
        let night = isOvernight(now)
        let yielding = motionYieldsUntil.map { now < $0 } ?? false
        if !yielding, workoutCapture.wanted(daytime: !night, workoutActive: workoutLog.active != nil, battery: battery, at: now) {
            if steadyMotionStarted == nil {
                steadyMotionStarted = now
                streamingMotion = true
                lastFullMotionAt = nil
                // A check that found movement simply keeps going.
                motionRequestedAt = rawSampling && motionCommand == .rawMotion ? now : nil
            }
            // Only a labelled recording has a time limit.
            continueStream(since: now, at: now) { [weak self] _ in self?.endSteadyMotion() }
            if steadyMotionStarted != nil { return }
        } else if steadyMotionStarted != nil {
            // The normal rules below then see an overlong burst and end it.
            endSteadyMotion()
        }
        let minute = Int(now.timeIntervalSince1970 / 60)
        let sleepBurst = night
        let opticalBurst = opticalSamplingEnabled && minute.isMultiple(of: 5)
        let exertion = workoutLog.automaticWorkoutsEnabled && (bpm ?? 0) >= resting + 27
        // Keep overnight collection first. Daytime uses short resting probes
        // for naps and looks more often only once pulse suggests exertion.
        let checking = !night && (battery.map { $0 > WorkoutMotionCapture.lowBattery } ?? true)
        // Counted from the last start as well, so a rejected check isn't repeated straight away.
        let checkDue = [motionStoppedAt, rawStartedAt].compactMap { $0 }
            .allSatisfy { now.timeIntervalSince($0) >= WorkoutMotionCapture.checkEvery }
        let daytimeBurst = !night && (checking || exertion || minute.isMultiple(of: 3))
        let recentCoverage = heartSeconds.filter { $0 / 60 == minute - 1 }.count
        let canBoost = night && (vendorBattery ?? 0) >= 30 && motionTimeouts == 0
        let sparseMotion = sleepBurst && lastRawMinute == minute - 1 && rawMotionReadings < 4
        let boost = canBoost && (recentCoverage < 20 || sparseMotion)
        let linkSettled = linkOpenedAt.map { now.timeIntervalSince($0) >= 20 } ?? false
        let outOfCooldown = motionRetryAfter.map { now >= $0 } ?? true
        let allowed = !yielding && (sleepBurst || opticalBurst || boost || daytimeBurst) && linkSettled && outOfCooldown &&
            (battery.map { $0 > 15 } ?? true)
        if rawSampling {
            let duration = now.timeIntervalSince(rawStartedAt ?? .distantPast)
            let currentCoverage = heartSeconds.filter { $0 / 60 == minute }.count
            let enough = currentCoverage >= 22 && rawMotionReadings >= 6
            let limit = canBoost ? rawBurstLimit : min(rawBurstLimit, 6)
            if !allowed || duration >= limit || (duration >= 4 && enough) ||
                (checking && rawMotionReadings >= WorkoutMotionCapture.checkReadings) {
                flushCompactMotion()
                flushLiveSamples()
                if motionCommand == .compactMotion && rawMotionReadings == 0 {
                    compactMotionRetryAfter = now.addingTimeInterval(900)
                }
                rawSampling = false
                motionStoppedAt = now
                rawSampleDeadline?.cancel()
                rearmHeartAfterMotion = motionCommand == .rawMotion &&
                    (lastVendorHeart.map { now.timeIntervalSince($0) >= 4 } ?? true)
                send(motionCommand)
            }
        } else if allowed && (checking ? checkDue :
                              lastRawMinute != minute && now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60) < 40) {
            let useCompact = !night && !checking && exertion && (compactMotionRetryAfter.map { now >= $0 } ?? true)
            motionCommand = useCompact ? .compactMotion : .rawMotion
            rawSampling = true
            rawStartedAt = now
            rawBurstLimit = boost ? 8 : (!night && exertion && !useCompact ? 3 : 6)
            rawMotionReadings = 0
            lastRawMinute = minute
            if useCompact { defaults.set(true, forKey: Self.compactMotionCleanupKey) }
            send(motionCommand, payload: [1])
            rawSampleDeadline?.cancel()
            let deadline = DispatchWorkItem { [weak self] in self?.updateMotionSampling(at: Date()) }
            rawSampleDeadline = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + rawBurstLimit + 1, execute: deadline)
        }
    }

    private func saveMotion(_ frame: [UInt8]) {
        guard acceptsLiveSamples, (rawSampling && motionCommand == .rawMotion) || !collectionEnabled,
              let movement = StrapMovement(frame: frame) else { return }
        let received = Date()
        let observed = StrapClock.observed(StrapClock.timestamp(frame, at: 11), received: received) ?? received
        var token: UInt64 = 0
        for byte in frame[11..<17] { token = (token << 8) | UInt64(byte) }
        guard token != lastMotionPacket else { return }
        lastMotionPacket = token
        if let strap, let sample = R10StepCounterSample(frame) {
            liveSamples.append(.r10Counter(sample, strap: strap.identifier, observed: observed))
        }
        queueMovement(movement, at: observed)
    }

    private func saveCompactMotion(_ frame: [UInt8], at now: Date) {
        guard acceptsLiveSamples, rawSampling, motionCommand == .compactMotion,
              let packet = CompactMotionPacket(frame),
              (-2...8).contains(now.timeIntervalSince1970 - Double(packet.second)) else { return }
        if let current = compactMotionSecond, packet.second < current.second { return }
        if compactMotionSecond?.second != packet.second {
            flushCompactMotion()
            compactMotionSecond = CompactMotionSecond(second: packet.second)
        }
        compactMotionSecond?.append(packet)
    }

    private func flushCompactMotion() {
        if let bucket = compactMotionSecond, let movement = bucket.movement {
            queueMovement(movement, at: Date(timeIntervalSince1970: Double(bucket.second)))
        }
        compactMotionSecond = nil
    }

    private func queueMovement(_ movement: StrapMovement, at observed: Date) {
        rawMotionReadings += 1
        workoutCapture.note(activity: movement.activity, at: Date())
        var pattern: MotionPattern?
        let strenuous = (bpm ?? 0) >= (workoutLog.profile?.restingBPM ?? 60) + 27
        if workoutLog.automaticWorkoutsEnabled && strenuous {
            if lastActivityFrameAt.map({ !(0.5...1.5).contains(observed.timeIntervalSince($0)) }) ?? true {
                activityFrames.removeAll(keepingCapacity: true)
            }
            lastActivityFrameAt = observed
            activityFrames.append(movement)
            if activityFrames.count > 5 { activityFrames.removeFirst() }
            pattern = StrapMovement.pattern(activityFrames)
        } else {
            lastActivityFrameAt = nil
            activityFrames.removeAll(keepingCapacity: true)
        }
        liveSamples.append(.motion(MotionReading(time: observed, activity: movement.activity, pattern: pattern)))
    }

    private func recordVitalSignal(_ frame: [UInt8]) {
        let now = Date()
        guard collectionEnabled, !closing, let signal = VitalSignal.parse(frame, at: now),
              let history else { return }
        if signal.kind == .opticalR11 || signal.kind == .opticalR21 {
            guard opticalSamplingEnabled, rawSampling,
                  Int(now.timeIntervalSince1970 / 60).isMultiple(of: 5) else { return }
        }
        guard lastVitalTokens[signal.kind] != signal.deviceToken else { return }
        do {
            try history.saveVitalSignal(signal)
            lastVitalTokens[signal.kind] = signal.deviceToken
        } catch {
            historyError = "A raw sensor packet could not be saved."
        }
    }

    private func updateBreathing(at now: Date) {
        guard presentationActive, let history,
              lastBreathingCheck.map({ now.timeIntervalSince($0) >= 30 }) ?? true else { return }
        lastBreathingCheck = now
        do {
            let window = DateInterval(start: now.addingTimeInterval(-Breathing.window),
                                      end: now.addingTimeInterval(0.01))
            if let estimate = try Breathing.estimate(history.overnightReadings(in: window, liveOnly: true)) {
                try history.saveBreathing(estimate)
            }
        } catch {
            historyError = "A breathing estimate could not be saved."
        }
    }

    private func scheduleBackfill(after delay: TimeInterval) {
        backfillSchedule?.cancel()
        guard collectionEnabled, !paused, !closing, let strap else { return }
        nextBackfillAt = Date().addingTimeInterval(delay)
        let task = DispatchWorkItem { [weak self, weak strap] in
            guard let self, let strap, strap === self.strap else { return }
            self.startBackfill()
        }
        backfillSchedule = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func startBackfill() {
        guard collectionEnabled, !paused, !closing, backfill == nil else { return }
        if alarmBusy { scheduleBackfill(after: 5); return }
        let now = Date()
        if isOvernight(now), !advanceStrapHistory {
            scheduleBackfill(after: 600)
            return
        }
        if let opened = linkOpenedAt, now.timeIntervalSince(opened) < 60 {
            scheduleBackfill(after: 60 - now.timeIntervalSince(opened))
            return
        }
        if motionRecording != nil { scheduleBackfill(after: 60); return }
        if steadyMotionStarted != nil {
            guard workoutLog.active == nil else { scheduleBackfill(after: 300); return }
            motionYieldsUntil = now.addingTimeInterval(10)
        }
        guard action == nil, pendingHistoryWrite == nil, !rawSampling else {
            scheduleBackfill(after: 2)
            return
        }
        if history == nil { history = try? HeartHistory(directory: storeDirectory) }
        guard history != nil else {
            scheduleBackfill(after: 60)
            return
        }
        backfillSchedule?.cancel()
        nextBackfillAt = nil
        backfill = StrapHistorySync()
        backfillStarted = Date()
        backfillProgress = backfillStarted
        backfillImported = 0
        backfillMotion = 0
        backfillStatus = "Checking the strap for stored readings"
        send(.historyRange)
        armBackfillDeadline()
    }

    private func armBackfillDeadline(after delay: TimeInterval = 25) {
        backfillDeadline?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, let started = self.backfillStarted,
                  let progress = self.backfillProgress, self.backfill != nil else { return }
            let now = Date()
            let remaining = min(120 - now.timeIntervalSince(started), 25 - now.timeIntervalSince(progress))
            if remaining > 0 { self.armBackfillDeadline(after: remaining) }
            else { self.stopBackfill("History transfer paused before completion") }
        }
        backfillDeadline = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func handleBackfillFrame(_ frame: [UInt8], onEventChannel: Bool = false) {
        guard !closing, backfill != nil else { return }
        if [0x2f, 0x31, 0x32, 0x35, 0x36, 0x37].contains(frame[4]) { backfillProgress = Date() }
        guard let result = backfill?.receive(frame, onEventChannel: onEventChannel) else { return }
        // Save first. The strap may clear a batch only after that.
        do {
            switch result {
            case .batch(let batch), .interrupted(let batch): try storeBackfill(batch)
            case .complete: break
            }
        } catch {
            stopBackfill("Stored readings couldn’t be saved")
            return
        }
        let elapsed = backfillStarted.map { Date().timeIntervalSince($0) } ?? .infinity
        switch StrapHistorySync.step(after: result, advance: advanceStrapHistory, elapsed: elapsed,
                                     mismatches: &backfillMismatches) {
        case .confirm(let token):
            pendingHistoryWrite = (.historyAdvance, [1] + token)
            flushHistoryCommand()
        case .stop(let message, let delay, let abort):
            stopBackfill(message, abort: abort, retryAfter: delay)
        }
    }

    private func storeBackfill(_ batch: StrapHistoryBatch) throws {
        guard let history, let strap else { throw CocoaError(.fileWriteUnknown) }
        let heart = try history.saveHistoryBatch(batch, strap: strap.identifier, importedMotion: &backfillMotion)
        backfillImported += heart
    }

    private func stopBackfill(_ message: String, abort: Bool = true, retryAfter: TimeInterval? = 300) {
        guard var backfill else { return }
        self.backfill = nil
        backfillDeadline?.cancel()
        backfillStarted = nil
        backfillProgress = nil
        var finalMessage = message
        if backfill.hasPendingFrames {
            do { try storeBackfill(backfill.takeBatch()) }
            catch { finalMessage = "Stored readings couldn’t be saved" }
        }
        pendingHistoryWrite = abort ? (.historyAbort, [0]) : nil
        flushHistoryCommand()
        if backfillImported > 0 { finalMessage += " · \(backfillImported) heart readings saved" }
        if backfillMotion > 0 { finalMessage += " · \(backfillMotion) motion records saved" }
        if backfillImported > 0 || backfillMotion > 0 {
            overnightHistoryRevision &+= 1
            refreshHistory()
        }
        backfillStatus = finalMessage
        if let retryAfter { scheduleBackfill(after: retryAfter) }
    }

    private func flushHistoryCommand() {
        guard action == nil, !closing, let pendingHistoryWrite else { return }
        self.pendingHistoryWrite = nil
        send(pendingHistoryWrite.command, payload: pendingHistoryWrite.payload)
    }

    private static func uuid(_ suffix: String) -> CBUUID {
        CBUUID(string: "6108\(suffix)-8d6d-82b8-614a-1c8cb0f8dcc6")
    }

    private func setPaused(_ newValue: Bool) {
        paused = newValue
        defaults.set(newValue, forKey: Self.pauseKey)
    }

    private func endScan() {
        scanDeadline?.cancel()
        if central.isScanning { central.stopScan() }
        scanning = false
    }

    private func track(_ peripheral: CBPeripheral, label: String, waitForReturn: Bool = false) {
        endScan()
        strap = peripheral
        peripheral.delegate = self
        status = label
        if peripheral.state == .connected {
            discover(on: peripheral)
        } else {
            // iOS can keep a connection request pending while the app is asleep.
            if waitForReturn { connectionDeadline?.cancel() }
            else { armConnectionDeadline() }
            if peripheral.state != .connecting {
                // Keep one explicit connection request pending with Core Bluetooth.
                central.connect(peripheral)
            }
        }
    }

    private func resumePendingReconnect(to peripheral: CBPeripheral, scheduleCheck: Bool) {
        guard let since = awaitingSystemReconnectSince, peripheral === strap, !paused, !closing else { return }
        if peripheral.state == .connected {
            discover(on: peripheral)
        } else if peripheral.state == .disconnected {
            awaitingSystemReconnectSince = nil
            track(peripheral, label: "Reconnecting", waitForReturn: true)
        } else if peripheral.state == .connecting, Date().timeIntervalSince(since) >= 25 {
            close(reason: "Restarting a stalled Bluetooth reconnect")
        } else if scheduleCheck, peripheral.state == .connecting {
            connectionDeadline?.cancel()
            let task = DispatchWorkItem { [weak self, weak peripheral] in
                guard let self, let peripheral, self.presentationActive else { return }
                self.resumePendingReconnect(to: peripheral, scheduleCheck: false)
            }
            connectionDeadline = task
            DispatchQueue.main.asyncAfter(deadline: .now() + max(1, 25 - Date().timeIntervalSince(since)), execute: task)
        }
    }

    private func reconnect() {
        guard central.state == .poweredOn, let target = pairedID ?? candidateID,
              !paused, strap == nil else { return }
        if let device = central.retrieveConnectedPeripherals(withServices: [Self.service])
            .first(where: { $0.identifier == target }) {
            track(device, label: "Reconnecting")
        } else if pairedID == target || reconnectFailures < 2,
           let device = central.retrievePeripherals(withIdentifiers: [target]).first {
            track(device, label: "Waiting for your strap", waitForReturn: pairedID == target)
        } else if !central.isScanning {
            central.scanForPeripherals(withServices: [Self.service])
            status = "Looking for your strap"
        }
    }

    private func armConnectionDeadline() {
        connectionDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, !self.connected else { return }
            self.close(reason: "The strap did not finish connecting.")
        }
        connectionDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: deadline)
    }

    private func discover(on peripheral: CBPeripheral) {
        guard !discoveringGATT, !collectionEnabled, !closing else { return }
        awaitingSystemReconnectSince = nil
        endScan()
        recordLinkOpen(on: peripheral)
        discoveringGATT = true
        armConnectionDeadline()
        status = "Opening the strap’s data channel"
        peripheral.discoverServices([Self.service, Self.heartService])
    }

    private func queueReconnect() {
        guard (pairedID ?? candidateID) != nil, !paused else { return }
        retry?.cancel()
        reconnectFailures = min(reconnectFailures + 1, 5)
        if !presentationActive, pairedID != nil, central.state == .poweredOn, !central.isScanning {
            // A filtered scan remains registered with iOS when the process
            // is suspended and an in-app retry timer cannot run.
            central.scanForPeripherals(withServices: [Self.service])
        }
        let task = DispatchWorkItem { [weak self] in self?.reconnect() }
        retry = task
        let delay = min(30, 2 * (1 << reconnectFailures))
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: task)
    }

    private func send(_ command: Command, payload: [UInt8] = [0]) {
        guard let strap, let writer, action == nil else { return }
        action = command
        if command == .live, payload == [1] { lastLiveRequest = Date() }
        sequence &+= 1
        if command == .rawMotion {
            motionStream.wrote(on: payload == [1])
            defaults.set(motionStream.mayBeOn, forKey: Self.motionOnKey)
        }
        strap.writeValue(StrapFrames.command(command.rawValue, sequence: sequence, payload: payload),
                         for: writer, type: .withResponse)
        let sequence = self.sequence
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak strap] in
            guard let self, let strap, strap === self.strap,
                  self.action != nil, self.sequence == sequence else { return }
            self.closingReason = self.closingReason ?? "The strap stopped responding."
            self.closing = true
            self.central.cancelPeripheralConnection(strap)
        }
    }

    private func close(reason: String) {
        retry?.cancel()
        linkMaintenance?.cancel()
        rawSampleDeadline?.cancel()
        connectionDeadline?.cancel()
        collecting = false
        bpm = nil
        status = reason
        guard let strap else { return }
        closingReason = reason
        guard !closing else { return }
        closing = true
        stopBackfill("History transfer interrupted", abort: false, retryAfter: nil)
        backfillSchedule?.cancel()
        if action == nil { finishClosing(on: strap) }
    }

    private func finishClosing(on peripheral: CBPeripheral) {
        if rawSampling, writer != nil {
            flushCompactMotion()
            rawSampling = false
            send(motionCommand)
        } else if collectionEnabled, writer != nil {
            collectionEnabled = false
            send(.live)
        } else {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private var acceptsLiveSamples: Bool {
        guard let strap, !paused, !closing, leaving == nil else { return false }
        // Restored subscriptions can deliver data before the normal setup
        // handshake finishes. Only an already paired strap can use this path.
        return collectionEnabled || (strap.identifier == pairedID && strap.state == .connected)
    }

    private func queueHeart(_ reading: HeartReading, received now: Date) -> Bool {
        guard acceptsLiveSamples else { return false }
        let observed = StrapClock.observed(reading.deviceTime, received: now)
        if reading.source == .rawMotion, observed == nil { return false }
        let time = observed ?? now
        let second = Int(time.timeIntervalSince1970)
        let oldest = Int(now.timeIntervalSince1970) - 180
        heartSeconds = heartSeconds.filter { $0 >= oldest }
        if second >= oldest { heartSeconds.insert(second) }
        let fresh = (-5...15).contains(now.timeIntervalSince(time))
        if fresh {
            reconnectFailures = 0
            lastFreshHeartAt = now
            if reading.source == .compact { lastVendorHeart = now }
        }
        if awaitingHeartAfterReconnect, let strap, fresh {
            awaitingHeartAfterReconnect = false
            liveSamples.append(.connection(StrapConnectionEvent(strap: strap.identifier, time: now, kind: .readingsResumed)))
        }
        liveSamples.append(.heart(reading, observed: time, deduplicate: observed != nil,
                                  background: !presentationActive,
                                  protectedDataUnavailable: abs(now.timeIntervalSince(time)) <= 3
                                      ? protectedDataUnavailable : nil))
        if fresh {
            let startedReading = !collecting
            if bpm != reading.bpm { bpm = reading.bpm }
            lastReading = now
            collecting = true
            status = "Collecting"
            if startedReading || Int(now.timeIntervalSince1970).isMultiple(of: 10) { refreshLockScreen() }
        }
        return true
    }

    private func reviewHeartDelivery(at now: Date) {
        workoutLog.reviewActivity(presenting: presentationActive, at: now)
        sendNextAlarmCommand()
        if pendingBatteryRefresh { requestBatteryIfIdle(at: now) }
        updateBreathing(at: now)
        if presentationActive {
            if refreshed.map({ now.timeIntervalSince($0) >= 10 }) ?? true { refreshHistory() }
        }
        if now.timeIntervalSince(lastWatchdog ?? .distantPast) >= 10 {
            lastWatchdog = now
            armReadingWatchdog()
        }
    }

    @discardableResult
    private func repairNightHeartStream(at now: Date) -> Bool {
        guard collectionEnabled, !closing, !rawSampling, writer != nil, let strap, let linkOpenedAt,
              action == nil, backfill == nil, pendingHistoryWrite == nil,
              now.timeIntervalSince(lastNightCadenceCheck ?? .distantPast) >= 5 else { return false }
        lastNightCadenceCheck = now
        guard isOvernight(now) else { return false }
        let silence = now.timeIntervalSince(lastFreshHeartAt ?? linkOpenedAt)
        let second = Int(now.timeIntervalSince1970)
        let recentSeconds = heartSeconds.filter { ((second - 59)...second).contains($0) }.count
        let repair = NightHeartStream.repair(
            connectedFor: now.timeIntervalSince(linkOpenedAt), silence: silence, recentSeconds: recentSeconds,
            sinceLiveRequest: now.timeIntervalSince(lastLiveRequest ?? .distantPast),
            sinceRestart: lastNightStreamRestart.map { now.timeIntervalSince($0) },
            sinceReconnect: now.timeIntervalSince(lastNightStreamReconnect ?? .distantPast)
        )
        switch repair {
        case .restartStream:
            lastNightStreamRestart = now
            send(.live, payload: [1])
            let detail = silence >= 30 ? "Live heart readings went quiet" : "Only \(recentSeconds) heart samples in the last minute"
            saveConnectionEvent(.init(strap: strap.identifier, time: now, kind: .heartStreamRestart, detail: detail))
        case .reconnect:
            lastNightStreamReconnect = now
            close(reason: "Reconnecting to restore overnight heart readings")
        case nil:
            return false
        }
        return true
    }

    private func reviewNightDuringBluetoothWake(at now: Date) {
        guard !presentationActive, now.timeIntervalSince(lastBackgroundNightCheck ?? .distantPast) >= 120 else { return }
        lastBackgroundNightCheck = now
        refreshRecovery(now: now, allowBackground: true)
    }

    private var lastWatchdog: Date?

    private func armReadingWatchdog(after delay: TimeInterval = 20) {
        readingRevision &+= 1
        let revision = readingRevision
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.collectionEnabled, !self.closing,
                  self.readingRevision == revision else { return }
            if let reading = self.lastReading {
                let remaining = 15 - Date().timeIntervalSince(reading)
                if remaining > 0 {
                    self.armReadingWatchdog(after: max(1, remaining))
                    return
                }
            }
            self.bpm = nil
            self.collecting = false
            self.status = "Connected · waiting for readings"
            self.refreshLockScreen()
        }
    }

    private func resetConnection() {
        closing = true
        flushLiveSamples()
        if alarmBusy { finishAlarm("Connection dropped before the alarm was confirmed.") }
        stopBackfill("History transfer interrupted", abort: false, retryAfter: nil)
        backfillSchedule?.cancel()
        pendingHistoryWrite = nil
        awaitingSystemReconnectSince = nil
        connectionDeadline?.cancel()
        readingRevision &+= 1
        lastWatchdog = nil
        linkMaintenance?.cancel()
        lastLinkActivity = nil
        lastVendorHeart = nil
        lastLiveRequest = nil
        lastFreshHeartAt = nil
        lastNightCadenceCheck = nil
        lastNightStreamRestart = nil
        recordedLink = false
        linkOpenedAt = nil
        awaitingHeartAfterReconnect = false
        heartSeconds.removeAll()
        backfillSchedule = nil
        nextBackfillAt = nil
        connected = false
        refreshLockScreen()
        collecting = false
        strap = nil
        writer = nil
        action = nil
        subscriptions = []
        subscribing = nil
        decoder = StrapFrames()
        eventDecoder = StrapFrames()
        responseDecoder = StrapFrames()
        collectionEnabled = false
        discoveringGATT = false
        endSteadyMotion()
        rawSampling = false
        motionCommand = .rawMotion
        compactMotionSecond = nil
        rawSampleDeadline?.cancel()
        rawStartedAt = nil
        rawBurstLimit = 10
        rawMotionReadings = 0
        rearmHeartAfterMotion = false
        lastMotionPacket = nil
        lastActivityFrameAt = nil
        activityFrames.removeAll(keepingCapacity: true)
        lastVitalTokens.removeAll()
        lastBreathingCheck = nil
        vendorBattery = nil
        vendorBatteryRequestedAt = nil
        pendingBatteryRefresh = false
        batteryRefreshDeadline?.cancel()
        if refreshingBattery { batteryMessage = "The strap disconnected before it sent a battery reading." }
        refreshingBattery = false
        closing = false
        closingReason = nil
        bpm = nil
    }

    private func scheduleLinkMaintenance() {
        linkMaintenance?.cancel()
        guard let strap, collectionEnabled, !closing else { return }
        let task = DispatchWorkItem { [weak self, weak strap] in
            guard let self, let strap, strap === self.strap,
                  self.collectionEnabled, !self.closing else { return }
            self.maintainLink()
            self.scheduleLinkMaintenance()
        }
        linkMaintenance = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: task)
    }

    private func maintainLink() {
        guard action == nil, backfill == nil, pendingHistoryWrite == nil else { return }
        let now = Date()
        if let lastLinkActivity, now.timeIntervalSince(lastLinkActivity) >= 65 {
            close(reason: "Reconnecting after Bluetooth stopped responding")
        } else if repairNightHeartStream(at: now) {
            return
        } else if !alarmBusy, collectionEnabled, !closing, let payload = strapClock.payload(at: now) {
            send(.alarmClock, payload: payload)
        } else if !isOvernight(now), !rawSampling, lastVendorHeart.map({ now.timeIntervalSince($0) >= 25 }) ?? true,
                  lastLiveRequest.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
            send(.live, payload: [1])
        } else {
            if rawSampling { updateMotionSampling(at: now) }
            let due = batteryReading?.needsRefresh(at: now, foreground: presentationActive) ?? true
            if pendingBatteryRefresh || due { requestBatteryIfIdle(at: now) }
            if action == nil { send(.linkValid) }
        }
    }

    func setWristAlarm(at date: Date) {
        let stamp = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 60) * 60)
        guard (60...48 * 3600).contains(stamp.timeIntervalSinceNow),
              let clock = StrapAlarmPacket.clock(.now), let payload = StrapAlarmPacket.alarm(stamp) else {
            alarmMessage = "Choose a wake time between one minute and 48 hours from now."
            return
        }
        beginAlarm([(.alarmClock, clock), (.alarmSet, payload), (.alarmRead, [1])], proposed: stamp)
    }

    func testWristAlarm() { beginAlarm([(.alarmTest, [1])]) }
    func cancelWristAlarm() { beginAlarm([(.alarmCancel, [1])]) }

    private func beginAlarm(_ commands: [(Command, [UInt8])], proposed: Date? = nil) {
        guard collectionEnabled, !closing, !alarmBusy else { return }
        proposedWristAlarm = proposed
        queuedAlarmCommands = commands
        alarmBusy = true
        alarmMessage = "Sending to strap…"
        alarmDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.alarmBusy else { return }
            self.finishAlarm("The strap didn’t confirm the alarm. Check the strap and try again.")
        }
        alarmDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: deadline)
        sendNextAlarmCommand()
    }

    private func sendNextAlarmCommand() {
        guard alarmBusy, collectionEnabled, !closing, backfill == nil,
              !rawSampling || motionRecording != nil || steadyMotionStarted != nil,
              pendingHistoryWrite == nil, writer != nil, action == nil,
              !queuedAlarmCommands.isEmpty else { return }
        let (command, payload) = queuedAlarmCommands.removeFirst()
        send(command, payload: payload)
    }

    private func finishAlarm(_ message: String) {
        alarmDeadline?.cancel()
        queuedAlarmCommands.removeAll()
        proposedWristAlarm = nil
        alarmBusy = false
        alarmMessage = message
    }

    private func recordAlarmEvent(_ frame: [UInt8]) {
        guard frame.count >= 16, frame[4] == 0x30, [57, 58].contains(frame[6]) else { return }
        let received = Date()
        guard let stamp = StrapClock.observed(StrapClock.timestamp(frame, at: 8), received: received),
              lastWristVibration.map({ stamp > $0 }) ?? true else { return }
        lastWristVibration = stamp
        defaults.set(stamp, forKey: "harvest.wristVibration")
    }

    private func alarmWriteCompleted(_ command: Command, error: Error?) {
        guard alarmBusy else { return }
        guard error == nil else {
            finishAlarm("The Bluetooth write failed. Check the strap and try again.")
            return
        }
        switch command {
        case .alarmSet:
            requestedWristAlarm = proposedWristAlarm
            defaults.set(requestedWristAlarm, forKey: "harvest.lastWristAlarm")
            alarmMessage = "Time sent. Waiting for the strap to report the setting."
        case .alarmCancel:
            requestedWristAlarm = nil
            defaults.removeObject(forKey: "harvest.lastWristAlarm")
            finishAlarm("Cancel command sent to the strap.")
        case .alarmTest:
            finishAlarm("Test command sent. Check for vibration on your wrist.")
        default: break
        }
    }

    func refreshBattery() {
        guard connected, !closing, !refreshingBattery else { return }
        refreshingBattery = true
        batteryMessage = nil
        pendingBatteryRefresh = true
        batteryRefreshDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.refreshingBattery else { return }
            self.pendingBatteryRefresh = false
            self.refreshingBattery = false
            self.batteryMessage = "The strap hasn’t replied. Try refreshing again."
        }
        batteryRefreshDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: deadline)
        requestBatteryIfIdle(at: Date())
    }

    private func requestBatteryIfIdle(at time: Date) {
        guard collectionEnabled, !closing, writer != nil, action == nil,
              backfill == nil, pendingHistoryWrite == nil,
              !rawSampling || motionRecording != nil || steadyMotionStarted != nil else { return }
        let minimumInterval: TimeInterval = pendingBatteryRefresh ? 1 : 30
        guard vendorBatteryRequestedAt.map({ time.timeIntervalSince($0) >= minimumInterval }) ?? true else { return }
        pendingBatteryRefresh = false
        vendorBatteryRequestedAt = time
        send(.battery)
    }

    private func saveBattery(_ percent: Int, from peripheral: CBPeripheral) {
        let reading = StrapBatteryReading(percent: percent, checkedAt: Date())
        vendorBattery = percent
        batteryReading = reading
        refreshLockScreen()
        if let encoded = try? JSONEncoder().encode(reading) {
            defaults.set(encoded, forKey: Self.batteryKey(peripheral.identifier))
        }
        if history == nil { history = try? HeartHistory(directory: storeDirectory) }
        try? history?.saveBattery(reading, strap: peripheral.identifier)
        batteryRefreshDeadline?.cancel()
        pendingBatteryRefresh = false
        refreshingBattery = false
        batteryMessage = nil
    }

    /// Saved levels for the paired strap, oldest first.
    func batteryHistory(since start: Date) throws -> [StrapBatteryReading] {
        #if targetEnvironment(simulator)
        let paired = simulatedStrap ? simulatedStrapID : pairedID
        #else
        let paired = pairedID
        #endif
        guard let paired else { return [] }
        if history == nil { history = try HeartHistory(directory: storeDirectory) }
        return try history?.batteryReadings(for: paired, since: start) ?? []
    }

    private func recordLinkOpen(on peripheral: CBPeripheral) {
        guard !recordedLink else { return }
        recordedLink = true
        linkOpenedAt = Date()
        strapClock = .init()
        let id = peripheral.identifier
        if history == nil { history = try? HeartHistory(directory: storeDirectory) }
        let last = try? history?.connectionEvents(for: id, limit: 1).first
        let reconnected = lastLostStrap == id || last?.kind == .disconnected
        if reconnected { lastLostStrap = nil }
        awaitingHeartAfterReconnect = reconnected
        if let batteryReading, !batteryReading.needsRefresh(at: Date(), foreground: presentationActive) {
            vendorBattery = batteryReading.percent
        }
        saveConnectionEvent(.init(strap: id, time: Date(), kind: reconnected ? .reconnected : .connected))
    }

    private func recordLinkLoss(on peripheral: CBPeripheral, at time: Date, detail: String?) {
        guard recordedLink else { return }
        recordedLink = false
        lastLostStrap = peripheral.identifier
        saveConnectionEvent(.init(strap: peripheral.identifier, time: time, kind: .disconnected, detail: detail))
    }

    private func delayMotionAfterTimeout(at time: Date) -> String? {
        guard let rawStartedAt, (0...20).contains(time.timeIntervalSince(rawStartedAt)) else { return nil }
        motionTimeouts = min(motionTimeouts + 1, 3)
        let age = Int(time.timeIntervalSince(rawStartedAt).rounded())
        if motionCommand == .compactMotion {
            compactMotionRetryAfter = time.addingTimeInterval(900)
        }
        let duringDay = !isOvernight(time)
        motionRetryAfter = time.addingTimeInterval(Double((duringDay ? 30 : 60) << motionTimeouts))
        let name = motionCommand == .compactMotion ? "compact IMU" : "raw motion"
        return "Bluetooth timed out \(age) s after a \(name) probe"
    }

    private func saveConnectionEvent(_ event: StrapConnectionEvent) {
        liveSamples.append(.connection(event))
        flushLiveSamples()
        if presentationActive { refreshStrapEvents() }
    }

    private func refreshStrapEvents() {
        if let history, let recent = try? history.connectionEvents(), recent != strapEvents { strapEvents = recent }
    }

    private func subscribeNext(on peripheral: CBPeripheral) {
        while !subscriptions.isEmpty {
            let next = subscriptions.removeFirst()
            if next.isNotifying { continue }
            subscribing = next.uuid
            peripheral.setNotifyValue(true, for: next)
            return
        }
        subscribing = nil
        guard !collectionEnabled else { return }
        connectionDeadline?.cancel()
        if candidateID == peripheral.identifier {
            let name = nearby.first(where: { $0.id == peripheral.identifier })?.name
                ?? peripheral.name ?? "Strap"
            pairedID = peripheral.identifier
            pairedName = name
            batteryReading = defaults.data(forKey: Self.batteryKey(peripheral.identifier)).flatMap {
                try? JSONDecoder().decode(StrapBatteryReading.self, from: $0)
            }
            defaults.set(peripheral.identifier.uuidString, forKey: Self.idKey)
            defaults.set(name, forKey: Self.nameKey)
            candidateID = nil
        }
        connected = true
        status = "Connected · waiting for readings"
        collectionEnabled = true
        lastLinkActivity = Date()
        send(.live, payload: [1])
        scheduleLinkMaintenance()
        armReadingWatchdog()
    }
}

extension Capture: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else { return }
        for restored in peripherals {
            if restored.identifier == pairedID, !paused, strap == nil {
                strap = restored
                restored.delegate = self
            } else {
                central.cancelPeripheralConnection(restored)
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            if central.state != .unknown {
                if let strap {
                    let detail = central.state == .poweredOff ? "Bluetooth turned off" : "Bluetooth became unavailable"
                    recordLinkLoss(on: strap, at: Date(), detail: detail)
                }
                resetConnection()
            }
            scanning = false
            nearby = []
        }
        switch central.state {
        case .poweredOn:
            if let strap, strap.state == .connected { discover(on: strap) }
            else if let strap, strap.state == .disconnected {
                self.strap = nil
                reconnect()
            } else if let strap {
                status = "Waiting for your strap"
                if strap.state == .connecting {
                    awaitingSystemReconnectSince = Date()
                    if !central.isScanning { central.scanForPeripherals(withServices: [Self.service]) }
                    if presentationActive { resumePendingReconnect(to: strap, scheduleCheck: true) }
                }
            }
            else if paused { status = "Strap disconnected" }
            else if (pairedID ?? candidateID) != nil { reconnect() }
            else { status = "Ready to pair a strap" }
        case .poweredOff: status = "Bluetooth is off"
        case .unauthorized: status = "Allow Bluetooth access in Settings"
        case .unsupported: status = "Bluetooth LE is unavailable"
        default: status = "Starting Bluetooth"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if peripheral.identifier == (pairedID ?? candidateID), !paused {
            if strap == nil { track(peripheral, label: "Reconnecting") }
            else { resumePendingReconnect(to: peripheral, scheduleCheck: false) }
        } else if scanning, !nearby.contains(where: { $0.id == peripheral.identifier }) {
            let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            nearby.append(NearbyStrap(peripheral: peripheral, name: name ?? peripheral.name ?? "Strap"))
            status = "Select your strap"
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard strap === peripheral else { return }
        discover(on: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard strap === peripheral else { return }
        let message = closingReason ?? "Couldn’t connect to the strap."
        resetConnection()
        status = message
        queueReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        handleDisconnect(central, peripheral: peripheral, time: Date(),
                         systemIsReconnecting: false, error: error)
    }

    @available(iOS 17.0, macOS 14.0, *)
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        let now = Date()
        let reported = Date(timeIntervalSinceReferenceDate: timestamp)
        let time = timestamp.isFinite && reported.timeIntervalSince1970 >= 1_577_836_800 && reported <= now
            ? reported : now
        handleDisconnect(central, peripheral: peripheral, time: time,
                         systemIsReconnecting: isReconnecting, error: error)
    }

    private func handleDisconnect(_ central: CBCentralManager, peripheral: CBPeripheral,
                                  time: Date, systemIsReconnecting: Bool, error: Error?) {
        guard strap === peripheral else { return }
        let message = closingReason ?? "Strap disconnected"
        let timedOut = (error as? CBError)?.code == .connectionTimeout
        let timeoutDetail = timedOut && closingReason == nil
            ? delayMotionAfterTimeout(at: time) ?? "Bluetooth connection timed out" : nil
        flushCompactMotion()
        recordLinkLoss(on: peripheral, at: time, detail: closingReason ?? timeoutDetail)
        let reconnect = StrapReconnectAction.afterDrop(
            selected: (pairedID ?? candidateID) == peripheral.identifier,
            paused: paused, bluetoothOn: central.state == .poweredOn,
            wasConnected: connected || pairedID == peripheral.identifier,
            systemIsReconnecting: systemIsReconnecting
        )
        resetConnection()
        status = message
        switch reconnect {
        case .waitForSystem:
            strap = peripheral
            peripheral.delegate = self
            status = "Waiting for your strap"
            // A restored session may still have the previous auto-reconnect option.
            awaitingSystemReconnectSince = time
            if !central.isScanning { central.scanForPeripherals(withServices: [Self.service]) }
            if presentationActive { resumePendingReconnect(to: peripheral, scheduleCheck: true) }
        case .requestConnection:
            track(peripheral, label: "Waiting for your strap", waitForReturn: true)
        case .retryLater:
            queueReconnect()
        case .stop:
            if systemIsReconnecting { central.cancelPeripheralConnection(peripheral) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard strap === peripheral, !closing else { return }
        guard error == nil, let services = peripheral.services,
              services.contains(where: { $0.uuid == Self.service }) else {
            close(reason: "The strap’s service was unavailable.")
            return
        }
        for service in services {
            switch service.uuid {
            case Self.service:
                peripheral.discoverCharacteristics([Self.command, Self.responses, Self.events, Self.data], for: service)
            case Self.heartService:
                peripheral.discoverCharacteristics([Self.heartRate], for: service)
            default: break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard strap === peripheral, !closing else { return }
        let characteristics = service.characteristics ?? []
        if service.uuid == Self.service {
            writer = characteristics.first { $0.uuid == Self.command }
            subscriptions = [Self.responses, Self.events, Self.data].compactMap { uuid in
                characteristics.first { $0.uuid == uuid }
            }
            guard error == nil, writer != nil, subscriptions.last?.uuid == Self.data else {
                close(reason: "The strap’s data channels were unavailable.")
                return
            }
            // The band can retain raw mode after a lost connection. Clear it
            // before subscribing and requesting the compact heart stream.
            send(defaults.bool(forKey: Self.compactMotionCleanupKey) ? .compactMotion : .rawMotion)
        } else if let characteristic = characteristics.first, characteristic.uuid == Self.heartRate {
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard strap === peripheral, characteristic.uuid == Self.command, let completed = action else { return }
        action = nil
        defer {
            sendNextAlarmCommand()
            if pendingBatteryRefresh { requestBatteryIfIdle(at: Date()) }
        }
        if completed == .rawMotion {
            motionStream.answered(accepted: error == nil)
            defaults.set(motionStream.mayBeOn, forKey: Self.motionOnKey)
        }
        if closing {
            finishClosing(on: peripheral)
        } else if let leaving {
            if completed == .compactMotion, error == nil { defaults.removeObject(forKey: Self.compactMotionCleanupKey) }
            if !motionMayBeOn { finishLeaving(leaving) }
            else if error != nil { close(reason: "The strap didn’t turn motion off. Trying again.") }
            else { sendMotionOff() }
        } else if completed.belongsToAlarm {
            alarmWriteCompleted(completed, error: error)
        } else if completed == .historyRange {
            // Older firmware can answer the range query after the GATT
            // write completes. Leave that response time before opening the batch.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak peripheral] in
                guard let self, let peripheral, self.strap === peripheral,
                      self.backfill != nil, !self.closing else { return }
                self.send(.historyRequest)
            }
        } else if completed.belongsToBackfill {
            if error != nil && completed != .historyAbort {
                stopBackfill("The strap didn’t finish sending stored readings")
            }
            flushHistoryCommand()
        } else if completed == .linkValid {
            // Recent data and the watchdog determine link health.
        } else if completed == .compactMotion {
            if !collectionEnabled || !rawSampling {
                if error == nil { defaults.removeObject(forKey: Self.compactMotionCleanupKey) }
                if !collectionEnabled { send(.rawMotion) }
            } else if error != nil {
                rawSampling = false
                compactMotionRetryAfter = Date().addingTimeInterval(900)
                send(.compactMotion)
            }
        } else if completed == .rawMotion {
            if !collectionEnabled {
                subscribeNext(on: peripheral)
                return
            }
            if error != nil { rawSampling = false }
            let needsHeart = rearmHeartAfterMotion
            rearmHeartAfterMotion = false
            if needsHeart { send(.live, payload: [1]) }
        } else if completed == .battery {
            if collectionEnabled { updateMotionSampling(at: Date()) }
            else { subscribeNext(on: peripheral) }
        } else if error != nil {
            close(reason: "The strap rejected a Bluetooth command.")
        } else if completed == .live {
            if backfillSchedule == nil { scheduleBackfill(after: 3) }
            if vendorBatteryRequestedAt == nil &&
               (batteryReading?.needsRefresh(at: Date(), foreground: presentationActive,
                                             onOpen: presentationActive) ?? true) {
                requestBatteryIfIdle(at: Date())
            }
            else { updateMotionSampling(at: Date()) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard strap === peripheral, !closing else { return }
        if characteristic.uuid == Self.data && (error != nil || !characteristic.isNotifying) {
            close(reason: "Couldn’t subscribe to the strap’s data.")
        } else if characteristic.uuid == subscribing {
            subscribeNext(on: peripheral)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard strap === peripheral, error == nil, let data = characteristic.value else { return }
        let now = Date()
        var hasHeartReading = false
        switch characteristic.uuid {
        case Self.heartRate:
            guard let reading = HeartReading.standard(data) else { return }
            lastLinkActivity = now
            if now.timeIntervalSince(lastVendorHeart ?? lastLiveRequest ?? .distantPast) >= 4 {
                hasHeartReading = queueHeart(reading, received: now)
            }
        case Self.data:
            let original = decoder.discarded
            let frames = decoder.append(data)
            if !frames.isEmpty { lastLinkActivity = Date() }
            if original != decoder.discarded { backfill?.markTransportLoss() }
            for frame in frames {
                let inBatch = backfill != nil
                handleBackfillFrame(frame)
                recordAlarmEvent(frame)
                strapClock.note(frame, received: now)
                if frame[4] == 0x28, let reading = HeartReading.vendor(frame) {
                    if queueHeart(reading, received: now) { hasHeartReading = true }
                } else if frame[4] == 0x2b {
                    archiveMotion(frame, received: now)
                    saveMotion(frame)
                    // Reuse an ongoing motion probe when compact pulse drops out.
                    // Matching Gen 4 timestamps still deduplicate in the store.
                    if let reading = HeartReading.rawMotion(frame), let time = reading.deviceTime,
                       isOvernight(Date(timeIntervalSince1970: time)) ||
                       now.timeIntervalSince(lastVendorHeart ?? .distantPast) >= 4 {
                        if queueHeart(reading, received: now) { hasHeartReading = true }
                    }
                    recordVitalSignal(frame)
                } else if frame[4] == 0x33 {
                    archiveMotion(frame, received: now)
                    saveCompactMotion(frame, at: now)
                } else if frame[4] == 0x30 || (frame[4] == 0x2f && !inBatch) { recordVitalSignal(frame) }
            }
        case Self.events:
            let original = eventDecoder.discarded
            let frames = eventDecoder.append(data)
            if !frames.isEmpty { lastLinkActivity = Date() }
            if original != eventDecoder.discarded { backfill?.markTransportLoss() }
            for frame in frames {
                handleBackfillFrame(frame, onEventChannel: true)
                recordAlarmEvent(frame)
                if frame[4] == 0x30 { recordVitalSignal(frame) }
                if frame[4] == 0x33 {
                    archiveMotion(frame, received: now)
                    saveCompactMotion(frame, at: now)
                }
            }
        case Self.responses:
            let frames = responseDecoder.append(data)
            if !frames.isEmpty { lastLinkActivity = Date() }
            if let percent = frames.compactMap(vendorBatteryPercent).last { saveBattery(percent, from: peripheral) }
            if alarmBusy, let time = proposedWristAlarm, frames.contains(where: { StrapAlarmPacket.confirms(time, frame: $0) }) {
                finishAlarm("The strap reports the requested wake time.")
            }
        default: return
        }
        // Save this delivery together before iOS can suspend the process again.
        flushLiveSamples()
        if hasHeartReading { reviewHeartDelivery(at: now) }
        repairNightHeartStream(at: now)
        if characteristic.uuid == Self.data || characteristic.uuid == Self.heartRate {
            if characteristic.uuid == Self.data, nextBackfillAt.map({ now >= $0 }) == true { startBackfill() }
            updateMotionSampling(at: now)
        }
        reviewNightDuringBluetoothWake(at: now)
    }
}
