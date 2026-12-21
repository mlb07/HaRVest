import SwiftUI

/// Which hand or side the wearer uses in each kind of sport.
enum SportHand: String, CaseIterable, Identifiable {
    case throwing, racket, shooting, batting, golf, boxing

    var id: Self { self }
    var key: String { "harvest.\(rawValue)Hand" }

    var title: String {
        switch self {
        case .throwing: "Throwing hand"
        case .racket: "Racket or paddle hand"
        case .shooting: "Shooting hand"
        case .batting: "Batting side"
        case .golf: "Golf swing"
        case .boxing: "Boxing stance"
        }
    }

    var sports: String {
        switch self {
        case .throwing: "Baseball, football, volleyball, bowling, frisbee"
        case .racket: "Tennis, pickleball, badminton, table tennis"
        case .shooting: "Basketball"
        case .batting: "Baseball, softball, cricket"
        case .golf: "Golf"
        case .boxing: "Boxing, kickboxing"
        }
    }

    var choices: [(value: String, title: String)] {
        switch self {
        case .throwing, .racket, .shooting: [("left", "Left"), ("right", "Right")]
        case .batting: [("left", "Left"), ("right", "Right"), ("switch", "Switch")]
        case .golf: [("left", "Left-handed"), ("right", "Right-handed")]
        case .boxing: [("right", "Orthodox"), ("left", "Southpaw")]
        }
    }

    /// The setting that says which arm does the work in an activity.
    init?(for activity: WorkoutActivity) {
        switch activity.kind {
        case .tennis, .pickleball: self = .racket
        case .basketball: self = .shooting
        case .baseball: self = .throwing
        case .golf: self = .golf
        case .boxing: self = .boxing
        case .other:
            switch activity.title.lowercased() {
            case "badminton", "table tennis", "ping pong", "squash", "racquetball", "padel", "paddle tennis": self = .racket
            case "softball", "football", "flag football", "volleyball", "bowling", "frisbee", "ultimate frisbee",
                 "cricket", "catch", "handball", "darts": self = .throwing
            case "kickboxing": self = .boxing
            default: return nil
            }
        default: return nil
        }
    }
}

/// The wrist the strap is on and the wearer’s side in each sport.
struct WearSettings: Equatable {
    static let wristKey = "harvest.strapWrist"

    var strapWrist = ""
    var hands: [SportHand: String] = [:]

    init(strapWrist: String = "", hands: [SportHand: String] = [:]) {
        self.strapWrist = strapWrist
        self.hands = hands
    }

    init(_ defaults: UserDefaults) {
        strapWrist = defaults.string(forKey: Self.wristKey) ?? Self.builtIn(Self.wristKey)
        for hand in SportHand.allCases {
            hands[hand] = defaults.string(forKey: hand.key) ?? Self.builtIn(hand.key)
        }
    }

    /// Wrist and racket hand can be set when the app is built.
    static func builtIn(_ key: String) -> String {
        let name = key == wristKey ? "HarvestStrapWrist" : (key == SportHand.racket.key ? "HarvestRacketHand" : nil)
        return name.flatMap { Bundle.main.object(forInfoDictionaryKey: $0) as? String } ?? ""
    }

    /// What the strap’s arm does in an activity: “playing” or “other” when one hand holds the
    /// racket or ball, “lead” or “trail” in golf and boxing. Nil when it isn’t known or doesn’t apply.
    func strapArm(in activity: WorkoutActivity) -> String? {
        guard let hand = SportHand(for: activity), let side = hands[hand],
              ["left", "right"].contains(side), ["left", "right"].contains(strapWrist) else { return nil }
        switch hand {
        // A right-handed golfer and an orthodox boxer both lead with the left arm.
        case .golf, .boxing: return strapWrist == side ? "trail" : "lead"
        default: return strapWrist == side ? "playing" : "other"
        }
    }
}

struct SportHandsScreen: View {
    @AppStorage(WearSettings.wristKey) private var strapWrist = WearSettings.builtIn(WearSettings.wristKey)

    var body: some View {
        List {
            Section {
                Picker("Strap wrist", selection: $strapWrist) {
                    Text("Not set").tag("")
                    Text("Left").tag("left")
                    Text("Right").tag("right")
                }
            }
            Section {
                ForEach(SportHand.allCases) { SportHandRow(hand: $0, strapWrist: strapWrist) }
            } header: {
                Text("Your side in each sport")
            } footer: {
                Text("HaRVest adds these to your training data so future models can learn from them. They don’t change how workouts are named yet. Sports can be harder to recognize when the strap is on your other arm.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(StrapPalette.background)
        .navigationTitle("Sport hands")
    }
}

private struct SportHandRow: View {
    let hand: SportHand
    let strapWrist: String
    @AppStorage private var side: String

    init(hand: SportHand, strapWrist: String) {
        self.hand = hand
        self.strapWrist = strapWrist
        _side = AppStorage(wrappedValue: WearSettings.builtIn(hand.key), hand.key)
    }

    private var onOtherArm: Bool {
        [.throwing, .racket, .shooting].contains(hand) && !side.isEmpty && !strapWrist.isEmpty && side != strapWrist
    }

    var body: some View {
        Picker(selection: $side) {
            Text("Not set").tag("")
            ForEach(hand.choices, id: \.value) { Text($0.title).tag($0.value) }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(hand.title)
                Text(hand.sports).font(.caption).foregroundStyle(.secondary)
                if onOtherArm {
                    Text("Strap is on your other arm")
                        .font(.caption).foregroundStyle(StrapPalette.accent)
                }
            }
        }
    }
}
