import Foundation
import SwiftUI

struct JournalAnswer: Codable, Equatable, Identifiable {
    let day: String
    let habit: String
    let answer: Bool
    var note: String?
    var id: String { day + ":" + habit }
}

struct JournalBook: Codable {
    var habits: [String] = []
    var answers: [JournalAnswer] = []
    var hiddenArchiveAnswers: Set<String> = []
    var experiment: JournalExperiment?

    func merged(with archive: [JournalAnswer]) -> [JournalAnswer] {
        var rows: [String: JournalAnswer] = [:]
        for answer in archive where !hiddenArchiveAnswers.contains(answer.id) { rows[answer.id] = answer }
        for answer in answers { rows[answer.id] = answer }
        return rows.values.sorted { ($0.day, $0.habit) > ($1.day, $1.habit) }
    }

    mutating func set(day: String, habit: String, value: Bool?, note: String? = nil) {
        let id = day + ":" + habit
        answers.removeAll { $0.id == id }
        if let value {
            hiddenArchiveAnswers.remove(id)
            answers.append(.init(day: day, habit: habit, answer: value, note: note))
        } else {
            hiddenArchiveAnswers.insert(id)
        }
    }
}

struct JournalExperiment: Codable {
    let habit: String
    let start: String
    let end: String
}

struct JournalEffect {
    let yes: Int
    let no: Int
    let difference: Double?

    static func compare(habit: String, answers: [JournalAnswer], scores: [String: Double],
                        from: String? = nil, through: String? = nil) -> Self {
        let rows = answers.filter { $0.habit == habit }
        var yes: [Double] = []
        var no: [Double] = []
        for row in rows {
            if let from, row.day < from { continue }
            if let through, row.day > through { continue }
            guard let score = scores[row.day] else { continue }
            if row.answer { yes.append(score) } else { no.append(score) }
        }
        let difference = yes.count >= 5 && no.count >= 5 ?
            yes.reduce(0, +) / Double(yes.count) - no.reduce(0, +) / Double(no.count) : nil
        return .init(yes: yes.count, no: no.count, difference: difference)
    }
}

enum JournalDay {
    static func key(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

struct JournalScreen: View {
    @ObservedObject var capture: Capture
    @State private var day = Date.now
    @State private var book = JournalBook()
    @State private var newHabit = ""
    @State private var error = false
    @State private var loaded = false

    private var archive: [JournalAnswer] { capture.recoveryProfile?.journalArchive ?? [] }
    private var answers: [JournalAnswer] { book.merged(with: archive) }
    private var habits: [String] { Array(Set(book.habits + archive.map(\.habit))).sorted() }
    private var key: String { JournalDay.key(day) }
    private var liveScores: [String: Double] {
        Dictionary(capture.recoveryNights.reversed().map { (JournalDay.key($0.windowEnd), $0.score) },
                   uniquingKeysWith: { _, last in last })
    }

    var body: some View {
        List {
            Section("Before waking on this date") {
                DatePicker("Wake date", selection: $day, in: ...Date.now, displayedComponents: .date)
                ForEach(habits, id: \.self) { habit in
                    let selection = answers.first { $0.day == key && $0.habit == habit }
                    Picker(habit, selection: Binding<Bool?>(
                        get: { selection?.answer },
                        set: { value in edit { $0.set(day: key, habit: habit, value: value, note: selection?.note) } }
                    )) {
                        Text("Unanswered").tag(nil as Bool?)
                        Text("Yes").tag(true as Bool?)
                        Text("No").tag(false as Bool?)
                    }
                    if let note = selection?.note, !note.isEmpty {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                TextField("New habit", text: $newHabit)
                    .onSubmit(addHabit)
                Button("Add habit", systemImage: "plus", action: addHabit)
                    .disabled(!loaded || newHabit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if error { Text("Journal storage is unavailable.").foregroundStyle(.secondary) }
            }
            if !habits.isEmpty {
                Section("HaRVest habit patterns") {
                    ForEach(habits, id: \.self) { habit in
                        effectRow(habit, JournalEffect.compare(habit: habit, answers: answers, scores: liveScores))
                    }
                    Text("Shows the difference in average Recovery after at least five scored mornings with each answer. Other habits and training can affect the result.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Two-week experiment") {
                    if let experiment = book.experiment {
                        LabeledContent(experiment.habit, value: experiment.start + " – " + experiment.end)
                        effectRow("Recovery during experiment", JournalEffect.compare(
                            habit: experiment.habit, answers: answers, scores: liveScores,
                            from: experiment.start, through: experiment.end))
                    }
                    Menu(book.experiment == nil ? "Start experiment" : "Start another experiment") {
                        ForEach(habits, id: \.self) { habit in
                            Button(habit) {
                                let today = Date.now
                                let end = Calendar.current.date(byAdding: .day, value: 13, to: today) ?? today
                                edit { $0.experiment = .init(habit: habit, start: JournalDay.key(today),
                                                            end: JournalDay.key(end)) }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Journal")
        .task {
            do { book = try capture.journalBook(); loaded = true }
            catch { self.error = true }
        }
    }

    private func effectRow(_ title: String, _ effect: JournalEffect) -> some View {
        LabeledContent {
            VStack(alignment: .trailing) {
                if let delta = effect.difference {
                    Text(delta.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1))) + " points")
                }
                Text("\(effect.yes) yes · \(effect.no) no")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } label: { Text(title) }
    }

    private func edit(_ change: (inout JournalBook) -> Void) {
        guard loaded else { return }
        var next = book
        change(&next)
        do { try capture.saveJournal(next); book = next; error = false }
        catch { self.error = true }
    }

    private func addHabit() {
        let name = String(newHabit.trimmingCharacters(in: .whitespacesAndNewlines).prefix(65))
        guard !name.isEmpty, !habits.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        edit { $0.habits.append(name) }
        newHabit = ""
    }
}

struct RecoveryChangesScreen: View {
    @ObservedObject var capture: Capture

    var body: some View {
        List {
            if let current = capture.recoveryNights.first {
                Section("Latest scored night") {
                    Text(current.windowEnd, format: .dateTime.weekday().month().day())
                    let earlier = capture.recoveryNights.dropFirst().filter {
                        current.windowEnd.timeIntervalSince($0.windowEnd) <= 28 * 86_400
                    }
                    if let previous = earlier.first {
                        LabeledContent("Recovery vs previous night", value: difference(current.score - previous.score, unit: "points"))
                    }
                    let hrv = median(earlier.map(\.hrv)) ?? capture.recoveryProfile?.hrvBaseline
                    let rhr = median(earlier.map(\.restingHeartRate)) ?? capture.recoveryProfile?.restingHeartRateBaseline
                    LabeledContent("HRV vs baseline", value: hrv.map { difference(current.hrv - $0, unit: "ms") } ?? "Building baseline")
                    LabeledContent("Resting pulse vs baseline", value: rhr.map { difference(current.restingHeartRate - $0, unit: "bpm") } ?? "Building baseline")
                    if let sleep = current.sleepMinutes {
                        LabeledContent("Sleep used in score", value: "\(Int(sleep.rounded())) min")
                    }
                    LabeledContent("Measured heart minutes", value: current.observedMinutes.formatted())
                    LabeledContent("Usable HRV windows", value: current.hrvWindows.formatted())
                    Text("Baselines use recent scored nights when available. The export supplies a starting reference while HaRVest builds its history.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text("Waiting for the first scored night.").foregroundStyle(.secondary)
            }
            NavigationLink("Journal and habit patterns") { JournalScreen(capture: capture) }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("What changed?")
    }

    private func difference(_ amount: Double, unit: String) -> String {
        amount.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1))) + " " + unit
    }
}
