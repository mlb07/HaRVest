import Charts
import SwiftUI

struct VitalsScreen: View {
    @ObservedObject var capture: Capture

    var body: some View {
        List {
            Section {
                if let coverage = capture.recentSensorCoverage {
                    if let lastPulse = coverage.lastPulse {
                        LabeledContent("Latest heart reading", value: lastPulse.formatted(.dateTime.hour().minute().second()))
                    }
                } else {
                    Text("Waiting for live readings").foregroundStyle(.secondary)
                }
            } header: {
                Text("Live signal · last 5 min")
            }
            .listRowBackground(StrapPalette.panel)

            Section("Breathing rate") {
                if let night = capture.sleepNights.first(where: { $0.detail?.breathingRate != nil }),
                   let rate = night.detail?.breathingRate {
                    LabeledContent("Asleep, \(night.wake.formatted(.dateTime.month(.abbreviated).day()))",
                                   value: String(format: "%.1f a minute", rate))
                } else {
                    Text("Shown after a night of sleep")
                        .foregroundStyle(.secondary)
                }
                Text("Breathing gently speeds and slows the pulse. The app follows that rhythm through the night.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .listRowBackground(StrapPalette.panel)

            Section("Skin temperature") {
                if let night = capture.skinTemperatures.first {
                    LabeledContent("Asleep, \(night.windowEnd.formatted(.dateTime.month(.abbreviated).day()))",
                                   value: skinTemperatureLabel(night))
                    let raised = capture.unusualSignals(on: night.windowEnd)
                    if !raised.isEmpty {
                        Label(NightSignals.summary(raised), systemImage: "exclamationmark.circle")
                        Text("More than one signal is away from your usual. Getting sick, alcohol, a warm room or a hard day can all do this. It is not a diagnosis.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if capture.advanceStrapHistory {
                    Text("Shown after a night of sleep, once the strap has sent its stored records")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Turn on Continue past the first batch under Device")
                        .foregroundStyle(.secondary)
                }
                let trend = capture.skinTemperatures.prefix(30).filter { $0.change != nil }
                if trend.count > 1 { SkinTemperatureChart(nights: trend) }
                Text("Compared with your own last 28 nights on the same strap. The strap keeps skin temperature in its stored records and doesn’t send it live.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .listRowBackground(StrapPalette.panel)

            Section("Blood oxygen") {
                if let optical = capture.vitals?.opticalSignal {
                    LabeledContent("Last optical capture",
                                   value: optical.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                } else {
                    Text("No optical samples saved yet")
                        .foregroundStyle(.secondary)
                }
                if let slots = capture.vitals?.populatedOpticalSlots {
                    LabeledContent("Populated signal slots", value: "\(slots) of 3")
                }
                Toggle("Collect optical samples", isOn: Binding(
                    get: { capture.opticalSamplingEnabled }, set: { capture.setOpticalSampling($0) }
                ))
                Text("The app keeps short optical captures for analysis. The signal does not yet give a verified blood oxygen percentage.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .listRowBackground(StrapPalette.panel)
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Signal & Vitals")
        .onAppear { capture.refreshHistory() }
    }
}

/// The change from usual on each night, around a line at zero.
private struct SkinTemperatureChart: View {
    let nights: [NightSkinTemperature]
    private let fahrenheit = Locale.current.measurementSystem == .us

    var body: some View {
        let points = nights.map { (night: $0.windowEnd, change: ($0.change ?? 0) * (fahrenheit ? 1.8 : 1)) }
        // Ordinary nights should look ordinary, so the scale never zooms in further than this.
        let reach = max(fahrenheit ? 2 : 1, (points.map { abs($0.change) }.max() ?? 0) * 1.1)
        Chart {
            RuleMark(y: .value("Usual", 0)).foregroundStyle(.secondary.opacity(0.5))
            ForEach(points, id: \.night) { point in
                PointMark(x: .value("Night", point.night), y: .value("Change", point.change))
                    .foregroundStyle(StrapPalette.accent)
                    .symbolSize(42)
            }
        }
        .chartYScale(domain: -reach...reach)
        .frame(height: 140)
        .accessibilityLabel("Skin temperature change from usual on each night, in degrees \(fahrenheit ? "Fahrenheit" : "Celsius")")
    }
}

func skinTemperatureLabel(_ night: NightSkinTemperature, fahrenheit: Bool = Locale.current.measurementSystem == .us) -> String {
    guard let change = night.change else {
        return "Learning your usual · \(night.earlierNights) of \(SkinTemperature.nightsForUsual) nights"
    }
    let shown = ((fahrenheit ? change * 1.8 : change) * 10).rounded() / 10
    if shown == 0 { return "Same as usual" }
    return String(format: "%+.1f %@ from usual", shown, fahrenheit ? "°F" : "°C")
}
