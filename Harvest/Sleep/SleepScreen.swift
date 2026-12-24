import Charts
import SwiftUI

struct SleepScreen: View {
    @ObservedObject var capture: Capture
    @ObservedObject var log: WorkoutLog
    var selectedDay: Date? = nil
    var historicalNight: NightSleep? = nil
    @State private var addingNap = false
    @State private var napStart = Date.now.addingTimeInterval(-30 * 60)
    @State private var napEnd = Date.now
    @State private var dismissingNap: SleepNap?
    @State private var adjustingSleep: NightSleep?
    @State private var sleepStart = Date.now
    @State private var sleepEnd = Date.now

    private var latest: NightSleep? {
        guard let window = selectedDay ?? capture.latestRecoveryWindow else { return nil }
        return capture.sleepNights.first { Calendar.current.isDate($0.endOfWindow, inSameDayAs: window) } ?? historicalNight
    }

    private var wakeTime: Binding<Date> {
        Binding {
            let minute = capture.wakeTargetMinute
            return Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: .now) ?? .now
        } set: { capture.setWakeTarget($0) }
    }

    var body: some View {
        List {
            Section(selectedDay.map { $0.formatted(.dateTime.weekday(.wide).month().day()) } ?? "Latest night") {
                if let latest {
                    NavigationLink {
                        nightDetail(latest)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(sleepDuration(latest.asleepMinutes))
                                    .font(.system(.title, design: .rounded).bold()).foregroundStyle(StrapPalette.sleep)
                                Text(latest.endOfWindow, format: .dateTime.weekday().month().day())
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let score = performance(latest)?.score {
                                Text(percent(score)).font(.title3.monospacedDigit())
                            }
                        }
                    }
                    if latest.isPartial {
                        Label("Partial overnight coverage", systemImage: "waveform.path")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(selectedDay == nil ? "Waiting for an overnight sleep estimate" : "No sleep estimate saved for this day")
                        .foregroundStyle(.secondary)
                }
                if selectedDay == nil {
                    NavigationLink("Overnight collection") { collectionDetail }
                }
            }

            Section("Sleep Planner") {
                DatePicker("Target wake time", selection: wakeTime, displayedComponents: .hourAndMinute)
                if let plan = SleepPlanner.plan(now: .now, wakeMinute: capture.wakeTargetMinute,
                    nights: capture.sleepNights, naps: capture.sleepNaps, strain: log.dayStrain.first,
                    profile: capture.recoveryProfile) {
                    LabeledContent("Estimated sleep need", value: sleepDuration(plan.need))
                    LabeledContent("Suggested bedtime", value: plan.bedtime.formatted(.dateTime.hour().minute()))
                    LabeledContent("Baseline", value: sleepDuration(plan.baseline))
                    LabeledContent("Recent sleep debt", value: plan.debt.map(sleepDuration) ?? "Awaiting history")
                    LabeledContent("Added for today’s Strain", value: plan.strainMinutes.map(sleepDuration) ?? "Awaiting coverage")
                    LabeledContent("Nap credit", value: sleepDuration(plan.napMinutes))
                }
                NavigationLink("Sleep Need comparison") { sleepNeedComparison }
                NavigationLink("Wrist alarm") { StrapAlarmScreen(capture: capture) }
            }

            Section("Naps") {
                ForEach(capture.sleepNaps.prefix(5)) { nap in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(sleepDuration(nap.asleepMinutes))
                            Text(nap.start.formatted(.dateTime.month().day().hour().minute()) +
                                 (nap.isManual ? " · Logged" : " · Detected"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { dismissingNap = nap } label: {
                            Image(systemName: "trash").accessibilityLabel("Remove nap")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button("Log a nap", systemImage: "plus") {
                    napEnd = .now
                    napStart = napEnd.addingTimeInterval(-30 * 60)
                    addingNap = true
                }
                if let error = capture.sleepEditError { Text(error).foregroundStyle(.secondary) }
            }

            let pastNights = capture.sleepNights.filter { $0.id != latest?.id }
            if !pastNights.isEmpty {
                Section("Past nights") {
                    PastDayPicker(title: "Night", entries: pastNights) { night in
                        NavigationLink { nightDetail(night) } label: {
                            LabeledContent("Asleep",
                                           value: sleepDuration(night.asleepMinutes) + (night.isPartial ? " · Partial" : ""))
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Sleep")
        .onAppear {
            capture.refreshHistory()
            log.reviewActivity(presenting: true)
        }
        .sheet(isPresented: $addingNap) { napEditor }
        .sheet(item: $adjustingSleep) { sleepEditor($0) }
        .confirmationDialog("Remove this nap?", isPresented: Binding(
            get: { dismissingNap != nil }, set: { if !$0 { dismissingNap = nil } }
        ), presenting: dismissingNap) { nap in
            Button("Remove nap", role: .destructive) { capture.dismissNap(nap) }
        }
    }

    private var napEditor: some View {
        NavigationStack {
            Form {
                DatePicker("Started", selection: $napStart, in: ...napEnd)
                DatePicker("Ended", selection: $napEnd, in: napStart...Date.now)
                Text("Choose the time you were asleep, from 5 minutes to 2½ hours.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("Log a nap")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { addingNap = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        capture.saveManualNap(start: napStart, end: napEnd)
                        if capture.sleepEditError == nil { addingNap = false }
                    }
                    .disabled(!(300...9_000).contains(napEnd.timeIntervalSince(napStart)))
                }
            }
        }
    }

    private func nightDetail(_ selected: NightSleep) -> some View {
        let night = capture.sleepNights.first { $0.id == selected.id } ?? selected
        return List {
            Section("Timing") {
                LabeledContent("Asleep estimate", value: sleepDuration(night.asleepMinutes))
                LabeledContent("Sleep detected from", value: night.onset.formatted(.dateTime.hour().minute()))
                LabeledContent("Sleep detected until", value: night.wake.formatted(.dateTime.hour().minute()))
                if night.detail?.estimatedFromHeartRateOnly == true {
                    LabeledContent("Sleep estimate", value: "Includes heart-rate-only periods")
                }
                LabeledContent("Detected sleep window", value: sleepDuration(night.asleepMinutes + night.awakeMinutes + night.unknownMinutes))
                LabeledContent("Active or awake", value: sleepDuration(night.awakeMinutes))
                LabeledContent("Missing data", value: sleepDuration(night.unknownMinutes))
                Button("Adjust sleep window", systemImage: "pencil") {
                    sleepStart = night.onset
                    sleepEnd = night.wake
                    adjustingSleep = night
                }
                if night.detail?.manualTiming == true {
                    Button("Use automatically detected window") { capture.editSleep(night, start: nil, end: nil) }
                }
                if night.uncertainTiming {
                    Text("Readings near the start or end were sparse.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let detail = night.detail {
                Section("Estimated sleep stages") {
                    SleepTimeline(night: night, detail: detail)
                    ForEach(SleepPhase.allCases) { phase in
                        let minutes = detail.minutes(of: phase)
                        if minutes > 0 {
                            LabeledContent(phase.title, value: sleepDuration(minutes))
                        }
                    }
                    Text("Sleep stages are estimated from wrist motion and heart rate.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Breathing") {
                    LabeledContent("Breathing rate", value: detail.breathingRate.map { String(format: "%.1f a minute", $0) } ?? "Not clear enough")
                }
                if let skin = capture.skinTemperatures.first(where: { $0.windowEnd == night.endOfWindow }) {
                    Section("Skin temperature") {
                        LabeledContent("Change", value: skinTemperatureLabel(skin))
                    }
                }
                Section("Disturbances") {
                    LabeledContent("Estimated awakenings", value: "\(detail.disturbances)")
                    LabeledContent("Elevated sleeping pulse", value: detail.elevatedPulseMinutes.map(sleepDuration) ?? "Awaiting coverage")
                }
            }
            Section("Sleep Performance") {
                if let result = performance(night) {
                    LabeledContent("Performance", value: result.score.map(percent) ?? "Building baseline")
                    LabeledContent("Sleep sufficiency", value: percent(result.sufficiency))
                    LabeledContent("Sleep window efficiency", value: percent(result.efficiency))
                    LabeledContent("Sleep consistency", value: result.consistency.map(percent) ?? "Needs 4 prior nights")
                    LabeledContent("Low overnight arousal", value: result.lowArousal.map(percent) ?? "Awaiting coverage")
                } else {
                    Text("This night needs more complete coverage for Sleep Performance.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle(night.endOfWindow.formatted(.dateTime.month(.abbreviated).day()))
    }

    private func sleepEditor(_ night: NightSleep) -> some View {
        let lastEditable = min(Date.now, night.endOfWindow.addingTimeInterval(RecoveryMath.lateWakeLimit))
        return NavigationStack {
            Form {
                DatePicker("Started", selection: $sleepStart,
                           in: night.endOfWindow.addingTimeInterval(-RecoveryMath.nightLength)...sleepEnd)
                DatePicker("Ended", selection: $sleepEnd, in: sleepStart...lastEditable)
                Text("Duration and stages will be recalculated from readings in this window.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let error = capture.sleepEditError { Text(error).foregroundStyle(.secondary) }
            }
            .navigationTitle("Sleep window")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { adjustingSleep = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        capture.editSleep(night, start: sleepStart, end: sleepEnd)
                        if capture.sleepEditError == nil { adjustingSleep = nil }
                    }
                    .disabled(sleepEnd.timeIntervalSince(sleepStart) < 3_600)
                }
            }
        }
    }

    private var sleepNeedComparison: some View {
        List {
            Section("Latest night") {
                Text(capture.sleepNeedComparisonStatus.message)
                    .foregroundStyle(.secondary)
                Text("HaRVest compares both models using the same recorded sleep, naps, and Strain between bedtimes. The regular Sleep Planner still uses its current model.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !capture.sleepNeedComparisons.isEmpty {
                Section("Saved comparisons") {
                    PastDayPicker(title: "Night", entries: capture.sleepNeedComparisons) { night in
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent("Current model", value: sleepDuration(night.currentMinutes))
                            LabeledContent("Calibrated model", value: sleepDuration(night.candidateMinutes))
                            let coverage = night.strainSeconds / night.cycleSeconds
                            Text("\(night.priorNights) previous nights · " + percent(coverage) + " cycle heart coverage")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Sleep Need comparison")
    }

    private var collectionDetail: some View {
        List {
            if let audit = capture.overnightCapture {
                Section(audit.window.end.formatted(.dateTime.weekday().month().day())) {
                    LabeledContent("Longest gap between live readings", value: audit.longestLiveGap.map {
                        $0.duration >= 60 ? sleepDuration(Int($0.duration / 60)) : "\(Int($0.duration.rounded())) sec"
                    } ?? "—")
                    if let gap = audit.longestLiveGap, gap.duration >= 45 {
                        LabeledContent("Gap time", value: (gap.start..<gap.end).formatted(.interval.hour().minute().second()))
                    }
                    LabeledContent("Heart stream restart requests", value: "\(audit.heartStreamRestarts)")
                    LabeledContent("Disconnects", value: "\(audit.strapDrops)")
                    LabeledContent("Reconnects", value: "\(audit.strapReconnects)")
                }
            } else {
                Text("Waiting for a completed overnight window.").foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Overnight collection")
    }

    private func performance(_ night: NightSleep) -> SleepPerformance? {
        SleepPlanner.performance(night, prior: capture.sleepNights, naps: capture.sleepNaps,
                                 dayStrain: log.dayStrain, profile: capture.recoveryProfile)
    }

    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }
}

private struct SleepTimeline: View {
    let night: NightSleep
    let detail: SleepDetail

    var body: some View {
        Chart(detail.phases) { run in
            let start = night.onset.addingTimeInterval(Double(run.offset) * 60)
            let end = start.addingTimeInterval(Double(run.minutes) * 60)
            BarMark(xStart: .value("Start", start), xEnd: .value("End", end),
                    y: .value("Stage", run.phase.title), height: 10)
                .foregroundStyle(tint(run.phase))
                .accessibilityHidden(true)
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) {
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .chartYScale(domain: SleepPhase.allCases.map(\.title))
        .frame(height: 170)
        .accessibilityLabel("Estimated sleep-stage timeline. Stage durations follow.")
    }

    private func tint(_ phase: SleepPhase) -> Color {
        switch phase {
        case .awake: StrapPalette.exercise
        case .light: StrapPalette.sleep
        case .deep: .indigo
        case .rem: .pink
        case .asleep: StrapPalette.accent
        case .unknown: .gray
        }
    }
}

private func sleepDuration(_ minutes: Int) -> String {
    if minutes < 60 { return "\(minutes) min" }
    return "\(minutes / 60) hr \(minutes % 60) min"
}


struct ImportedHistoryScreen: View {
    let profile: RecoveryProfile

    var body: some View {
        List {
            NavigationLink("Recovery and HRV") {
                List(profile.history.reversed()) { night in
                    Section(night.day) {
                        LabeledContent("Recovery", value: "\(night.score)%")
                        LabeledContent("HRV", value: HRVScreen.display(night.hrv))
                        LabeledContent("Resting heart rate", value: "\(Int(night.restingHeartRate.rounded())) bpm")
                    }
                }
                .navigationTitle("Imported Recovery")
            }
            if let archive = profile.sleepArchive, !archive.isEmpty {
                NavigationLink {
                    List(archive.reversed()) { night in
                        NavigationLink {
                            archiveDetail(night)
                        } label: {
                            LabeledContent(night.start.formatted(.dateTime.month().day()),
                                         value: sleepDuration(Int(night.minutes.rounded())) + (night.isNap ? " · Nap" : ""))
                        }
                    }
                    .navigationTitle("Imported sleep history")
                } label: {
                    LabeledContent("Imported sleep history", value: "\(archive.count) sessions")
                }
            } else {
                NavigationLink {
                    List(profile.history.reversed()) { entry in
                        LabeledContent(entry.day, value: sleepDuration(Int(entry.sleepMinutes.rounded())))
                    }
                    .navigationTitle("Imported sleep history")
                } label: {
                    LabeledContent("Imported sleep history", value: "\(profile.history.count) nights")
                }
            }

            if let journal = profile.journalArchive, !journal.isEmpty {
                NavigationLink("Journal answers") {
                    List(Array(journal.reversed().enumerated()), id: \.offset) { _, answer in
                        LabeledContent(answer.habit, value: answer.day + " · " + (answer.answer ? "Yes" : "No"))
                    }
                    .navigationTitle("Imported journal")
                }
            }
        }
        .navigationTitle("Imported history")
    }

    private func sleepDuration(_ minutes: Int) -> String { "\(minutes / 60) hr \(minutes % 60) min" }

    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }

    private func archiveDetail(_ entry: RecoveryProfile.SleepArchive) -> some View {
        List {
            LabeledContent("Asleep", value: sleepDuration(Int(entry.minutes.rounded())))
            ForEach(Array([("Light", entry.light), ("Deep", entry.deep), ("REM", entry.rem), ("Awake", entry.awake),
                           ("Sleep need", entry.need), ("Sleep debt", entry.debt)].enumerated()), id: \.offset) { _, row in
                if let value = row.1 { LabeledContent(row.0, value: sleepDuration(Int(value.rounded()))) }
            }
            if let efficiency = entry.efficiency { LabeledContent("Efficiency", value: percent(efficiency / 100)) }
            if let consistency = entry.consistency { LabeledContent("Consistency", value: percent(consistency / 100)) }
            if let score = entry.performance { LabeledContent("Performance", value: percent(score / 100)) }
        }
        .navigationTitle(entry.start.formatted(.dateTime.month(.abbreviated).day()))
    }

}
