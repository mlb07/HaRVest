import Foundation
import SwiftUI

/// Remembers whether the strap may still be sending full motion. The strap can keep streaming after a
/// dropped link, so leaving isn't finished until it has accepted "motion off".
struct MotionStream: Equatable {
    private(set) var mayBeOn: Bool
    private var askedForOff = false

    init(mayBeOn: Bool = false) { self.mayBeOn = mayBeOn }

    mutating func wrote(on: Bool) {
        askedForOff = !on
        if on { mayBeOn = true }
    }

    /// The strap answered the last request. A dropped link never gets here, so the doubt stays.
    mutating func answered(accepted: Bool) {
        if askedForOff && accepted { mayBeOn = false }
        askedForOff = false
    }
}

/// What the wearer asked for while motion might still be on.
enum LeaveRequest: String { case pause, forget }

/// When this copy of the app stops opening. A free install lasts 7 days; App Store builds have no date.
enum InstallExpiry {
    /// Full motion stops this long before the end, because an app that can't open can't turn it off.
    static let motionMargin: TimeInterval = 30 * 60

    static let installed: Date? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        .flatMap { try? Data(contentsOf: $0) }.flatMap(date(in:))

    /// The profile is a signed wrapper around a readable property list.
    static func date(in profile: Data) -> Date? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex) else { return nil }
        let list = try? PropertyListSerialization.propertyList(from: profile[start.lowerBound..<end.upperBound], format: nil)
        return (list as? [String: Any])?["ExpirationDate"] as? Date
    }

    static func motionAllowed(expires: Date?, at now: Date) -> Bool {
        expires.map { now < $0.addingTimeInterval(-motionMargin) } ?? true
    }
}

/// An unfinished disconnect, on Today and Device.
struct LeavingNotice: View {
    @ObservedObject var capture: Capture

    var body: some View {
        if capture.leaving != nil {
            VStack(alignment: .leading, spacing: 8) {
                Label("Turning motion off", systemImage: "antenna.radiowaves.left.and.right").font(.headline)
                Text("Keep the strap near this iPhone with Bluetooth on. Don’t delete HaRVest yet.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Stop without the strap") { capture.leaveWithoutStrap() }.font(.footnote)
                Text("The strap may keep sending motion and lose charge faster until HaRVest next connects.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
