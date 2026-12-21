import Foundation

struct StoredHistoryReading {
    let time: Double
    let heart: HeartReading

    /// The v12/v24 heart layout is validated against Gen4 records. Other
    /// versions are preserved as raw frames until their layouts are verified.
    init?(_ frame: Data) {
        guard frame.count == 104, frame[4] == 0x2f,
              frame[5] == 12 || frame[5] == 24 else { return nil }
        let seconds = Self.littleEndian(frame, at: 11, count: 4)
        let ticks = Self.littleEndian(frame, at: 15, count: 2)
        let bpm = Int(frame[21])
        guard (1_577_836_800...2_208_988_800).contains(seconds),
              ticks < 32_768, (1...240).contains(bpm) else { return nil }
        time = Double(seconds) + Double(ticks) / 32_768
        let count = Int(frame[22])
        let intervals = count <= 4 ? (0..<count).map {
            Double(Self.littleEndian(frame, at: 23 + $0 * 2, count: 2))
        }.filter { (250...2500).contains($0) } : []
        heart = HeartReading(bpm: bpm, intervals: intervals, deviceTime: time)
    }

    fileprivate static func littleEndian(_ frame: Data, at offset: Int, count: Int) -> UInt32 {
        (0..<count).reduce(0) { $0 | UInt32(frame[offset + $1]) << ($1 * 8) }
    }
}

struct StrapHistoryBatch {
    let frames: [Data]
    let end: Data?
    let canAdvance: Bool

    var token: [UInt8]? {
        guard canAdvance, let end else { return nil }
        return Array(end[17..<25])
    }
}

/// Collects complete, CRC-checked frames from the notification channels.
/// Only a started batch with the exact count of distinct frames may advance.
struct StrapHistorySync {
    enum Result {
        case batch(StrapHistoryBatch)
        case complete
        case interrupted(StrapHistoryBatch)
    }

    private var frames: [Data] = []
    private var imuFrames: [Data] = []
    private var uniqueFrames: Set<Data> = []
    private var started = false
    private var completeCountPossible = true
    private var seenTokens: Set<Data> = []

    var hasPendingFrames: Bool { !frames.isEmpty || !imuFrames.isEmpty }

    mutating func markTransportLoss() {
        completeCountPossible = false
    }

    mutating func receive(_ bytes: [UInt8]) -> Result? {
        guard bytes.count >= 11 else { return nil }
        let frame = Data(bytes)
        if frame[4] == 0x31 {
            switch frame[6] {
            case 1:
                guard !started else { return .interrupted(takeBatch()) }
                started = true
            case 2:
                let countMatches = frame.count >= 29 &&
                    StoredHistoryReading.littleEndian(frame, at: 13, count: 4) == frames.count
                let tokenIsNew = frame.count >= 29 && seenTokens.insert(Data(frame[17..<25])).inserted
                return .batch(takeBatch(end: frame,
                                        canAdvance: started && completeCountPossible &&
                                            countMatches && tokenIsNew))
            case 3:
                guard !started else { return .interrupted(takeBatch()) }
                return .complete
            default:
                markTransportLoss()
            }
        } else if frame[4] == 0x34 {
            // Retain historical IMU notifications during a sync. Their role in
            // the WHOOP 4 batch count is unverified, so keep the existing ACK rules.
            if imuFrames.count < 512, uniqueFrames.insert(frame).inserted { imuFrames.append(frame) }
        } else if frame[4] == 0x2f || (started && [0x30, 0x32, 0x35, 0x36, 0x37].contains(frame[4])) {
            if uniqueFrames.insert(frame).inserted { frames.append(frame) }
            else { completeCountPossible = false }
            if !started { completeCountPossible = false }
            if frames.count >= 512 { return .interrupted(takeBatch()) }
        }
        return nil
    }

    mutating func takeBatch(end: Data? = nil, canAdvance: Bool = false) -> StrapHistoryBatch {
        let batch = StrapHistoryBatch(frames: frames + imuFrames, end: end, canAdvance: canAdvance)
        frames = []
        imuFrames = []
        uniqueFrames = []
        started = false
        completeCountPossible = true
        return batch
    }
}

/// Gravity is banked separately from heart rate. Some Gen4 v25 records
/// contain an orientation vector and no verified per-second heart value.
/// The v12/v24 and v25 layouts are documented by the NOOP protocol project.
struct StoredHistoryMotion {
    let time: Double
    let axis: SIMD3<Double>

    init?(_ frame: Data) {
        guard frame.count >= 84, frame[4] == 0x2f else { return nil }
        let seconds = StoredHistoryReading.littleEndian(frame, at: 11, count: 4)
        let ticks = StoredHistoryReading.littleEndian(frame, at: 15, count: 2)
        guard (1_577_836_800...2_208_988_800).contains(seconds), ticks < 32_768 else { return nil }
        let axes: SIMD3<Double>
        switch frame[5] {
        case 12, 24:
            guard frame.count == 104, frame[55] != 0 else { return nil }
            func component(_ offset: Int) -> Double {
                Double(Float(bitPattern: StoredHistoryReading.littleEndian(frame, at: offset, count: 4)))
            }
            axes = .init(component(40), component(44), component(48))
        case 25:
            guard frame.count == 84 else { return nil }
            func component(_ offset: Int) -> Double {
                let bits = UInt16(StoredHistoryReading.littleEndian(frame, at: offset, count: 2))
                return Double(Int16(bitPattern: bits)) / 16_384
            }
            axes = .init(component(73), component(75), component(77))
        default:
            return nil
        }
        let norm = axes.x * axes.x + axes.y * axes.y + axes.z * axes.z
        guard (0.36...1.96).contains(norm) else { return nil }
        axis = axes
        time = Double(seconds) + Double(ticks) / 32_768
    }
}
