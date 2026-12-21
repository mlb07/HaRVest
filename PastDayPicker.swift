import SwiftUI

/// A drop-down of past days with the chosen day’s details underneath.
struct PastDayPicker<Entry: Identifiable, Details: View>: View where Entry.ID == Date {
    let title: String
    let entries: [Entry]
    @ViewBuilder let details: (Entry) -> Details
    @State private var selected: Date?

    var body: some View {
        if let entry = entries.first(where: { $0.id == selected }) ?? entries.first {
            Picker(title, selection: Binding(get: { entry.id }, set: { selected = $0 })) {
                ForEach(entries) { item in
                    Text(item.id, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day()).tag(item.id)
                }
            }
            .pickerStyle(.menu)
            details(entry)
        }
    }
}
