import Foundation

/// Skin temperature from one stored strap record.
///
/// The strap's own scale reads as tenths of a degree Celsius. It has not been compared
/// with a thermometer, so the app shows only the change from the wearer's own usual.
struct StoredSkinTemperature {
    let time: Double
    let celsius: Double

    init?(_ frame: Data) {
        // A valid pulse in the same record means the strap was being worn.
        guard frame.count == 104, let worn = StoredHistoryReading(frame),
              let fields = V24ResearchFields([UInt8](frame)),
              (200...450).contains(fields.thermalCandidate) else { return nil }
        time = worn.time
        celsius = Double(fields.thermalCandidate) / 10
    }
}

struct SkinTemperatureMinute {
    let time: Date
    let celsius: Double
}

struct NightSkinTemperature: Identifiable, Equatable {
    let windowEnd: Date
    let strap: String
    let celsius: Double
    /// Difference from the middle of the wearer's last 28 nights.
    var change: Double? = nil
    /// Earlier nights the usual is based on.
    var earlierNights = 0
    var id: Date { windowEnd }
}

enum SkinTemperature {
    static let nightsForUsual = 7
    /// Skin sits within this many degrees of the night's middle once the strap has warmed up.
    /// Readings further below come from warming up or from a strap lying off the wrist.
    private static let settled = 2.0

    static func night(_ minutes: [SkinTemperatureMinute], in night: DateInterval) -> Double? {
        let values = minutes.filter { $0.time >= night.start && $0.time < night.end }.map(\.celsius)
        guard values.count >= 180, Double(values.count) >= night.duration / 60 * 0.5,
              let middle = median(values) else { return nil }
        let worn = values.filter { abs($0 - middle) <= settled }
        guard worn.count * 5 >= values.count * 4 else { return nil }
        return worn.reduce(0, +) / Double(worn.count)
    }

    /// Two straps can read differently, so a night is only compared with nights from the same strap.
    static func compared(_ nights: [NightSkinTemperature]) -> [NightSkinTemperature] {
        nights.map { night in
            var result = night
            let earlier = NightSignals.earlier(than: night.windowEnd, in: nights.filter { $0.strap == night.strap }
                .map { ($0.windowEnd, $0.celsius) })
            result.earlierNights = earlier.count
            result.change = earlier.count >= nightsForUsual ? median(earlier).map { night.celsius - $0 } : nil
            return result
        }
    }
}

/// Compares a night with the wearer's own last four weeks.
enum NightSignals: String, CaseIterable {
    case skinTemperature, restingPulse, breathing, heartRateVariability

    static let nightsNeeded = 14

    var title: String {
        switch self {
        case .skinTemperature: "skin temperature up"
        case .restingPulse: "resting pulse up"
        case .breathing: "breathing rate up"
        case .heartRateVariability: "HRV down"
        }
    }

    /// "Skin temperature up and resting pulse up"
    static func summary(_ signals: [Self]) -> String {
        let text = signals.map(\.title).formatted(.list(type: .and))
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Ordinary night-to-night differences smaller than this never count as unusual.
    private var smallestSpread: Double {
        switch self {
        case .skinTemperature: 0.2
        case .restingPulse: 1.5
        case .breathing: 0.3
        case .heartRateVariability: 5
        }
    }

    static func earlier(than end: Date, in nights: [(Date, Double)]) -> [Double] {
        nights.filter { (0.75...28.25).contains(end.timeIntervalSince($0.0) / 86_400) }.map(\.1)
    }

    /// How far a night sits from usual, in units of the wearer's own night-to-night spread.
    private func distance(on end: Date, in nights: [(Date, Double)]) -> Double? {
        let earlier = Self.earlier(than: end, in: nights)
        guard let value = nights.first(where: { $0.0 == end })?.1, earlier.count >= Self.nightsNeeded,
              let usual = median(earlier), let spread = median(earlier.map { abs($0 - usual) }) else { return nil }
        let units = (value - usual) / max(1.4826 * spread, smallestSpread)
        return self == .heartRateVariability ? -units : units
    }

    /// The signals that stand out. Empty unless skin temperature and at least one other do.
    static func unusual(on end: Date, nights: [Self: [(Date, Double)]]) -> [Self] {
        let raised = allCases.filter { signal in
            nights[signal].flatMap { signal.distance(on: end, in: $0) }.map { $0 > 2 } ?? false
        }
        return raised.count >= 2 && raised.contains(.skinTemperature) ? raised : []
    }
}
