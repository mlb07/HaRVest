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
                if let reading = capture.vitals?.breathing {
                    LabeledContent("Last analysis saved",
                                   value: reading.at.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                } else {
                    Text("Breathing rate pending")
                        .foregroundStyle(.secondary)
                }
                Text("The app checks beat timing for breathing patterns and saves candidate analyses. A live rate is still being validated.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .listRowBackground(StrapPalette.panel)

            Section("Skin temperature") {
                if let thermal = capture.vitals?.temperatureEvent {
                    LabeledContent("Last raw packet",
                                   value: thermal.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                } else {
                    Text("No matching live temperature event saved yet")
                        .foregroundStyle(.secondary)
                }
                Text("Matching temperature events save automatically. A skin temperature in degrees still needs verification.")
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
