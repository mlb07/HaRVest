import Charts
import SwiftUI

/// What the saved battery readings say about the current charge.
struct BatteryTrend: Equatable {
    /// The reading the current charge started from.
    let start: StrapBatteryReading
    let last: StrapBatteryReading
    /// Percent used per day, once there is enough of a drop to measure.
    let perDay: Double?

    var daysLeft: Double? { perDay.map { Double(last.percent) / $0 } }

    init?(_ readings: [StrapBatteryReading]) {
        guard var start = readings.first, let last = readings.last else { return nil }
        var low = start.percent
        for reading in readings {
            // Readings can wobble by a point or two, so only a clear rise counts as charging.
            if reading.percent >= low + 3 {
                start = reading
                low = reading.percent
            } else {
                low = min(low, reading.percent)
                if reading.percent >= start.percent { start = reading }
            }
        }
        self.start = start
        self.last = last
        let days = last.checkedAt.timeIntervalSince(start.checkedAt) / 86_400
        let used = start.percent - last.percent
        perDay = days >= 0.25 && used >= 3 ? Double(used) / days : nil
    }
}

/// Neighbouring readings, split where the strap wasn't heard from for two hours.
struct BatteryStretch: Identifiable, Equatable {
    let id: Int
    var readings: [StrapBatteryReading]

    static func split(_ readings: [StrapBatteryReading]) -> [Self] {
        var stretches: [Self] = []
        for reading in readings {
            if let before = stretches.last?.readings.last, reading.checkedAt.timeIntervalSince(before.checkedAt) <= 7_200 {
                stretches[stretches.count - 1].readings.append(reading)
            } else {
                stretches.append(.init(id: stretches.count, readings: [reading]))
            }
        }
        return stretches.map { .init(id: $0.id, readings: thinned($0.readings)) }
    }

    /// Drops the middle of a level run, which draws the same line.
    private static func thinned(_ readings: [StrapBatteryReading]) -> [StrapBatteryReading] {
        readings.enumerated().filter { index, reading in
            index == 0 || index == readings.count - 1 || readings[index - 1].percent != reading.percent ||
                readings[index + 1].percent != reading.percent
        }.map(\.element)
    }
}

struct BatteryScreen: View {
    @ObservedObject var capture: Capture
    @State private var range = Range.week
    @State private var readings: [StrapBatteryReading] = []
    @State private var failed = false

    enum Range: String, CaseIterable, Identifiable {
        case day = "24 hours", week = "7 days", month = "30 days"
        var id: Self { self }
        var length: TimeInterval { switch self { case .day: 86_400; case .week: 7 * 86_400; case .month: 30 * 86_400 } }
    }

    var body: some View {
        List {
            Section { current }
            Section("Battery level") {
                Picker("Time shown", selection: $range) { ForEach(Range.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
                chart
            }
            if let trend = BatteryTrend(readings) { charge(trend) }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Strap battery")
        .task(id: capture.batteryReading) { load() }
    }

    @ViewBuilder
    private var current: some View {
        if let battery = capture.batteryReading {
            LabeledContent("Last reported", value: "\(battery.percent)%").font(.headline)
            Text("Checked \(battery.checkedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Text("Waiting for the strap’s battery reading").foregroundStyle(.secondary)
        }
        Button(capture.refreshingBattery ? "Checking battery…" : "Refresh battery",
               systemImage: "arrow.clockwise", action: capture.refreshBattery)
            .disabled(!capture.connected || capture.refreshingBattery)
        if let message = capture.batteryMessage { Text(message).font(.footnote).foregroundStyle(.secondary) }
    }

    @ViewBuilder
    private var chart: some View {
        let end = Date.now, start = end.addingTimeInterval(-range.length)
        let shown = readings.filter { $0.checkedAt >= start && $0.checkedAt <= end }
        if shown.isEmpty {
            Text(failed ? "The saved battery levels couldn’t be loaded." : "No battery levels saved in this period yet.")
                .foregroundStyle(.secondary)
        } else {
            Chart(BatteryStretch.split(shown)) { stretch in
                ForEach(stretch.readings, id: \.checkedAt) { reading in
                    if stretch.readings.count == 1 {
                        PointMark(x: .value("Time", reading.checkedAt), y: .value("Battery", reading.percent)).symbolSize(20)
                    } else {
                        LineMark(x: .value("Time", reading.checkedAt), y: .value("Battery", reading.percent),
                                 series: .value("Stretch", stretch.id))
                    }
                }
                .foregroundStyle(StrapPalette.accent)
            }
            .chartXScale(domain: start...end)
            .chartYScale(domain: 0...100)
            .chartYAxis {
                AxisMarks(values: [0, 25, 50, 75, 100]) { value in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    AxisValueLabel { if let level = value.as(Int.self) { Text("\(level)%") } }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    if range == .day { AxisValueLabel(format: .dateTime.hour()) }
                    else { AxisValueLabel(format: .dateTime.month(.abbreviated).day()) }
                }
            }
            .frame(height: 220)
            .padding(.vertical, 6)
            .accessibilityLabel("Strap battery level over the last \(range.rawValue)")
            Text("Gaps are times the strap wasn’t connected.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func charge(_ trend: BatteryTrend) -> some View {
        Section("This charge") {
            LabeledContent("Started at", value: "\(trend.start.percent)%, " +
                trend.start.checkedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
            if let perDay = trend.perDay, let left = trend.daysLeft {
                LabeledContent("Used per day", value: "About \(Int(perDay.rounded()))%")
                LabeledContent("Left at this rate", value: left >= 2 ? "About \(left.formatted(.number.precision(.fractionLength(1)))) days"
                                                                     : "About \(Int((left * 24).rounded())) hours")
            } else {
                Text("The drain rate appears after 6 hours and a 3% drop.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func load() {
        do {
            readings = try capture.batteryHistory(since: .now.addingTimeInterval(-Range.month.length))
            failed = false
        } catch { failed = true }
    }
}
