import Foundation

enum VitalSignalKind: String, CaseIterable {
    /// The old 0x11 event claim remains in databases as temperatureEvent.
    case temperatureEvent111
    case opticalR11
    case opticalR21
    case historicalV24
}

struct VitalSignal {
    let kind: VitalSignalKind
    let observed: Date
    let deviceToken: String
    let frame: Data

    /// Called only with a frame whose length and payload CRC were verified.
    static func parse(_ frame: [UInt8], at time: Date) -> Self? {
        guard frame.count >= 18 else { return nil }
        let kind: VitalSignalKind
        switch (frame[4], frame[5], frame.count) {
        case (0x30, _, _) where frame[6] == 111 && frame[7] == 0:
            // Capture event 111 for identification. Its physical units have not been verified.
            kind = .temperatureEvent111
        case (0x2b, 11, 1932):
            kind = .opticalR11
        case (0x2b, 21, 1244):
            kind = .opticalR21
        case (0x2f, 24, 104) where V24ResearchFields(frame) != nil:
            kind = .historicalV24
        default:
            return nil
        }
        let header = kind == .temperatureEvent111 ? 8 : 11
        let tokenStart = kind == .historicalV24 ? 7 : header
        let token = frame[tokenStart..<header + 6].map { String(format: "%02x", Int($0)) }.joined()
        return .init(kind: kind, observed: time, deviceToken: token, frame: Data(frame))
    }
}

/// WHOOP 4.0 R11. The frame contains three slot descriptors. Only the first
/// slot's 50-sample lanes have been matched against another record layout.
/// "Populated" does not identify the light's wavelength or the measurement.
/// Protocol evidence: OpenStrap/protocol issues #25 and #89.
struct R11ResearchFields {
    struct Slot {
        let descriptor: Data
        let laneA: [Int32]
        let laneB: [Int32]

        var hasSamples: Bool { laneA.contains { $0 != 0 } || laneB.contains { $0 != 0 } }
    }

    let slots: [Slot]
    var populatedSlots: Int { slots.filter(\.hasSamples).count }

    init?(_ frame: [UInt8]) {
        guard frame.count == 1932, frame[4] == 0x2b, frame[5] == 11 else { return nil }
        slots = [17, 442, 867].map { start in
            func lane(_ offset: Int) -> [Int32] {
                (0..<50).map { index in
                    Int32(bitPattern: Gen4Bytes.u32(frame, offset + index * 4))
                }
            }
            return Slot(descriptor: Data(frame[start..<(start + 25)]),
                        laneA: lane(start + 25), laneB: lane(start + 225))
        }
    }
}

/// A provisional research view of the v24 tail. Deliberately exposes raw
/// fields only. No °C or saturation follows from these integers.
/// Reference: OpenStrap/protocol v24_status.dart, revision 0a7160d.
struct V24ResearchFields {
    let timestamp: UInt32
    let thermalCandidate: UInt16
    let opticalDriveCodes: [UInt8]
    let measurementCandidate: UInt8

    init?(_ frame: [UInt8]) {
        guard frame.count == 104, frame[4] == 0x2f, frame[5] == 24 else { return nil }
        let controls = [78, 80, 82]
        guard controls.enumerated().allSatisfy({ Int(frame[$0.element] & 0xf) == $0.offset }) else { return nil }
        timestamp = Gen4Bytes.u32(frame, 11)
        guard (1_577_836_800...2_208_988_800).contains(timestamp) else { return nil }
        thermalCandidate = UInt16(frame[76]) | UInt16(frame[77]) << 8
        opticalDriveCodes = controls.map { frame[$0 + 1] & 0xf }
        measurementCandidate = frame[86]
    }
}

private enum Gen4Bytes {
    static func u32(_ frame: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(frame[offset]) | UInt32(frame[offset + 1]) << 8 |
        UInt32(frame[offset + 2]) << 16 | UInt32(frame[offset + 3]) << 24
    }
}

struct VitalsSnapshot {
    let breathing: BreathingEstimate?
    let temperatureEvent: Date?
    let opticalSignal: Date?
    let populatedOpticalSlots: Int?
    let historicalResearchPacket: Date?
}

struct RecentSensorCoverage {
    static let duration: TimeInterval = 300
    let pulseSeconds: Int
    let beatIntervals: Int
    let minutesWithBeatIntervals: Int
    let motionSamples: Int
    let lastPulse: Date?
    let lastBPM: Int?
}
