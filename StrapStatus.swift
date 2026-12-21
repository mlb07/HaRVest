import Foundation

#if os(iOS)
import ActivityKit

struct StrapStatusAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let battery: Int?
        let batteryCheckedAt: Date?
        let connected: Bool
        let lastReading: Date?
        var hrv: Double? = nil
        var recoveryScore: Int? = nil
        var bpm: Int? = nil

        var pulseExpiresAt: Date? {
            guard connected, bpm != nil else { return nil }
            return lastReading?.addingTimeInterval(30)
        }

        func liveBPM(at date: Date) -> Int? {
            guard let expiry = pulseExpiresAt, date < expiry else { return nil }
            return bpm
        }
    }
}

enum SharedStrapStatus {
    static let widgetKind = "HarvestStrapStatus"
    static var defaults: UserDefaults? {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "HarvestAppGroup") as? String,
              !name.isEmpty,
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: name) != nil else { return nil }
        return UserDefaults(suiteName: name)
    }

    static func save(_ state: StrapStatusAttributes.ContentState) throws {
        guard let defaults else { return }
        defaults.set(try JSONEncoder().encode(state), forKey: "strapStatus")
    }

    static func load() -> StrapStatusAttributes.ContentState? {
        guard let data = defaults?.data(forKey: "strapStatus") else { return nil }
        return try? JSONDecoder().decode(StrapStatusAttributes.ContentState.self, from: data)
    }
}
#endif

#if os(iOS) && !HARVEST_WIDGET_EXTENSION
import SwiftUI
import WidgetKit

final class LockScreenStatus: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var showing = false
    private var lastPush: Date?
    private var lastState: StrapStatusAttributes.ContentState?
    private var lastWidgetState: StrapStatusAttributes.ContentState?
    private var lastWidgetWrite: Date?
    private var lastWidgetReload: Date?

    func start(_ state: StrapStatusAttributes.ContentState) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            message = "Live Activities are turned off in Settings."
            return
        }
        guard Activity<StrapStatusAttributes>.activities.isEmpty else {
            showing = true
            update(state, force: true)
            return
        }
        do {
            _ = try Activity.request(attributes: StrapStatusAttributes(), content: content(state), pushType: nil)
            lastState = state
            lastPush = .now
            showing = true
            message = nil
        } catch { message = "The Lock Screen status couldn’t start." }
    }

    func stop() {
        let current = Activity<StrapStatusAttributes>.activities
        showing = false
        lastState = nil
        Task { for activity in current { await activity.end(nil, dismissalPolicy: .immediate) } }
    }

    func update(_ state: StrapStatusAttributes.ContentState, force: Bool = false) {
        updateWidget(state)
        let current = Activity<StrapStatusAttributes>.activities
        if showing != !current.isEmpty { showing = !current.isEmpty }
        guard !current.isEmpty else { return }
        let statusChanged = lastState?.connected != state.connected || lastState?.battery != state.battery ||
            lastState?.hrv != state.hrv || lastState?.recoveryScore != state.recoveryScore ||
            (lastState?.bpm == nil) != (state.bpm == nil)
        guard force || statusChanged || Date.now.timeIntervalSince(lastPush ?? .distantPast) >= 15 else { return }
        lastState = state
        lastPush = .now
        let snapshot = content(state)
        Task { for activity in current { await activity.update(snapshot) } }
    }

    private func updateWidget(_ state: StrapStatusAttributes.ContentState) {
        let recoveryChanged = state.hrv != lastWidgetState?.hrv || state.recoveryScore != lastWidgetState?.recoveryScore
        let changed = state.connected != lastWidgetState?.connected || state.battery != lastWidgetState?.battery ||
            (state.bpm == nil) != (lastWidgetState?.bpm == nil) || recoveryChanged
        let now = Date()
        let writeInterval: TimeInterval = state.bpm == nil ? 120 : 20
        guard changed || now.timeIntervalSince(lastWidgetWrite ?? .distantPast) >= writeInterval else { return }
        do {
            try SharedStrapStatus.save(state)
            lastWidgetState = state
            lastWidgetWrite = now
            let sinceReload = now.timeIntervalSince(lastWidgetReload ?? .distantPast)
            if recoveryChanged || (changed && sinceReload >= 60) || sinceReload >= 900 {
                WidgetCenter.shared.reloadTimelines(ofKind: SharedStrapStatus.widgetKind)
                lastWidgetReload = now
            }
        } catch {
            // The timeline can keep using its last protected snapshot.
        }
    }

    private func content(_ state: StrapStatusAttributes.ContentState) -> ActivityContent<StrapStatusAttributes.ContentState> {
        .init(state: state, staleDate: state.pulseExpiresAt ?? .now.addingTimeInterval(180))
    }
}

struct LockScreenStatusRow: View {
    @ObservedObject var capture: Capture
    @ObservedObject var status: LockScreenStatus

    var body: some View {
        Button(status.showing ? "Remove Lock Screen strap status" : "Show strap status on Lock Screen",
               systemImage: "lock.rectangle") {
            if status.showing { status.stop() }
            else { status.start(capture.lockScreenSnapshot) }
        }
        .disabled(!status.showing && capture.pairedName == nil)
        .onAppear { status.update(capture.lockScreenSnapshot, force: true) }
        if SharedStrapStatus.defaults != nil {
            Text("You can also pin HaRVest Battery by editing your Lock Screen.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if let message = status.message { Text(message).foregroundStyle(.secondary) }
    }
}
#endif
