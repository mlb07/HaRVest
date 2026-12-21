import SwiftUI

struct WorkoutRouteRows: View {
    let workout: Workout
    let route: WorkoutRoute?
    var status: WorkoutGPSStatus = .off
    var allowGPS: (() -> Void)?

    private var kilometers: Bool { Locale.current.measurementSystem == .metric }
    private var distanceUnit: String { kilometers ? "km" : "mi" }
    private var metersPerUnit: Double { kilometers ? 1_000 : 1_609.344 }
    private var distanceInUnits: Double { (route?.meters ?? 0) / metersPerUnit }
    private var hasDistance: Bool { (route?.meters ?? 0) > 0 }
    private var elapsed: TimeInterval { workout.duration(at: Date()) }
    private var showsSpeed: Bool { workout.activity.kind == .cycling || workout.activity.kind == .skiing }

    var body: some View {
        Section("GPS route") {
            if workout.end == nil {
                if status == .needsPermission, let allowGPS {
                    Button("Allow location", action: allowGPS)
                }
                Label(gpsStatusLabel, systemImage: "location.fill")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if !hasDistance {
                Text("No usable route points for this workout.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            LabeledContent("Distance", value: hasDistance ?
                "\(distanceInUnits.formatted(.number.precision(.fractionLength(2)))) \(distanceUnit)" : "—")
            LabeledContent(showsSpeed ? "Average speed" : "Average pace", value: paceOrSpeed)
            if let route, !route.segments.isEmpty {
                WorkoutRouteTrace(route: route)
                    .frame(height: 170)
                    .accessibilityLabel("Route trace with \(route.segments.count) recorded segments")
                Text("GPS gaps are left out of distance. Average pace and speed use elapsed time.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var gpsStatusLabel: String {
        switch status {
        case .off, .waitingForFix: "Waiting for a GPS fix"
        case .needsPermission: "Location permission is needed for this route."
        case .denied: "Allow location for HaRVest in iPhone Settings."
        case .reducedAccuracy: "Turn on Precise Location for this route."
        case .unavailable: "Location is unavailable."
        case .recording:
            if let latest = route?.latestFix, Date().timeIntervalSince(latest) < 25 { "Recording GPS" }
            else { "Waiting for a GPS fix" }
        }
    }

    private var paceOrSpeed: String {
        guard (route?.meters ?? 0) >= 50, elapsed > 0 else { return "—" }
        if showsSpeed {
            let speed = distanceInUnits * 3_600 / elapsed
            return "\(speed.formatted(.number.precision(.fractionLength(1)))) \(kilometers ? "km/h" : "mph")"
        }
        let pace = elapsed / distanceInUnits
        let formatted = Duration.seconds(pace.rounded()).formatted(.time(pattern: .minuteSecond))
        return "\(formatted) /\(distanceUnit)"
    }
}

private struct WorkoutRouteTrace: View {
    let route: WorkoutRoute

    var body: some View {
        Canvas { context, size in
            guard let origin = route.segments.first?.first else { return }
            let longitudeScale = max(0.001, cos(origin.latitude * .pi / 180))
            let segments = route.segments.map { segment in
                segment.map { fix in
                    var longitude = fix.longitude - origin.longitude
                    if longitude > 180 { longitude -= 360 }
                    if longitude < -180 { longitude += 360 }
                    return CGPoint(x: longitude * longitudeScale, y: origin.latitude - fix.latitude)
                }
            }
            let points = segments.flatMap { $0 }
            guard let left = points.map(\.x).min(), let right = points.map(\.x).max(),
                  let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return }
            let inset: CGFloat = 18
            let scale = min(max(1, size.width - 2 * inset) / max(0.00001, right - left),
                            max(1, size.height - 2 * inset) / max(0.00001, bottom - top))
            let midX = (left + right) / 2
            let midY = (top + bottom) / 2
            func position(_ point: CGPoint) -> CGPoint {
                CGPoint(x: size.width / 2 + (point.x - midX) * scale,
                        y: size.height / 2 + (point.y - midY) * scale)
            }
            for segment in segments {
                guard let first = segment.first else { continue }
                var line = Path()
                line.move(to: position(first))
                for point in segment.dropFirst() { line.addLine(to: position(point)) }
                context.stroke(line, with: .color(StrapPalette.exercise), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
            if let start = points.first, let finish = points.last {
                for (point, color) in [(start, StrapPalette.accent), (finish, StrapPalette.heart)] {
                    let center = position(point)
                    context.fill(Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)),
                                 with: .color(color))
                }
            }
        }
        .background(StrapPalette.background, in: RoundedRectangle(cornerRadius: 12))
    }
}
