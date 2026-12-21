import Foundation
import simd

struct MotionPattern {
    let impact: Double
    let rotation: Double
    let cadence: Double?
    var accelerationChange: Double? = nil
}

struct StrapMovement {
    private let observations: [SIMD3<Double>]
    private let accelerationChange: Double
    let activity: Double

    init?(frame: [UInt8]) {
        guard frame.count == 1928, frame[4] == 0x2b, frame[5] == 10 else { return nil }
        func sample(_ offset: Int) -> Double {
            let word = UInt16(frame[offset]) | UInt16(frame[offset + 1]) << 8
            return Double(Int16(bitPattern: word)) / 4096
        }

        let raw = (0..<100).map { index in
            let byte = index * 2
            return SIMD3(sample(89 + byte), sample(289 + byte), sample(489 + byte))
        }
        self.init(samples: raw)
    }

    init?(samples raw: [SIMD3<Double>]) {
        guard raw.count >= 80 else { return nil }
        let mean = raw.reduce(.zero, +) / Double(raw.count)
        guard (0.25...2.25).contains(simd_length_squared(mean)) else { return nil }
        activity = sqrt(raw.reduce(0) { $0 + simd_length_squared($1 - mean) } / Double(raw.count))
        // Keep a high-frequency change feature before the cadence downsampling.
        // The norm is independent of how the strap axes face on the wrist.
        let changes = zip(raw, raw.dropFirst()).map { simd_length($1 - $0) * Double(raw.count) }.sorted()
        accelerationChange = changes[changes.count * 9 / 10]
        // Boxcar-filter to roughly 20 Hz before saving only compact features.
        observations = (0..<20).map { index in
            let start = index * raw.count / 20
            let end = (index + 1) * raw.count / 20
            return raw[start..<end].reduce(.zero, +) / Double(end - start)
        }
    }

    static func pattern(_ frames: [StrapMovement]) -> MotionPattern? {
        guard frames.count >= 3 else { return nil }
        let signal = frames.flatMap(\.observations)
        let magnitudes = signal.map { simd_length($0) }
        let mean = magnitudes.reduce(0, +) / Double(magnitudes.count)
        let impact = sqrt(magnitudes.reduce(0) { $0 + pow($1 - mean, 2) } / Double(magnitudes.count))
        let direction = stride(from: 0, to: signal.count - 3, by: 4).map { start in
            signal[start..<(start + 4)].reduce(.zero, +) / 4
        }
        let center = direction.reduce(.zero, +) / Double(direction.count)
        let spread = direction.map { simd_length($0 - center) }.sorted()
        let rotation = spread[spread.count * 9 / 10]

        let meanVector = signal.reduce(.zero, +) / Double(signal.count)
        let centered = signal.map { $0 - meanVector }
        let maximumLag = min(48, signal.count / 2)
        let correlation: [Double] = (0...maximumLag).map { lag in
            var cross = 0.0
            var first = 0.0
            var second = 0.0
            for index in lag..<centered.count {
                cross += simd_dot(centered[index], centered[index - lag])
                first += simd_length_squared(centered[index])
                second += simd_length_squared(centered[index - lag])
            }
            let denominator = sqrt(first * second)
            return denominator > 0.01 ? cross / denominator : 0
        }
        let lag = (6..<maximumLag).first { lag in
            correlation[lag] >= 0.60 && correlation[lag] >= correlation[lag - 1] &&
                correlation[lag] > correlation[lag + 1]
        }
        return .init(impact: impact, rotation: rotation, cadence: lag.map { 20 / Double($0) },
                     accelerationChange: median(frames.map(\.accelerationChange)))
    }
}

/// Gen 4 live IMU packet 0x33. The device second and frame index let us build
/// a single motion observation per second without counting duplicate frames.
struct CompactMotionPacket {
    let second: UInt32
    let index: UInt16
    let samples: [SIMD3<Double>]

    init?(_ frame: [UInt8]) {
        guard frame.count >= 92, frame[4] == 0x33 else { return nil }
        func word(_ offset: Int) -> UInt16 {
            UInt16(frame[offset]) | UInt16(frame[offset + 1]) << 8
        }
        second = UInt32(word(8)) | UInt32(word(10)) << 16
        guard (1_577_836_800...2_208_988_800).contains(second) else { return nil }
        index = word(18)
        func coordinate(_ offset: Int) -> Double {
            Double(Int16(bitPattern: word(offset))) / 4096
        }
        samples = (0..<10).map { sample in
            SIMD3(coordinate(28 + 2 * sample), coordinate(48 + 2 * sample), coordinate(68 + 2 * sample))
        }
    }
}

struct CompactMotionSecond {
    let second: UInt32
    private var frames: [CompactMotionPacket] = []

    init(second: UInt32) { self.second = second }

    mutating func append(_ packet: CompactMotionPacket) {
        guard packet.second == second, frames.count < 12,
              !frames.contains(where: { $0.index == packet.index }) else { return }
        frames.append(packet)
    }

    var movement: StrapMovement? {
        // Use complete enough spans for cadence features. Arrival order is the
        // wire order, including when the 16-bit frame index wraps.
        let indexSteps = Set(zip(frames, frames.dropFirst()).map { $1.index &- $0.index })
        guard indexSteps == [1] || indexSteps == [10] else { return nil }
        return StrapMovement(samples: frames.flatMap(\.samples))
    }
}
