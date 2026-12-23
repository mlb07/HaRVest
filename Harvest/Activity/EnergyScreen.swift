import Charts
import SwiftUI

enum CalorieText {
    static func whole(_ calories: Double) -> String {
        "\(Int(calories.rounded()).formatted()) kcal"
    }
}

struct CalorieCard: View {
    let energy: DayEnergy?
    let hasBody: Bool
    let isToday: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "flame").font(.title3.weight(.semibold)).foregroundStyle(StrapPalette.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Calories").font(.subheadline.weight(.semibold))
                Text(detail).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(hasBody ? energy.map { Int($0.total.rounded()).formatted() } ?? "—" : "Set up")
                .font(.system(.title3, design: .monospaced).bold())
                .foregroundStyle(StrapPalette.accent)
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .strapCard()
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        guard hasBody else { return "Add height, weight, age and sex" }
        guard let energy else { return isToday ? "Pending" : "No saved data" }
        return "\(Int(energy.active.rounded()).formatted()) active · \(Int(energy.resting.rounded()).formatted()) resting" +
            (energy.coverage < 0.8 ? " · partial data" : "")
    }
}

struct CaloriesScreen: View {
    @ObservedObject var log: WorkoutLog
    var selectedDay: Date? = nil
    var historical: DayEnergy? = nil

    private var energy: DayEnergy? { selectedDay == nil ? log.dayEnergy.first : historical }

    var body: some View {
        List {
            if log.body == nil {
                Section {
                    NavigationLink("Add body details") { BodyDetailsScreen(log: log) }
                } footer: { Text("Height, weight, age and sex set how much energy your body uses at rest.") }
            } else {
                Section(selectedDay.map { $0.formatted(.dateTime.weekday(.wide).month().day()) } ?? "Today so far") {
                    if let energy { rows(energy) } else {
                        Text(selectedDay == nil ? "Waiting for saved readings." : "No calorie data saved for this day.")
                            .foregroundStyle(.secondary)
                    }
                }
                if let energy, energy.active > 0 { hourly(energy) }
                if selectedDay == nil, log.dayEnergy.count > 1 {
                    Section("Previous days") {
                        PastDayPicker(title: "Day", entries: Array(log.dayEnergy.dropFirst())) { rows($0) }
                    }
                }
                if log.profile == nil {
                    Section {
                        NavigationLink("Add heart rate settings") { WorkoutHeartRateScreen(log: log) }
                    } footer: { Text("Without resting and max heart rate, calories come from movement only. In lab tests that read walking about 40% too low.") }
                }
                Section {
                    NavigationLink("Body details") { BodyDetailsScreen(log: log) }
                } footer: {
                    Text("These are estimates. Wrist trackers are often off by 10–40% for a single activity, and lifting is the hardest to measure. Trends are more reliable than one day’s number.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Calories")
        .onAppear { if selectedDay == nil { log.reviewActivity(presenting: true) } }
    }

    @ViewBuilder
    private func rows(_ energy: DayEnergy) -> some View {
        LabeledContent("Total", value: CalorieText.whole(energy.total)).font(.headline)
        LabeledContent("Resting", value: CalorieText.whole(energy.resting))
        LabeledContent("Active", value: CalorieText.whole(energy.active))
        ProgressView(value: energy.coverage) {
            Text("Measured " + energy.coverage.formatted(.percent.precision(.fractionLength(0))) + " of this period")
        }
        .tint(StrapPalette.accent)
        if energy.coverage < 0.8 {
            Text("Gaps count resting calories only, so active calories may be low.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func hourly(_ energy: DayEnergy) -> some View {
        Section("Active calories by hour") {
            Chart(Array(energy.hours.enumerated()), id: \.offset) { hour, calories in
                BarMark(x: .value("Hour", energy.day.addingTimeInterval(Double(hour) * 3600), unit: .hour),
                        y: .value("Calories", calories))
                    .foregroundStyle(StrapPalette.accent)
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .frame(height: 150)
            .padding(.vertical, 6)
        }
    }
}

struct WorkoutHeartRateScreen: View {
    @ObservedObject var log: WorkoutLog

    var body: some View {
        List { WorkoutHeartRateSettings(log: log) }
            .scrollContentBackground(.hidden)
            .background(StrapPalette.background)
            .navigationTitle("Heart rate settings")
    }
}

/// Height and weight as typed, in either set of units.
struct BodyEntry: Equatable {
    static let poundsPerKilogram = 2.204_622_621_8
    var usesPounds = Locale.current.measurementSystem == .us
    var feet = "", inches = "", pounds = "", centimeters = "", kilograms = ""

    init(usesPounds: Bool = Locale.current.measurementSystem == .us) { self.usesPounds = usesPounds }

    mutating func fill(centimeters height: Double?, kilograms weight: Double?) {
        if let height {
            let total = Int((height / 2.54).rounded())
            (feet, inches) = (String(total / 12), String(total % 12))
            centimeters = Self.short(height)
        }
        if let weight {
            pounds = Self.short(weight * Self.poundsPerKilogram)
            kilograms = Self.short(weight)
        }
    }

    var height: Double? {
        guard usesPounds else { return Self.number(centimeters) }
        guard let feet = Self.number(feet), let inches = inches.isEmpty ? 0 : Self.number(inches),
              (0..<12).contains(inches) else { return nil }
        return (feet * 12 + inches) * 2.54
    }

    var weight: Double? { usesPounds ? Self.number(pounds).map { $0 / Self.poundsPerKilogram } : Self.number(kilograms) }

    static func number(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
        return value
    }

    static func short(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }
}

struct BodyDetailsScreen: View {
    @ObservedObject var log: WorkoutLog
    @State private var sex: BodyProfile.Sex?
    @State private var birthDate = Calendar.current.date(byAdding: .year, value: -30, to: .now) ?? .now
    @State private var choseBirthDate = false
    @State private var entry = BodyEntry()
    @State private var bodyFat = ""
    @State private var loaded = false
    @State private var saved = false

    var body: some View {
        List {
            Section {
                Picker("Sex", selection: $sex) {
                    Text("Choose").tag(BodyProfile.Sex?.none)
                    ForEach(BodyProfile.Sex.allCases) { Text($0.rawValue.capitalized).tag(BodyProfile.Sex?.some($0)) }
                }
                DatePicker("Birth date", selection: Binding(get: { birthDate }, set: { birthDate = $0; choseBirthDate = true }),
                           in: ...Date.now, displayedComponents: .date)
            } footer: { Text("The published formulas only have male and female versions, for adults of 18 and over.") }
            Section("Height and weight") {
                Picker("Units", selection: Binding(get: { entry.usesPounds }, set: { changeUnits($0) })) {
                    Text("ft, lb").tag(true)
                    Text("cm, kg").tag(false)
                }
                .pickerStyle(.segmented)
                if entry.usesPounds {
                    field("Height, feet", $entry.feet, unit: "ft")
                    field("Height, inches", $entry.inches, unit: "in")
                    field("Weight", $entry.pounds, unit: "lb")
                } else {
                    field("Height", $entry.centimeters, unit: "cm")
                    field("Weight", $entry.kilograms, unit: "kg")
                }
            }
            Section {
                field("Body fat (optional)", $bodyFat, unit: "%")
            } footer: { Text("Only add this if it was measured. A guess makes the estimate worse.") }
            Section {
                Button("Save") { if let edited { log.saveBody(edited); saved = log.error == nil } }
                    .disabled(edited == nil || edited == log.body)
                if saved, edited == log.body { Text("Saved").foregroundStyle(.secondary) }
                if let error = log.error { Text(error).foregroundStyle(.secondary) }
            } footer: {
                Text("Kept on this phone and in backups you make. Update your weight when it changes; past days keep the weight they had.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Body details")
        .onAppear(perform: load)
        .onChange(of: log.body) { _, _ in load() }
    }

    private var edited: BodyProfile? {
        guard let sex, choseBirthDate, let height = entry.height, let weight = entry.weight,
              bodyFat.isEmpty || BodyEntry.number(bodyFat) != nil else { return nil }
        let fat = BodyEntry.number(bodyFat)
        let now = Date()
        guard let current = log.body else {
            return BodyProfile(sex: sex, birthDate: birthDate, heightCentimeters: height, bodyFatPercent: fat,
                               weighIns: [.init(day: Calendar.current.startOfDay(for: now), kilograms: weight)])
        }
        // Rounding in the fields must not count as a new height or weight.
        let sameHeight = abs(height - current.heightCentimeters) < (entry.usesPounds ? 1.28 : 0.051)
        let sameWeight = abs(weight - current.kilograms(at: now)) < 0.051
        return BodyProfile(sex: sex, birthDate: birthDate, heightCentimeters: sameHeight ? current.heightCentimeters : height,
                           bodyFatPercent: fat, weighIns: sameWeight ? current.weighIns : current.weighing(weight, on: now))
    }

    private func load() {
        guard !loaded, let body = log.body else { return }
        loaded = true
        choseBirthDate = true
        sex = body.sex
        birthDate = body.birthDate
        entry.fill(centimeters: body.heightCentimeters, kilograms: body.kilograms(at: .now))
        bodyFat = body.bodyFatPercent.map(BodyEntry.short) ?? ""
    }

    private func changeUnits(_ pounds: Bool) {
        entry.fill(centimeters: entry.height, kilograms: entry.weight)
        entry.usesPounds = pounds
    }

    private func field(_ title: String, _ value: Binding<String>, unit: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: value, prompt: Text("—"))
                    .multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }
}
