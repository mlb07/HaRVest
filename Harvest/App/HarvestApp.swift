import SwiftUI

#if os(iOS)
import UIKit

final class BluetoothLifecycle: UIResponder, UIApplicationDelegate {
    let capture = Capture(presentationActive: false)

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        capture.setProtectedDataUnavailable(!application.isProtectedDataAvailable)
        #if HARVEST_WORKOUT_IMPORT
        importPendingWorkout()
        #endif
        return true
    }

    #if HARVEST_WORKOUT_IMPORT
    private struct PendingWorkout: Decodable {
        let kind: String
        let start: TimeInterval
        let end: TimeInterval
        let reviewID: Int64?
        let name: String?
    }

    private func importPendingWorkout() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let file = StoredData.folder(in: support).appendingPathComponent("PendingWorkout.json")
        guard let data = try? Data(contentsOf: file),
              let workout = try? JSONDecoder().decode(PendingWorkout.self, from: data),
              let kind = WorkoutKind(rawValue: workout.kind), workout.start >= 1_577_836_800,
              workout.end > workout.start, workout.end <= Date().timeIntervalSince1970 else { return }
        let interval = DateInterval(start: Date(timeIntervalSince1970: workout.start),
                                    end: Date(timeIntervalSince1970: workout.end))
        do {
            let activity = WorkoutActivity(kind, customTitle: workout.name)
            if let reviewID = workout.reviewID {
                guard try capture.workoutLog.labelUnclassifiedWorkout(id: reviewID, in: interval, as: activity) else { return }
            } else {
                try capture.workoutLog.saveCompletedWorkout(activity, in: interval)
            }
            try FileManager.default.removeItem(at: file)
        } catch {
            NSLog("Couldn’t save requested workout: %@", error.localizedDescription)
        }
    }
    #endif

    func applicationWillTerminate(_ application: UIApplication) {
        capture.prepareToExit()
        // Give Bluetooth a moment to pass the request on before the app ends.
        Thread.sleep(forTimeInterval: 0.5)
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        capture.setProtectedDataUnavailable(true)
        capture.flushLiveSamples()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        capture.setProtectedDataUnavailable(false)
        capture.flushLiveSamples()
        capture.workoutLog.flushGPS()
        #if HARVEST_WORKOUT_IMPORT
        importPendingWorkout()
        #endif
        if application.applicationState == .active { capture.workoutLog.resumeWorkout() }
    }
}
#endif

@main
struct HarvestApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(BluetoothLifecycle.self) private var lifecycle
    #else
    @StateObject private var capture = Capture()
    #endif

    var body: some Scene {
        WindowGroup {
            #if os(iOS)
            HomeTabs(capture: lifecycle.capture)
            #else
            HomeTabs(capture: capture)
            #endif
        }
    }
}

struct HomeTabs: View {
    @ObservedObject var capture: Capture
    @Environment(\.scenePhase) private var scenePhase
    @State private var page = Page.today
    @State private var confirmingFullBackfill = false
    @AppStorage("harvest.strapWrist") private var strapWrist =
        Bundle.main.object(forInfoDictionaryKey: "HarvestStrapWrist") as? String ?? ""

    enum Page: Hashable { case today, workouts, health, strap }

    var body: some View {
        TabView(selection: $page) {
            NavigationStack {
                DashboardScreen(capture: capture, log: capture.workoutLog,
                                openWorkouts: { page = .workouts }, openStrap: { page = .strap })
            }
            .tabItem { Label("Today", systemImage: "rectangle.grid.1x2") }
            .tag(Page.today)
            NavigationStack { WorkoutScreen(capture: capture, log: capture.workoutLog) }
                .tabItem { Label("Activity", systemImage: "figure.run") }
                .tag(Page.workouts)
            NavigationStack { health }
                .tabItem { Label("Health", systemImage: "heart.text.clipboard") }
                .tag(Page.health)
            NavigationStack { strap }
                .tabItem { Label("Device", systemImage: "sensor.tag.radiowaves.forward") }
                .tag(Page.strap)
        }
        .preferredColorScheme(.dark)
        .tint(StrapPalette.accent)
        #if os(iOS)
        .toolbarBackground(StrapPalette.background, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
            capture.setPresentationActive(phase == .active)
            if phase == .active { capture.workoutLog.resumeWorkout() }
        }
    }

    private var health: some View {
        List {
            Section("Heart") {
                NavigationLink { HeartHistoryScreen(capture: capture) } label: {
                    Label("Heart rate history", systemImage: "chart.bar.xaxis")
                }
            }
            Section("Insights") {
                NavigationLink { RecoveryChangesScreen(capture: capture) } label: {
                    Label("What changed?", systemImage: "chart.xyaxis.line")
                }
                NavigationLink { CaloriesScreen(log: capture.workoutLog) } label: { Label("Calories", systemImage: "flame") }
                NavigationLink { JournalScreen(capture: capture) } label: { Label("Journal", systemImage: "book.closed") }
            }
            Section("Overnight and vitals") {
                NavigationLink { RecoveryScreen(capture: capture) } label: {
                    Label("Recovery", systemImage: "heart.text.clipboard")
                }
                NavigationLink { SleepScreen(capture: capture, log: capture.workoutLog) } label: {
                    Label("Sleep", systemImage: "moon.stars")
                }
                NavigationLink { VitalsScreen(capture: capture) } label: {
                    Label("Vitals", systemImage: "waveform.path")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Health")
    }

    private var strap: some View {
        List {
            if capture.leaving != nil { Section { LeavingNotice(capture: capture) } }
            Section("App data") {
                if let profile = capture.recoveryProfile {
                    NavigationLink("Imported history") { ImportedHistoryScreen(profile: profile) }
                }
                NavigationLink("Body details") { BodyDetailsScreen(log: capture.workoutLog) }
                NavigationLink("Backups") { BackupScreen(backup: capture.backup) }
                #if os(iOS)
                LockScreenStatusRow(capture: capture, status: capture.lockScreenStatus)
                NavigationLink("Apple Health") { AppleHealthScreen(health: capture.appleHealth) }
                #endif
            }
            Section {
                if let name = capture.pairedName {
                    LabeledContent("Paired strap", value: name)
                }
                Text(capture.status)
                    .foregroundStyle(.secondary)
            }
            Section("Wear and play") {
                Picker("Strap wrist", selection: $strapWrist) {
                    Text("Unspecified").tag("")
                    Text("Left").tag("left")
                    Text("Right").tag("right")
                }
                NavigationLink("Sport hands") { SportHandsScreen() }
            }
            if capture.pairedName != nil {
                Section("Strap battery") {
                    if let battery = capture.batteryReading {
                        LabeledContent("Last reported", value: "\(battery.percent)%")
                        Text("Checked \(battery.checkedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("Waiting for the strap’s battery reading").foregroundStyle(.secondary)
                    }
                    NavigationLink("Battery chart") { BatteryScreen(capture: capture) }
                    Button(capture.refreshingBattery ? "Checking battery…" : "Refresh battery",
                           systemImage: "arrow.clockwise", action: capture.refreshBattery)
                        .disabled(!capture.connected || capture.refreshingBattery)
                    if let message = capture.batteryMessage {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Strap history") {
                    if let status = capture.backfillStatus {
                        Text(status).foregroundStyle(.secondary)
                    }
                    Toggle("Continue past the first batch", isOn: Binding(
                        get: { capture.advanceStrapHistory },
                        set: { enabled in
                            if enabled { confirmingFullBackfill = true }
                            else { capture.setAdvanceStrapHistory(false) }
                        }
                    ))
                    Text("After the app saves a complete batch, the strap can clear its copy to send the next batch.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Collection") {
                    NavigationLink("Motion recording") { MotionRecordingScreen(capture: capture) }
                    Button(capture.paused || capture.leaving == .pause ? "Reconnect strap" : "Disconnect strap") {
                        if capture.paused || capture.leaving == .pause { capture.resume() }
                        else { capture.pause() }
                    }
                    Button("Forget strap", role: .destructive) { capture.forget() }.disabled(capture.leaving == .forget)
                    Text("Disconnect before you go back to another strap app. HaRVest turns motion off first.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Section("Nearby") {
                    if capture.canScan {
                        Button(capture.scanning ? "Stop scan" : "Find my strap") {
                            if capture.scanning { capture.stopScanning() }
                            else { capture.scan() }
                        }
                    }
                    ForEach(capture.nearby) { item in
                        Button(item.name) { capture.connect(item) }.disabled(!capture.canScan)
                    }
                }
            }
            Section {
                DisclosureGroup("Connection log") {
                    if capture.strapEvents.isEmpty {
                        Text("Connections and drops will appear here as the strap records.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(capture.strapEvents) { event in
                            LabeledContent {
                                Text(event.time, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                                    .multilineTextAlignment(.trailing)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(event.kind.title)
                                    if let detail = event.detail {
                                        Text(detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Device")
        .confirmationDialog("Allow the strap to clear batches after saving?",
                            isPresented: $confirmingFullBackfill, titleVisibility: .visible) {
            Button("Allow full backfill") { capture.setAdvanceStrapHistory(true) }
        } message: {
            Text("Stored readings will be saved to this iPhone before the strap is told it can clear its copy.")
        }
    }
}
