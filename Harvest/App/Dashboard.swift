import Charts
import SwiftUI

enum StrapPalette {
    static let background = Color.black
    static let panel = Color(red: 0.078, green: 0.075, blue: 0.069)
    static let raised = Color(red: 0.129, green: 0.124, blue: 0.114)
    static let accent = HarvestMark.handleColor
    static let sleep = Color(red: 0.67, green: 0.74, blue: 1)
    static let heart = Color(red: 1, green: 0.56, blue: 0.59)
    static let exercise = Color(red: 0.50, green: 0.88, blue: 0.95)
}

struct DashboardScreen: View {
    @ObservedObject var capture: Capture
    @ObservedObject var log: WorkoutLog
    let openWorkouts: () -> Void
    let openStrap: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pastDay: Date?
    @State private var calendarDate = Date.now
    @State private var showingCalendar = false
    @State private var history: DashboardHistory?
    @State private var historicalError = false

    private var day: Date { pastDay ?? .now }
    private var overnightDay: Date? { pastDay ?? capture.latestRecoveryWindow }
    private var heartBuckets: [HeartBucket] { pastDay == nil ? capture.chart : history?.heart ?? [] }
    private var strain: DayStrain? { pastDay == nil ? log.displayedStrain.first : history?.strain }

    private var energy: DayEnergy? { pastDay == nil ? log.dayEnergy.first : history?.energy }

    private var recovery: NightRecovery? {
        if pastDay != nil { return history?.recovery }
        return overnightDay.flatMap { day in capture.recoveryNights.first { Calendar.current.isDate($0.windowEnd, inSameDayAs: day) } }
    }
    private var sleep: NightSleep? {
        if pastDay != nil { return history?.sleep }
        return overnightDay.flatMap { day in capture.sleepNights.first { Calendar.current.isDate($0.endOfWindow, inSameDayAs: day) } }
    }
    private var hrv: Double? {
        if pastDay != nil { return history?.hrv }
        return overnightDay.flatMap { day in capture.hrvNights.first { Calendar.current.isDate($0.windowEnd, inSameDayAs: day) }?.milliseconds }
    }
    private var dayWorkouts: [Workout] {
        guard let bounds = Calendar.current.dateInterval(of: .day, for: day) else { return [] }
        return log.saved.filter { workout in
            workout.start < bounds.end && (workout.end ?? workout.start) > bounds.start
        }
    }
    private var pulseScale: ClosedRange<Int> {
        let low = heartBuckets.map(\.minimum).min() ?? 40
        let high = heartBuckets.map(\.maximum).max() ?? 180
        let floor = max(0, low - 8)
        return floor...max(floor + 20, high + 8)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                LeavingNotice(capture: capture)
                dayHeading
                overview
                caloriePanel
                heartPanel
                workoutSection
                if let error = pastDay == nil ? capture.historyError :
                    (historicalError ? "This day’s history couldn’t be loaded." : nil) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
        }
        .background {
            RadialGradient(colors: [StrapPalette.raised, StrapPalette.background],
                           center: .topTrailing, startRadius: 0, endRadius: 360)
                .ignoresSafeArea()
        }
        .navigationTitle("Today")
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .onAppear { log.resumeWorkout() }
        .sheet(isPresented: $showingCalendar) { calendarSheet }
        .task(id: pastDay) { await loadDay() }
        .refreshable {
            capture.refreshHistory()
            log.resumeWorkout()
            await loadDay()
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                title
                Spacer(minLength: 8)
                deviceButton
            }
            VStack(alignment: .leading, spacing: 12) {
                title
                deviceButton
            }
        }
    }

    private var title: some View {
        HStack(spacing: 9) {
            HarvestMark(height: 32)
            (Text("H").foregroundColor(StrapPalette.accent) + Text("a") + Text("RV").foregroundColor(StrapPalette.accent) + Text("est"))
                .font(.system(.title3, design: .monospaced).weight(.bold))
                .tracking(1.2)
        }
    }

    private var dayHeading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                calendarDate = Calendar.current.startOfDay(for: day)
                showingCalendar = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "calendar")
                    Text(day, format: .dateTime.weekday(.wide).month(.abbreviated).day().year())
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(StrapPalette.accent)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dashboardDate")
            .accessibilityHint("Open the calendar")
            Text(pastDay == nil ? "Today" : "Day overview")
                .font(.system(.largeTitle).weight(.heavy))
                .fontWidth(.expanded)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var calendarSheet: some View {
        NavigationStack {
            DatePicker("Date", selection: $calendarDate, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .padding(18)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(StrapPalette.background.ignoresSafeArea())
                .navigationTitle("Choose a day")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Today") { selectDay(.now) }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { selectDay(calendarDate) }
                    }
                }
                .onChange(of: calendarDate) { _, selected in
                    if !Calendar.current.isDate(selected, inSameDayAs: day) { selectDay(selected) }
                }
        }
    }

    private func selectDay(_ date: Date) {
        let selected: Date? = Calendar.current.isDateInToday(date) ? nil : Calendar.current.startOfDay(for: date)
        if selected != pastDay {
            history = nil
            historicalError = false
            pastDay = selected
        }
        showingCalendar = false
    }

    @MainActor
    private func loadDay() async {
        guard let pastDay, let interval = Calendar.current.dateInterval(of: .day, for: pastDay) else { return }
        do {
            let saved = try await capture.dashboardHistory(in: interval, profile: log.profile, body: log.body)
            guard !Task.isCancelled, self.pastDay == pastDay else { return }
            history = saved
            historicalError = false
        } catch {
            if !Task.isCancelled, self.pastDay == pastDay { historicalError = true }
        }
    }

    @ViewBuilder
    private var deviceButton: some View {
        if capture.pairedName == nil {
            Button(action: openStrap) { deviceLabel("Pair strap") }
                .buttonStyle(.plain)
                .accessibilityHint("Open device settings")
        } else {
            NavigationLink { BatteryScreen(capture: capture) } label: {
                deviceLabel(capture.battery.map { "\($0)%" } ?? "Battery")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(capture.batteryReading.map { "Strap battery \($0.percent) percent, last reported" } ?? "Strap battery")
            .accessibilityHint("Open the battery chart")
        }
    }

    private func deviceLabel(_ title: String) -> some View {
        Label(title, systemImage: capture.battery == nil ? "sensor.tag.radiowaves.forward" : "battery.100percent")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(capture.connected ? StrapPalette.accent : .secondary)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(StrapPalette.raised, in: Capsule())
    }

    private var overview: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        return layout {
            NavigationLink {
                SleepScreen(capture: capture, log: log, selectedDay: pastDay, historicalNight: history?.sleep)
            } label: {
                metricTile("Sleep", icon: "moon.stars", tint: StrapPalette.sleep,
                           value: sleep.map { "\($0.asleepMinutes / 60)h \($0.asleepMinutes % 60)m" },
                           detail: sleep.map { $0.isPartial ? "Partial night" : "Overnight" })
            }
            NavigationLink {
                RecoveryScreen(capture: capture, selectedDay: pastDay, historicalRecovery: history?.recovery,
                               historicalHRV: history?.hrv)
            } label: {
                metricTile("Recovery", icon: "heart.text.clipboard", tint: StrapPalette.accent,
                           value: recovery.map { "\(Int($0.score.rounded()))%" },
                           detail: "HRV " + (hrv.map(HRVScreen.display) ?? "—"),
                           progress: recovery.map { $0.score / 100 })
            }
            NavigationLink { DayStrainScreen(log: log, capture: capture, selectedDay: pastDay, historicalStrain: history?.strain) } label: {
                metricTile("Strain", icon: "bolt", tint: StrapPalette.exercise,
                           value: strain?.score.map(WorkoutStrain.text),
                           detail: strain.flatMap { $0.score == nil ? nil : $0.coverage < 0.8 ? "Partial data" : "Out of 10" },
                           progress: strain?.score.map { $0 / 21 })
            }
        }
        .buttonStyle(.plain)
    }

    private func metricTile(_ title: String, icon: String, tint: Color, value: String?,
                            detail: String?, progress: Double? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon).font(.body.weight(.semibold)).foregroundStyle(tint)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold))
            Text(value ?? "—")
                .font(.system(.title3, design: .monospaced).bold())
                .foregroundStyle(tint)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(0.65)
            Text(detail ?? (value == nil ? (pastDay == nil ? "Pending" : "No saved data") : ""))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            GeometryReader { geometry in
                Capsule().fill(tint.opacity(0.16))
                    .overlay(alignment: .leading) {
                        if let progress {
                            Capsule().fill(tint).frame(width: geometry.size.width * min(1, max(0, progress)))
                        }
                    }
            }
            .frame(height: 2)
            .accessibilityHidden(true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .strapCard()
        .accessibilityElement(children: .combine)
    }

    private var caloriePanel: some View {
        NavigationLink {
            if log.body == nil { BodyDetailsScreen(log: log) } else { CaloriesScreen(log: log, selectedDay: pastDay, historical: energy) }
        } label: { CalorieCard(energy: energy, hasBody: log.body != nil, isToday: pastDay == nil) }
        .buttonStyle(.plain)
        .accessibilityIdentifier("caloriePanel")
    }

    private var workoutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(pastDay == nil ? "Today’s activity" : "Activity").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if pastDay == nil, let active = log.active {
                Button(action: openWorkouts) {
                    WorkoutHistoryRow(workout: active).padding(13).strapCard()
                }
                .buttonStyle(.plain)
            }
            ForEach(pastDay == nil ? Array(dayWorkouts.prefix(3)) : dayWorkouts) { workout in
                NavigationLink {
                    SavedWorkoutScreen(workout: workout, log: log)
                } label: {
                    WorkoutHistoryRow(workout: workout).padding(13).strapCard()
                }
                .buttonStyle(.plain)
            }
            if pastDay == nil {
                Button(action: openWorkouts) {
                    Label(log.active == nil ? "Start a workout" : "View workout",
                          systemImage: log.active == nil ? "plus" : "waveform.path.ecg")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(StrapPalette.accent)
                .foregroundStyle(StrapPalette.background)
            } else if dayWorkouts.isEmpty {
                Text("No workouts saved for this day.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var heartPanel: some View {
        NavigationLink { HeartHistoryScreen(capture: capture, selectedDay: pastDay) } label: {
            heartPreview
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens heart rate history")
    }

    private var heartPreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Heart rate").font(.headline)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text((pastDay == nil ? capture.bpm ?? capture.recentSensorCoverage?.lastBPM :
                            HeartBucket.average(heartBuckets)).map(String.init) ?? "—")
                            .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                            .monospacedDigit()
                        Text("bpm").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .foregroundStyle(StrapPalette.heart)
                    .accessibilityElement(children: .combine)
                    if pastDay != nil, !heartBuckets.isEmpty {
                        Text("Daily average").font(.caption2).foregroundStyle(.secondary)
                    } else if pastDay == nil, capture.bpm == nil, let lastPulse = capture.recentSensorCoverage?.lastPulse {
                        Text("Last saved \(lastPulse.formatted(.dateTime.hour().minute()))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            if heartBuckets.isEmpty {
                Text(pastDay == nil ? capture.status : "No heart rate saved for this day.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Chart(heartBuckets) { bucket in
                    if bucket.minimum == bucket.maximum {
                        PointMark(x: .value("Time", bucket.time), y: .value("Heart rate", bucket.minimum))
                            .foregroundStyle(StrapPalette.heart).symbolSize(14)
                    } else {
                        RuleMark(x: .value("Time", bucket.time),
                                 yStart: .value("Low", bucket.minimum), yEnd: .value("High", bucket.maximum))
                            .foregroundStyle(StrapPalette.heart)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
                .chartYScale(domain: pulseScale)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisValueLabel().foregroundStyle(.white.opacity(0.63))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                        AxisGridLine().foregroundStyle(.white.opacity(0.12))
                        AxisValueLabel().foregroundStyle(.white.opacity(0.63))
                    }
                }
                .frame(height: 104)
                .accessibilityLabel(pastDay == nil ? "Recorded heart rate over the last hour" : "Recorded heart rate for this day")
                Text(pastDay == nil ? "Last hour" : "Full day")
                    .font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(alignment: .topLeading) {
            LinearGradient(colors: [StrapPalette.heart.opacity(0.10), StrapPalette.panel],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .clipShape(RoundedRectangle(cornerRadius: 15))
        }
        .strapCard()
    }
}

extension View {
    func strapCard() -> some View {
        background(StrapPalette.panel, in: RoundedRectangle(cornerRadius: 15))
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.10)) }
    }
}

struct HeartHistoryScreen: View {
    private enum RangeChoice: Int, CaseIterable, Identifiable {
        case eightHours = 8, day = 24, threeDays = 72, week = 168

        var id: Self { self }
        var title: String {
            switch self {
            case .eightHours: "8 hr"
            case .day: "24 hr"
            case .threeDays: "3 days"
            case .week: "Week"
            }
        }
        var bucketSeconds: Int { max(60, rawValue / 24 * 60) }
        var showsHours: Bool { self == .eightHours || self == .day }
    }

    private struct RangeRequest: Equatable {
        let range: RangeChoice
        let eightHourPage: Int
        let referenceTime: Date
    }

    let capture: Capture
    var selectedDay: Date? = nil
    @State private var range = RangeChoice.day
    @State private var eightHourPage = 0
    @State private var referenceTime = Date.now
    @State private var window: DateInterval?
    @State private var buckets: [HeartBucket] = []
    @State private var failed = false
    @State private var loading = true
    @State private var selection: Date?
    @State private var selectedReading: WorkoutHeartSample?
    @State private var resolvedSelection: Date?

    private var dayBounds: DateInterval? {
        selectedDay.flatMap { Calendar.current.dateInterval(of: .day, for: $0) }
    }
    private var lastEightHourPage: Int {
        dayBounds.map { Int(ceil($0.duration / (8 * 3600))) - 1 } ?? 20
    }
    private var request: RangeRequest {
        .init(range: range, eightHourPage: range == .eightHours ? eightHourPage : 0, referenceTime: referenceTime)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Picker("Heart rate history range", selection: $range) {
                    ForEach(RangeChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("heartRange")

                if range == .eightHours { eightHourNavigation }

                if loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 260)
                } else if failed {
                    ContentUnavailableView("Heart rate history unavailable", systemImage: "waveform.path")
                } else if let window, !buckets.isEmpty {
                    chart(in: window)
                    rangeSummary
                } else {
                    ContentUnavailableView("No heart rate saved in this range", systemImage: "waveform.path")
                }
            }
            .padding(18)
        }
        .background(StrapPalette.background.ignoresSafeArea())
        .navigationTitle("Heart rate")
        #if os(iOS)
        .toolbar(.visible, for: .navigationBar)
        #endif
        .task(id: request) {
            loading = true
            selection = nil
            resolvedSelection = nil
            selectedReading = nil
            await reload(request)
        }
        .task(id: selection) { await readSelection() }
        .refreshable {
            referenceTime = .now
            await reload(request)
        }
    }

    private var eightHourNavigation: some View {
        HStack {
            Button {
                eightHourPage += 1
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .disabled(eightHourPage >= lastEightHourPage)
            .accessibilityLabel("Previous eight hours")
            Spacer(minLength: 6)
            let interval = interval(for: request)
            Text(interval.start.formatted(.dateTime.month(.abbreviated).day().hour().minute()) +
                 " – " + interval.end.formatted(.dateTime.hour().minute()))
                .font(.caption.monospacedDigit())
                .multilineTextAlignment(.center)
            Spacer(minLength: 6)
            Button {
                eightHourPage -= 1
            } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .disabled(eightHourPage == 0)
            .accessibilityLabel("Next eight hours")
        }
        .buttonStyle(.borderless)
    }

    private func chart(in window: DateInterval) -> some View {
        let low = max(0, (buckets.map(\.minimum).min() ?? 40) - 8)
        let high = max(low + 20, (buckets.map(\.maximum).max() ?? 180) + 8)
        return VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Heart rate", value: "bpm").font(.headline)
            selectionDetail(in: window)
            Chart {
                ForEach(buckets) { bucket in
                    let time = max(bucket.time, window.start)
                    if bucket.minimum == bucket.maximum {
                        PointMark(x: .value("Time", time), y: .value("Heart rate", bucket.minimum))
                            .foregroundStyle(StrapPalette.heart)
                            .symbolSize(6)
                    } else {
                        RuleMark(x: .value("Time", time), yStart: .value("Low", bucket.minimum),
                                 yEnd: .value("High", bucket.maximum))
                            .foregroundStyle(StrapPalette.heart)
                            .lineStyle(.init(lineWidth: 1, lineCap: .round))
                    }
                }
                if let selection {
                    let cursor = max(window.start, selection)
                    RuleMark(x: .value("Selected time", cursor))
                        .foregroundStyle(.white.opacity(0.50))
                    if resolvedSelection == selection, let reading = selectedReading {
                        PointMark(x: .value("Selected time", cursor), y: .value("Heart rate", reading.bpm))
                            .foregroundStyle(.white)
                            .symbolSize(46)
                    }
                }
            }
            .chartXSelection(value: Binding(get: { selection.map { max(window.start, $0) } }, set: { point in
                if let point { selectMinute(point, in: window) }
            }))
            .chartXScale(domain: window.start...window.end)
            .chartYScale(domain: low...high)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.08))
                    if range.showsHours { AxisValueLabel(format: .dateTime.hour()) }
                    else { AxisValueLabel(format: .dateTime.month(.abbreviated).day()) }
                }
            }
            .frame(height: 265)
            .accessibilityLabel("Recorded heart rate for the displayed \(range.title.lowercased())")
        }
        .padding(16)
        .strapCard()
    }

    private func selectionDetail(in window: DateInterval) -> some View {
        HStack {
            if let selection {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selection, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("heartSelectedTime")
                    let value = resolvedSelection == selection ? selectedReading.map { "\($0.bpm) bpm" } ?? "No reading" : "— bpm"
                    Text(value)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(StrapPalette.heart)
                        .accessibilityIdentifier("heartSelectedBPM")
                }
                Spacer(minLength: 8)
                minuteButton("Earlier by one minute", icon: "chevron.left", delta: -60, selection: selection, in: window)
                minuteButton("Later by one minute", icon: "chevron.right", delta: 60, selection: selection, in: window)
            } else {
                Text("Touch and drag to see heart rate by minute")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 48, alignment: .leading)
    }

    private func minuteButton(_ title: String, icon: String, delta: TimeInterval, selection: Date,
                              in window: DateInterval) -> some View {
        let next = selection.addingTimeInterval(delta)
        return Button { selectMinute(next, in: window) } label: {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .disabled(next >= window.end || next.addingTimeInterval(60) <= window.start)
        .accessibilityLabel(title)
    }

    private func selectMinute(_ point: Date, in window: DateInterval) {
        let clamped = max(window.start, min(point, window.end.addingTimeInterval(-0.001)))
        selection = Calendar.current.dateInterval(of: .minute, for: clamped)?.start
    }

    private var rangeSummary: some View {
        return HStack(spacing: 8) {
            stat("Low", buckets.map(\.minimum).min())
            stat("Average", HeartBucket.average(buckets))
            stat("Max", buckets.map(\.maximum).max())
        }
        .padding(14)
        .strapCard()
    }

    private func stat(_ title: String, _ bpm: Int?) -> some View {
        VStack(spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(bpm.map { "\($0) bpm" } ?? "—")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    @MainActor
    private func readSelection() async {
        guard let selection, let window else { return }
        do {
            // Coalesce quick drags so obsolete positions do not queue database reads.
            try await Task.sleep(for: .milliseconds(20))
            let reading = try capture.heartReading(inMinute: selection, in: window)
            guard !Task.isCancelled, self.selection == selection, self.window == window else { return }
            selectedReading = reading
            resolvedSelection = selection
        } catch {
            if !Task.isCancelled, self.selection == selection, self.window == window {
                selectedReading = nil
                resolvedSelection = selection
            }
        }
    }

    @MainActor
    private func reload(_ requested: RangeRequest) async {
        let interval = interval(for: requested)
        defer { if !Task.isCancelled && request == requested { loading = false } }
        do {
            let saved = try await capture.heartHistory(in: interval, bucketSeconds: requested.range.bucketSeconds)
            guard !Task.isCancelled, request == requested else { return }
            selection = nil
            buckets = saved
            window = interval
            failed = false
        } catch {
            if !Task.isCancelled && request == requested { failed = true }
        }
    }

    private func interval(for request: RangeRequest) -> DateInterval {
        let end = dayBounds?.end ?? request.referenceTime
        if request.range == .eightHours {
            let span: TimeInterval = 8 * 3600
            let offset = Double(request.eightHourPage) * span
            let end = max(dayBounds?.start.addingTimeInterval(span) ?? .distantPast, end.addingTimeInterval(-offset))
            return .init(start: end.addingTimeInterval(-span), end: end)
        }
        if let dayBounds,
           let start = Calendar.current.date(byAdding: .day, value: 1 - request.range.rawValue / 24,
                                             to: dayBounds.start) {
            return .init(start: start, end: end)
        }
        return .init(start: end.addingTimeInterval(-Double(request.range.rawValue) * 3600), end: end)
    }
}
