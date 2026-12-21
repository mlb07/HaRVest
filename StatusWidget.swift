#if os(iOS) && HARVEST_WIDGET_EXTENSION
import ActivityKit
import SwiftUI
import WidgetKit

@main
struct HarvestWidgetBundle: WidgetBundle {
    var body: some Widget {
        HarvestBatteryWidget()
        HarvestStatusWidget()
    }
}

private struct StrapWidgetEntry: TimelineEntry {
    let date: Date
    let status: StrapStatusAttributes.ContentState?
}

private struct StrapWidgetTimeline: TimelineProvider {
    func placeholder(in context: Context) -> StrapWidgetEntry {
        .init(date: .now, status: .init(battery: 68, batteryCheckedAt: .now, connected: true,
                                       lastReading: .now, hrv: 55, recoveryScore: 82, bpm: 72))
    }

    func getSnapshot(in context: Context, completion: @escaping (StrapWidgetEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : .init(date: .now, status: SharedStrapStatus.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StrapWidgetEntry>) -> Void) {
        let now = Date.now
        let status = SharedStrapStatus.load()
        var entries = [StrapWidgetEntry(date: now, status: status)]
        if let expiry = status?.pulseExpiresAt, expiry > now {
            entries.append(.init(date: expiry, status: status))
        }
        completion(.init(entries: entries, policy: .after(now.addingTimeInterval(900))))
    }
}

private struct HarvestTitle: View {
    var body: some View {
        HStack(spacing: 6) {
            HarvestMark(height: 20)
            Text("HaRVest")
        }
    }
}

private struct LockScreenPulse: View {
    let bpm: Int?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: bpm == nil ? "circle" : "circle.fill")
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(bpm == nil ? .red : .green)
                .accessibilityHidden(true)
            Text(bpm.map { "\($0) bpm" } ?? "— bpm")
                .monospacedDigit()
        }
        .accessibilityLabel(bpm.map { "Live heart rate \($0) beats per minute" } ?? "Heart rate unavailable")
    }
}

private struct HarvestBatteryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedStrapStatus.widgetKind, provider: StrapWidgetTimeline()) { entry in
            VStack(alignment: .leading, spacing: 3) {
                if let status = entry.status {
                    HStack {
                        LockScreenPulse(bpm: status.liveBPM(at: entry.date)).font(.headline)
                        Spacer(minLength: 4)
                        if let battery = status.battery {
                            Label("\(battery)%", systemImage: "battery.100percent").font(.caption)
                        }
                    }
                    if let score = status.recoveryScore { Text("Recovery \(score)%").font(.caption) }
                    if let hrv = status.hrv { Text("HRV \(Int(hrv.rounded())) ms").font(.caption2) }
                } else {
                    Label("Open HaRVest", systemImage: "sensor.tag.radiowaves.forward")
                }
            }
            .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("HaRVest Battery")
        .description("Heart rate, strap battery, and overnight HRV.")
        .supportedFamilies([.accessoryRectangular])
    }
}

struct HarvestStatusWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: StrapStatusAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HarvestTitle()
                        .font(.headline)
                    Spacer()
                    if let battery = context.state.battery {
                        Label("\(battery)%", systemImage: "battery.100percent").monospacedDigit()
                    }
                }
                if let score = context.state.recoveryScore {
                    LabeledContent("Recovery", value: "\(score)%").font(.subheadline)
                }
                if let hrv = context.state.hrv {
                    LabeledContent("HRV", value: "\(Int(hrv.rounded())) ms").font(.subheadline)
                }
                LockScreenPulse(bpm: context.isStale ? nil : context.state.liveBPM(at: .now))
                    .font(.headline)
                if let date = context.state.batteryCheckedAt {
                    Text("Battery checked " + date.formatted(.dateTime.hour().minute()))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .activityBackgroundTint(Color.black)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HarvestTitle()
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.battery.map { "\($0)%" } ?? "—")
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LockScreenPulse(bpm: context.isStale ? nil : context.state.liveBPM(at: .now))
                }
            } compactLeading: {
                HarvestMark(height: 20)
            } compactTrailing: {
                LockScreenPulse(bpm: context.isStale ? nil : context.state.liveBPM(at: .now))
            } minimal: {
                HarvestMark(height: 20)
            }
        }
    }
}
#endif
