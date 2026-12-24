import Foundation
import SwiftUI

enum StrapAlarmPacket {
    static func seconds(_ date: Date) -> [UInt8]? {
        guard let value = UInt32(exactly: date.timeIntervalSince1970.rounded(.down)) else { return nil }
        return (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    static func clock(_ date: Date) -> [UInt8]? { seconds(date).map { $0 + [0, 0, 0, 0, 0] } }
    static func alarm(_ date: Date) -> [UInt8]? { seconds(date).map { [1] + $0 + [0, 0, 0, 0] } }

    static func confirms(_ expected: Date, frame: [UInt8]) -> Bool {
        guard let epoch = seconds(expected), frame.count >= 13, frame[4] == 0x24, frame[6] == 67, frame[8] == 1 else { return false }
        let end = Int(frame[1]) | Int(frame[2]) << 8
        guard end + 4 <= frame.count, end >= 13 else { return false }
        let payload = frame[9..<end]
        return payload.starts(with: [1] + epoch) || payload.starts(with: epoch)
    }
}

struct StrapAlarmScreen: View {
    @ObservedObject var capture: Capture
    @State private var time = Date.now.addingTimeInterval(8 * 3600)

    var body: some View {
        List {
            Section {
                DatePicker("Wake time", selection: $time, in: Date.now.addingTimeInterval(60)...Date.now.addingTimeInterval(48 * 3600))
                Button("Set wrist alarm") { capture.setWristAlarm(at: time) }
                    .disabled(!capture.collecting || capture.alarmBusy)
                Button("Test vibration") { capture.testWristAlarm() }
                    .disabled(!capture.collecting || capture.alarmBusy)
                if let requested = capture.requestedWristAlarm {
                    LabeledContent("Last time sent", value: requested.formatted(.dateTime.weekday().hour().minute()))
                    Button("Cancel wrist alarm", role: .destructive) { capture.cancelWristAlarm() }
                        .disabled(!capture.collecting || capture.alarmBusy)
                }
                if let fired = capture.lastWristVibration {
                    LabeledContent("Last vibration reported by strap", value: fired.formatted(.dateTime.weekday().hour().minute()))
                }
                if let message = capture.alarmMessage {
                    Text(message).foregroundStyle(.secondary)
                }
            } header: {
                Text("Fixed-time wrist alarm")
            } footer: {
                Text("Uses the 4.0’s own clock. Keep a phone alarm until you’ve verified a scheduled vibration on your strap.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Wrist alarm")
    }
}
