import Charts
import SwiftUI

struct WorkoutScreen: View {
    @ObservedObject var capture: Capture
    @ObservedObject var log: WorkoutLog
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection: WorkoutActivity?
    @State private var choosingActivity = false
    @State private var recordRoute = false

    private var selected: WorkoutActivity {
        selection ?? log.saved.first(where: { !$0.isAutomatic })?.activity ?? WorkoutActivity(.running)
    }

    var body: some View {
        List {
            Section {
                NavigationLink { DayStrainScreen(log: log, capture: capture) } label: {
                    LabeledContent("Day Strain", value: log.displayedStrain.first?.score?.formatted(
                        .number.precision(.fractionLength(1))) ?? "—")
                }
                Toggle("Detect workouts automatically", isOn: Binding(
                    get: { log.automaticWorkoutsEnabled }, set: log.setAutomaticWorkouts))
                #if os(iOS)
                if log.automaticWorkoutsEnabled && log.canEnablePhoneMotion {
                    Button("Use iPhone motion for runs and rides", action: log.enablePhoneMotion)
                }
                #endif
            } footer: {
                Text("HaRVest saves detected efforts after they end. Running, cycling, and swimming labels are estimates you can confirm or change.")
            }

            if let workout = log.active {
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        let live = log.summary?.latest.flatMap { sample in
                            capture.collecting && timeline.date.timeIntervalSince(sample.time) < 12 ? sample : nil
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            Label(workout.activity.title, systemImage: workout.activity.kind.icon)
                                .font(.title2.bold())
                                .foregroundStyle(StrapPalette.accent)
                            Label(live == nil ? "Waiting for strap readings" : "Recording heart rate",
                                  systemImage: live == nil ? "sensor.tag.radiowaves.forward" : "heart.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline) {
                                Text(live.map { String($0.bpm) } ?? "—")
                                    .font(.system(size: 54, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                Text("bpm").font(.headline).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(live.map { "\($0.bpm) beats per minute" } ?? "No live reading")
                            Text(workoutDuration(workout.duration(at: timeline.date)))
                                .font(.title3.monospacedDigit())
                                .accessibilityLabel("Elapsed \(workoutDuration(workout.duration(at: timeline.date)))")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                    }
                    .listRowBackground(StrapPalette.panel)

                    Button("End workout") {
                        capture.flushLiveSamples()
                        log.end()
                    }
                    .fontWeight(.semibold)
                }

                if workout.activity.kind == .strength {
                    NavigationLink("Strength log") { StrengthScreen(workout: workout, log: log) }
                }
                WorkoutMetricsRows(workout: workout, summary: log.summary)

                if workout.recordsRoute {
                    WorkoutRouteRows(workout: workout, route: log.summary?.route, status: log.gpsStatus,
                                     allowGPS: log.allowWorkoutGPS)
                }

                if let summary = log.summary, let latest = summary.latest, !summary.recent.isEmpty {
                    let chartStart = max(workout.start, latest.time.addingTimeInterval(-300))
                    let chartEnd = max(workout.start.addingTimeInterval(1), latest.time)
                    Section("Recent heart rate") {
                        Chart {
                            ForEach(summary.recent.indices, id: \.self) { index in
                                let sample = summary.recent[index]
                                PointMark(x: .value("Time", sample.time), y: .value("Heart rate", sample.bpm))
                                    .symbolSize(10)
                                    .foregroundStyle(StrapPalette.accent)
                            }
                        }
                        .chartXScale(domain: chartStart...chartEnd)
                        .chartYScale(domain: .automatic(includesZero: false))
                        .frame(height: 130)
                        .accessibilityLabel("Recent captured heart rate during this workout")
                    }
                }
            } else {
                Section {
                    Button { choosingActivity = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: selected.kind.icon)
                                .foregroundStyle(StrapPalette.accent)
                                .font(.title2).frame(width: 28)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Activity").font(.caption).foregroundStyle(.secondary)
                                Text(selected.title).font(.title3.bold()).foregroundStyle(.primary)
                            }
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Choose a different activity")
                }

                if selected.kind.supportsGPS {
                    Section {
                        Toggle("Record GPS route", isOn: $recordRoute)
                    } footer: {
                        Text("Uses your iPhone’s location during this workout, including when the screen locks. The route saves on this device.")
                    }
                }

                Section {
                    Button("Start workout", systemImage: "play.fill") {
                        log.start(selected, recordRoute: recordRoute)
                        if log.active != nil { recordRoute = false }
                    }
                    .fontWeight(.semibold)
                    if capture.pairedName == nil {
                        Text("Pair a strap to add heart rate. Elapsed time still saves.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if selected.kind == .swimming {
                        Text("Your swim timer keeps running through Bluetooth gaps. Heart rate depends on the readings received.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                WorkoutHeartRateSettings(log: log)
            }

            if let error = log.error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if let problem = log.routeSaveProblem {
                Label(problem, systemImage: "location.slash").foregroundStyle(.secondary)
            }

            if !log.saved.isEmpty {
                Section("Saved workouts") {
                    ForEach(log.saved) { workout in
                        NavigationLink {
                            SavedWorkoutScreen(workout: workout, log: log)
                        } label: {
                            VStack(alignment: .leading) {
                                WorkoutHistoryRow(workout: workout)
                                if workout.isAutomatic {
                                    Text("Auto-detected · review").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Workouts")
        .sheet(isPresented: $choosingActivity) {
            WorkoutPicker(selection: Binding(get: { selected }, set: { selection = $0 }))
        }
        .onChange(of: selected.kind) { _, _ in recordRoute = false }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            log.resumeWorkout()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                if log.error != nil { log.resumeWorkout() }
                else if log.active != nil { log.refresh() }
            }
        }
    }
}

private struct WorkoutMetricsRows: View {
    let workout: Workout
    let summary: WorkoutSummary?

    var body: some View {
        Section("Workout stats") {
            LabeledContent("Average heart rate", value: heartRate(summary?.averageBPM))
            LabeledContent("Peak heart rate", value: heartRate(summary?.peakBPM))
            LabeledContent("Time with heart readings", value: summary.map { workoutDuration($0.measuredSeconds) } ?? "—")
            LabeledContent("Cardio strain estimate", value: summary?.strain?.formatted(
                .number.precision(.fractionLength(1))) ?? "—")
            if let summary, workout.heartRateProfile != nil {
                ForEach(1...5, id: \.self) { zone in
                    LabeledContent("Zone \(zone)", value: workoutDuration(summary.zoneSeconds[zone]))
                }
            }
            if workout.heartRateProfile == nil {
                Text("Set resting and max heart rate before your next workout to estimate strain.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("Strain uses recorded heart rate on a 0–21 scale. Gaps add no strain.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func heartRate(_ bpm: Int?) -> String { bpm.map { "\($0) bpm" } ?? "—" }
}

private struct WorkoutHeartRateSettings: View {
    @ObservedObject var log: WorkoutLog
    @State private var resting = ""
    @State private var maximum = ""

    var body: some View {
        Section {
            DisclosureGroup("Heart rate settings") {
                bpmField("Resting heart rate", value: $resting)
                bpmField("Max heart rate", value: $maximum)
                if let editedProfile, editedProfile != log.profile {
                    Button("Save for future workouts") { log.saveProfile(editedProfile) }
                } else if editedProfile == nil, !resting.isEmpty || !maximum.isEmpty {
                    Text("Enter a resting rate of 25–120 bpm and a max of 80–240 bpm, at least 20 bpm higher.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } footer: {
            if let profile = log.profile {
                Text("Strain inputs: \(profile.restingBPM) bpm resting and \(profile.maximumBPM) bpm max.")
            } else {
                Text("Add resting and max heart rate to see an estimated strain score.")
            }
        }
        .onAppear {
            resting = log.profile.map { String($0.restingBPM) } ?? ""
            maximum = log.profile.map { String($0.maximumBPM) } ?? ""
        }
    }

    private var editedProfile: WorkoutHeartRateProfile? {
        guard let restingBPM = Int(resting), let maximumBPM = Int(maximum) else { return nil }
        return WorkoutHeartRateProfile(restingBPM: restingBPM, maximumBPM: maximumBPM)
    }

    private func bpmField(_ title: String, value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: value, prompt: Text("bpm"))
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
        }
    }
}

struct SavedWorkoutScreen: View {
    let workout: Workout
    @ObservedObject var log: WorkoutLog
    @Environment(\.dismiss) private var dismiss
    @State private var summary: WorkoutSummary?
    @State private var failed = false
    @State private var discard = false

    var body: some View {
        List {
            Section {
                LabeledContent("Started", value: workout.start.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Elapsed", value: workoutDuration(workout.duration(at: workout.start)))
            }
            if workout.isAutomatic {
                Section("Detected workout") {
                    Menu("Confirm or change activity", systemImage: "checkmark.circle") {
                        Button("Gym") {
                            log.reviewDetectedWorkout(workout, as: .other, customTitle: "Gym")
                            if log.error == nil { dismiss() }
                        }
                        ForEach(WorkoutKind.allCases) { kind in
                            Button(kind.title) {
                                log.reviewDetectedWorkout(workout, as: kind)
                                if log.error == nil { dismiss() }
                            }
                        }
                    }
                    Button("Dismiss detection", role: .destructive) { discard = true }
                    if let error = log.error { Text(error).foregroundStyle(.secondary) }
                }
            }
            if workout.activity.kind == .strength {
                NavigationLink("Strength log") { StrengthScreen(workout: workout, log: log) }
            }
            WorkoutMetricsRows(workout: workout, summary: summary)
            if workout.recordsRoute {
                WorkoutRouteRows(workout: workout, route: summary?.route)
            }
            if failed {
                Button("Retry loading workout stats", action: refresh)
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle(workout.activity.title)
        .onAppear(perform: refresh)
        .confirmationDialog("Dismiss this detected workout?", isPresented: $discard) {
            Button("Dismiss workout", role: .destructive) {
                log.reviewDetectedWorkout(workout, as: nil)
                if log.error == nil { dismiss() }
            }
        }
    }

    private func refresh() {
        do {
            summary = try log.workoutSummary(workout)
            failed = false
        } catch {
            failed = true
        }
    }
}

func workoutDuration(_ seconds: TimeInterval) -> String {
    Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .hourMinuteSecond))
}

struct WorkoutHistoryRow: View {
    let workout: Workout

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: workout.activity.kind.icon)
                .foregroundStyle(StrapPalette.accent)
                .frame(width: 34, height: 34)
                .background(StrapPalette.raised, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(workout.activity.title).font(.subheadline.weight(.semibold))
                Text(workout.start, format: .dateTime.month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(workout.end == nil ? "In progress" : workoutDuration(workout.duration(at: workout.start)))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct WorkoutPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: WorkoutActivity
    @State private var search = ""
    @State private var customTitle = ""

    private var matches: [WorkoutKind] {
        WorkoutKind.allCases.filter { kind in
            kind != .other && (search.isEmpty || kind.title.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !matches.isEmpty {
                    Section("Activities") {
                        ForEach(matches) { kind in
                            Button { choose(WorkoutActivity(kind)) } label: {
                                HStack {
                                    Label(kind.title, systemImage: kind.icon)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if selection.kind == kind {
                                        Image(systemName: "checkmark").foregroundStyle(StrapPalette.accent)
                                    }
                                }
                            }
                        }
                    }
                }
                Section("Custom activity") {
                    TextField("Activity name", text: $customTitle)
                        .onSubmit(chooseCustom)
                    Button("Use custom activity", action: chooseCustom)
                        .disabled(customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .scrollContentBackground(.hidden)
            .background(StrapPalette.background)
            .searchable(text: $search, prompt: "Find an activity")
            .navigationTitle("Choose activity")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func chooseCustom() {
        let activity = WorkoutActivity(.other, customTitle: customTitle)
        if activity.customTitle != nil { choose(activity) }
    }

    private func choose(_ activity: WorkoutActivity) {
        selection = activity
        dismiss()
    }
}


struct DayStrainScreen: View {
    @ObservedObject var log: WorkoutLog
    @ObservedObject var capture: Capture
    var selectedDay: Date? = nil
    var historicalStrain: DayStrain? = nil
    @AppStorage("harvest.strainIntent") private var intent = StrainIntent.steady

    private var currentRecovery: NightRecovery? {
        guard let recovery = capture.recoveryNights.first,
              let window = capture.latestRecoveryWindow, recovery.windowEnd == window,
              Calendar.current.isDateInToday(window) else { return nil }
        return recovery
    }

    var body: some View {
        List {
            Section(selectedDay.map { $0.formatted(.dateTime.weekday(.wide).month().day()) } ??
                    (log.cycleStrain.isEmpty ? "Today" : "Current sleep cycle")) {
                if let day = selectedDay == nil ? log.displayedStrain.first : historicalStrain,
                   selectedDay == nil || day.measuredSeconds > 0 {
                    if selectedDay == nil, !log.cycleStrain.isEmpty {
                        LabeledContent("Since bedtime", value: day.day.formatted(.dateTime.weekday().hour().minute()))
                    }
                    LabeledContent("Cardio Strain", value: day.score.map { score($0) + " / 21" } ?? "—")
                    LabeledContent("Measured heart-rate time", value: workoutDuration(day.measuredSeconds))
                    ProgressView(value: day.coverage) {
                        Text("Recorded " + day.coverage.formatted(.percent.precision(.fractionLength(0))) + " of this period")
                    }
                    .tint(StrapPalette.exercise)
                    if day.score != nil {
                        ForEach(1...5, id: \.self) { zone in
                            LabeledContent("Zone \(zone)", value: workoutDuration(day.zoneSeconds[zone]))
                        }
                    }
                } else {
                    Text(selectedDay == nil ? "Waiting for saved readings." : "No Strain data saved for this day.")
                        .foregroundStyle(.secondary)
                }
                Text("Strain uses recorded heart rate across the entire day, including workouts. Gaps add no load.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if selectedDay == nil {
                strainTarget
                previousStrain
                WorkoutHeartRateSettings(log: log)
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Day Strain")
        .onAppear {
            if selectedDay == nil { log.reviewActivity(presenting: true) }
        }
    }

    private var strainTarget: some View {
        Section("Strain target") {
                Picker("Training intent", selection: $intent) {
                    ForEach(StrainIntent.allCases) { Text($0.rawValue).tag($0) }
                }
                if let recovery = currentRecovery {
                    let recent = log.displayedStrain.dropFirst().filter { $0.coverage >= 0.45 }.compactMap(\.score)
                    let target = intent.target(recovery: recovery.score, recent: recent)
                    LabeledContent("Estimated target", value: score(target.lowerBound) + "–" + score(target.upperBound))
                } else {
                    Text("A current Recovery score is needed to estimate a target.").foregroundStyle(.secondary)
                }
        }
    }

    @ViewBuilder
    private var previousStrain: some View {
        if log.displayedStrain.count > 1 {
                Section(log.cycleStrain.isEmpty ? "Previous days" : "Previous sleep cycles") {
                    ForEach(log.displayedStrain.dropFirst()) { day in
                        LabeledContent {
                            Text(day.score.map(score) ?? "—").monospacedDigit()
                        } label: {
                            VStack(alignment: .leading) {
                                Text(day.day, format: .dateTime.weekday().month().day())
                                Text(workoutDuration(day.measuredSeconds) + " recorded")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
        }
    }

    private func score(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }
}
