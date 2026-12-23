import Foundation
import SwiftUI

struct StrengthSet: Codable, Identifiable {
    var id = UUID()
    let exercise: String
    let reps: Int
    let kilograms: Double
    let recorded: Date

    var volume: Double { Double(reps) * kilograms }
    var exerciseKey: String { exercise.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
}

struct StrengthBook: Codable {
    var sessions: [Int64: [StrengthSet]] = [:]
}

struct StrengthScreen: View {
    let workout: Workout
    @ObservedObject var log: WorkoutLog
    @State private var book = StrengthBook()
    @State private var exercise = ""
    @State private var reps = ""
    @State private var weight = ""
    @State private var editing: UUID?
    @State private var error = false
    @State private var loaded = false
    @AppStorage("strength.inPounds") private var inPounds = Locale.current.measurementSystem == .us

    private var sets: [StrengthSet] { book.sessions[workout.id, default: []] }
    private var unit: String { inPounds ? "lb" : "kg" }
    private var factor: Double { inPounds ? 0.45359237 : 1 }
    private var setEntry: StrengthSet? {
        let name = String(exercise.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !name.isEmpty, let count = Int(reps), (1...200).contains(count),
              let load = try? Double(weight, format: .number), load.isFinite,
              (0...1000).contains(load * factor) else { return nil }
        let date = sets.first(where: { $0.id == editing })?.recorded ?? .now
        return .init(id: editing ?? UUID(), exercise: name, reps: count, kilograms: load * factor, recorded: date)
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Total reps", value: sets.reduce(0) { $0 + $1.reps }.formatted())
                LabeledContent("External volume", value: load(sets.reduce(0) { $0 + $1.volume }))
            } footer: { Text("Volume is reps multiplied by recorded load. Enter 0 for unweighted sets.") }
            Section(editing == nil ? "Log set" : "Edit set") {
                TextField("Exercise", text: $exercise)
                TextField("Reps", text: $reps)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                TextField("Load (\(unit))", text: $weight)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Toggle("Use pounds", isOn: $inPounds)
                    .onChange(of: inPounds) { wasPounds, nowPounds in
                        if let previous = try? Double(weight, format: .number) {
                            weight = numeric(previous * (wasPounds ? 0.45359237 : 1) / (nowPounds ? 0.45359237 : 1))
                        }
                    }
                Button(editing == nil ? "Add set" : "Save set") {
                    guard let entry = setEntry else { return }
                    var revised = sets
                    if let index = revised.firstIndex(where: { $0.id == entry.id }) { revised[index] = entry }
                    else { revised.append(entry) }
                    if save(revised) { editing = nil }
                }
                .disabled(setEntry == nil || !loaded)
                if editing != nil { Button("Cancel edit") { editing = nil } }
                if error { Text("Strength log could not be saved or opened.").foregroundStyle(.secondary) }
            }
            if !sets.isEmpty {
                Section("Workout sets") {
                    ForEach(sets) { set in
                        Button {
                            editing = set.id
                            exercise = set.exercise
                            reps = String(set.reps)
                            weight = numeric(set.kilograms / factor)
                        } label: {
                            LabeledContent(set.exercise, value: "\(set.reps) × " + load(set.kilograms))
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { _ = save(sets.filter { $0.id != set.id }) }
                        }
                    }
                }
            }
            if let key = setEntry?.exerciseKey ?? sets.last?.exerciseKey {
                let sessions = book.sessions.values.compactMap { session -> (Date, Double, Double)? in
                    let matches = session.filter { $0.exerciseKey == key }
                    guard let last = matches.last else { return nil }
                    return (last.recorded, matches.map(\.kilograms).max() ?? 0, matches.reduce(0) { $0 + $1.volume })
                }.sorted { $0.0 > $1.0 }.prefix(6)
                if !sessions.isEmpty {
                    Section("Exercise progression") {
                        ForEach(Array(sessions.enumerated()), id: \.offset) { _, session in
                            LabeledContent(session.0.formatted(.dateTime.month().day()),
                                           value: load(session.1) + " max · " + load(session.2) + " volume")
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Strength log")
        .task {
            do { book = try log.strengthBook(); loaded = true }
            catch { self.error = true }
        }
    }

    private func numeric(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }

    private func load(_ kilograms: Double) -> String { numeric(kilograms / factor) + " " + unit }

    private func save(_ rows: [StrengthSet]) -> Bool {
        var updated = book
        updated.sessions[workout.id] = rows.isEmpty ? nil : rows
        do { try log.saveStrengthBook(updated); book = updated; error = false; return true }
        catch { self.error = true; return false }
    }
}
