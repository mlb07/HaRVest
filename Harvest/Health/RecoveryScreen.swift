import Charts
import SwiftUI

struct HRVScreen: View {
    @ObservedObject var capture: Capture
    @Environment(\.scenePhase) private var scenePhase
    @State private var recent: RecentHRV?
    @State private var recentUnavailable = false

    var body: some View {
        List {
            Section("Overnight HRV") {
                if let hrv = capture.hrvNights.first {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(Self.display(hrv.milliseconds))
                            .font(.system(.largeTitle, design: .rounded).bold())
                            .foregroundStyle(StrapPalette.accent)
                        Text(hrv.windowEnd, format: .dateTime.weekday().month().day())
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else { Text("Overnight HRV pending").foregroundStyle(.secondary) }
            }

            Section("Recent 5-minute HRV") {
                if let recent {
                    LabeledContent("Latest usable window", value: Self.display(recent.milliseconds))
                    LabeledContent("Window ended", value: recent.end.formatted(.dateTime.hour().minute()))
                } else {
                    Text(recentUnavailable ? "Recent HRV unavailable." :
                         "No steady pulse in the last 30 minutes. Moving the wrist hides it.")
                        .foregroundStyle(.secondary)
                }
                Text("This short reading uses RMSSD. Recovery uses the overnight estimate.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if !capture.hrvNights.isEmpty {
                Section("Overnight trend") {
                    Chart(Array(capture.hrvNights.prefix(30).reversed())) { night in
                        PointMark(x: .value("Night", night.windowEnd), y: .value("HRV in ms", night.milliseconds))
                            .foregroundStyle(StrapPalette.accent)
                            .symbolSize(42)
                    }
                    .chartYScale(domain: .automatic(includesZero: false))
                    .frame(height: 140)
                    .accessibilityLabel("Measured overnight heart rate variability in milliseconds")
                    PastDayPicker(title: "Past night", entries: Array(capture.hrvNights.dropFirst())) { hrv in
                        LabeledContent("Overnight HRV", value: Self.display(hrv.milliseconds))
                    }
                }
            }

        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Heart rate variability")
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            capture.refreshHistory()
            while !Task.isCancelled {
                refreshRecent()
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
            }
        }
        .refreshable {
            capture.refreshHistory()
            refreshRecent()
        }
    }

    private func refreshRecent() {
        do {
            recent = try capture.latestLiveHRV()
            recentUnavailable = false
        } catch {
            recentUnavailable = true
        }
    }

    static func display(_ milliseconds: Double) -> String {
        "\(milliseconds.formatted(.number.precision(.fractionLength(0)))) ms"
    }
}

struct RecoveryScreen: View {
    @ObservedObject var capture: Capture
    var selectedDay: Date? = nil
    var historicalRecovery: NightRecovery? = nil
    var historicalHRV: Double? = nil

    var body: some View {
        List {
            if capture.recoveryProfile != nil || !capture.recoveryNights.isEmpty || historicalRecovery != nil {
                latestNight
                if let selectedDay {
                    let hrv = capture.hrvNights.first { Calendar.current.isDate($0.windowEnd, inSameDayAs: selectedDay) }
                    LabeledContent("Heart rate variability",
                                   value: (hrv?.milliseconds ?? historicalHRV).map(HRVScreen.display) ?? "—")
                } else {
                    NavigationLink { HRVScreen(capture: capture) } label: {
                        LabeledContent("Heart rate variability",
                                       value: capture.currentOvernightHRV.map(HRVScreen.display) ?? "—")
                    }
                }
                if !pastNights.isEmpty {
                    Section("Past nights") {
                        PastDayPicker(title: "Night", entries: pastNights) { night in
                            LabeledContent("Recovery", value: "\(Int(night.score.rounded())) / 100")
                            measurements(night)
                        }
                    }
                }
            } else {
                ContentUnavailableView("Recovery isn’t set up", systemImage: "heart.text.clipboard",
                                       description: Text("This build has no personal Recovery profile."))
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Recovery")
        .onAppear { capture.refreshHistory() }
    }

    private var shownNight: NightRecovery? {
        guard let day = selectedDay ?? capture.latestRecoveryWindow else { return nil }
        return capture.recoveryNights.first { Calendar.current.isDate($0.windowEnd, inSameDayAs: day) } ?? historicalRecovery
    }

    /// Every saved night except the one at the top of the screen.
    private var pastNights: [NightRecovery] {
        let shown = shownNight?.id
        return capture.recoveryNights.filter { $0.id != shown }
    }

    @ViewBuilder
    private func measurements(_ night: NightRecovery) -> some View {
        if let sleep = night.sleepMinutes {
            LabeledContent("Estimated sleep used", value: "\(Int(sleep) / 60) hr \(Int(sleep) % 60) min")
        }
        LabeledContent("Resting heart rate estimate", value: "\(Int(night.restingHeartRate.rounded())) bpm")
    }

    private var latestNight: some View {
        Section(selectedDay.map { $0.formatted(.dateTime.weekday(.wide).month().day()) } ?? "Latest overnight estimate") {
            if capture.recoveryError {
                Text("Recovery history couldn’t be loaded.")
            } else if let night = shownNight {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(Int(night.score.rounded()))")
                        .font(.system(size: 52, weight: .semibold, design: .rounded))
                        .foregroundStyle(StrapPalette.accent)
                        .accessibilityLabel("Recovery estimate \(Int(night.score.rounded())) out of 100")
                    Text(night.windowEnd, format: .dateTime.weekday().month().day())
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                measurements(night)
            } else {
                Text(selectedDay == nil ? "Not enough overnight data yet" : "No Recovery estimate saved for this day")
                    .font(.headline)
            }
        }
    }

}
