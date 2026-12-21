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
                         "Recent HRV pending.")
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
                    ForEach(capture.hrvNights.prefix(14)) { hrv in
                        LabeledContent(hrv.windowEnd.formatted(.dateTime.month(.abbreviated).day()),
                                       value: Self.display(hrv.milliseconds))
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
                if !capture.recoveryNights.isEmpty {
                    Section("Estimates from your strap") {
                        ForEach(capture.recoveryNights.prefix(14)) { entry in
                            LabeledContent(entry.windowEnd.formatted(.dateTime.month().day()),
                                           value: "\(Int(entry.score.rounded())) / 100")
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

    private var latestNight: some View {
        Section(selectedDay.map { $0.formatted(.dateTime.weekday(.wide).month().day()) } ?? "Latest overnight estimate") {
            if capture.recoveryError {
                Text("Recovery history couldn’t be loaded.")
            } else if let latest = selectedDay ?? capture.latestRecoveryWindow,
                      let night = capture.recoveryNights.first(where: {
                          Calendar.current.isDate($0.windowEnd, inSameDayAs: latest)
                      }) ?? historicalRecovery {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(Int(night.score.rounded()))")
                        .font(.system(size: 52, weight: .semibold, design: .rounded))
                        .foregroundStyle(StrapPalette.accent)
                        .accessibilityLabel("Recovery estimate \(Int(night.score.rounded())) out of 100")
                    Text(night.windowEnd, format: .dateTime.weekday().month().day())
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if let sleep = night.sleepMinutes {
                    LabeledContent("Estimated sleep used", value: "\(Int(sleep) / 60) hr \(Int(sleep) % 60) min")
                }
                LabeledContent("Resting heart rate estimate", value: "\(Int(night.restingHeartRate.rounded())) bpm")
            } else {
                Text(selectedDay == nil ? "Not enough overnight data yet" : "No Recovery estimate saved for this day")
                    .font(.headline)
            }
        }
    }

}
