import Foundation

struct HeartReading {
    enum Source: String { case compact, standard, rawMotion }

    let bpm: Int
    let intervals: [Double]
    let deviceTime: Double?
    let source: Source

    init(bpm: Int, intervals: [Double], deviceTime: Double? = nil, source: Source = .compact) {
        self.bpm = bpm
        self.intervals = intervals
        self.deviceTime = deviceTime
        self.source = source
    }

    /// Bluetooth SIG Heart Rate Measurement, used when the vendor stream is silent.
    static func standard(_ data: Data) -> Self? {
        let bytes = [UInt8](data)
        guard let flags = bytes.first, flags & 0x06 != 0x04 else { return nil }
        let wide = flags & 1 != 0
        let rateEnd = wide ? 3 : 2
        let intervalStart = rateEnd + (flags & 0x08 == 0 ? 0 : 2)
        guard bytes.count >= intervalStart else { return nil }
        let bpm = wide ? u16(bytes, 1) : Int(bytes[1])
        guard (1...240).contains(bpm) else { return nil }
        if flags & 0x10 == 0 {
            return bytes.count == intervalStart ? .init(bpm: bpm, intervals: [], source: .standard) : nil
        }
        let length = bytes.count - intervalStart
        guard length > 0, length.isMultiple(of: 2) else { return nil }
        let intervals = stride(from: intervalStart, to: bytes.count, by: 2)
            .map { Double(u16(bytes, $0)) * 1000 / 1024 }
            .filter { (250...2500).contains($0) }
        return .init(bpm: bpm, intervals: intervals, source: .standard)
    }

    static func vendor(_ frame: [UInt8]) -> Self? {
        let offset: Int
        switch frame.count {
        case 28: offset = 12
        case 35: offset = 21
        default: return nil
        }
        let bpm = Int(frame[offset])
        guard (1...240).contains(bpm) else { return nil }
        let reportedCount = Int(frame[offset + 1])
        let count = reportedCount <= 4 ? reportedCount : 0
        let intervals = (0..<count).map { Double(u16(frame, offset + 2 + 2 * $0)) }
        var deviceTime: Double?
        if frame.count == 28, frame[4] == 0x28, frame[5] == 2, frame[22] == 1 {
            // Live revision 2 carries the strap's clock.
            deviceTime = StrapClock.timestamp(frame, at: 6)
        }
        return Self(bpm: bpm, intervals: intervals, deviceTime: deviceTime)
    }

    /// Gen4 R10 embeds the same measurement stamped by the compact stream.
    /// Only the verified frame length and revision are used for overnight input.
    static func rawMotion(_ frame: [UInt8]) -> Self? {
        guard frame.count == 1_928, frame[4] == 0x2b, frame[5] == 10,
              let time = StrapClock.timestamp(frame, at: 11) else { return nil }
        let bpm = Int(frame[21])
        guard (1...240).contains(bpm) else { return nil }
        let count = Int(frame[22])
        let intervals = count <= 4 ? (0..<count).map { Double(u16(frame, 23 + 2 * $0)) } : []
        return Self(bpm: bpm, intervals: intervals, deviceTime: time, source: .rawMotion)
    }
}

/// The strap's own raw counter. This is not a step total.
/// Counter and sequence fields adapted from Atria (MIT).
struct R10StepCounterSample: Equatable {
    let deviceTime: Double
    let sequence: UInt16
    let counter: UInt16

    init?(_ frame: [UInt8]) {
        guard frame.count == 1_928, frame[4] == 0x2b, frame[5] == 10,
              frame[1_292..<1_297].elementsEqual([0, 1, 0, 0, 0]),
              let deviceTime = StrapClock.timestamp(frame, at: 11) else { return nil }
        self.deviceTime = deviceTime
        sequence = UInt16(u16(frame, 7))
        counter = UInt16(u16(frame, 1_297))
    }
}

func vendorBatteryPercent(_ frame: [UInt8]) -> Int? {
    guard frame.count >= 15, frame[4] == 0x24, frame[6] == 0x1a, frame[8] == 0x01 else { return nil }
    let tenths = u16(frame, 9)
    return (0...1_000).contains(tenths) ? Int((Double(tenths) / 10).rounded()) : nil
}

enum StrapClock {
    /// A strap that ran flat can lose its clock, and then it holds back stored readings
    /// or dates them wrongly. Firmware versions expect 9 or 8 bytes and accept the wrong
    /// length without using it, so the live timestamps have to confirm the result.
    struct Check {
        private(set) var attempts = 0
        private var wrong = 0
        private var lastSent: Date?

        /// Call with each compact heart packet, the only live packet that always has the strap's time.
        mutating func note(_ frame: [UInt8], received: Date) {
            guard frame.count == 28, frame[4] == 0x28, frame[5] == 2 else { return }
            if StrapClock.observed(StrapClock.timestamp(frame, at: 6), received: received) == nil {
                wrong += 1
            } else {
                wrong = 0
                attempts = 0
            }
        }

        /// Late Bluetooth deliveries look wrong for a moment, so this waits for a steady run.
        mutating func payload(at now: Date) -> [UInt8]? {
            guard wrong >= 10, attempts < 4,
                  lastSent.map({ now.timeIntervalSince($0) >= 30 }) ?? true,
                  let seconds = StrapAlarmPacket.seconds(now) else { return nil }
            let padding = attempts.isMultiple(of: 2) ? 5 : 4
            attempts += 1
            wrong = 0
            lastSent = now
            return seconds + [UInt8](repeating: 0, count: padding)
        }
    }

    /// Gen4 timestamps contain Unix seconds and 1/32768-second ticks.
    static func timestamp(_ frame: [UInt8], at offset: Int) -> Double? {
        guard frame.count >= offset + 6 else { return nil }
        let seconds = u16(frame, offset) | (u16(frame, offset + 2) << 16)
        let ticks = u16(frame, offset + 4)
        guard (1_577_836_800...2_208_988_800).contains(seconds), ticks < 32_768 else { return nil }
        return Double(seconds) + Double(ticks) / 32_768
    }

    /// Preserve the measurement time when Bluetooth buffered a recent packet.
    /// A reset or badly skewed device clock falls back to the phone's time.
    static func observed(_ deviceTime: Double?, received: Date) -> Date? {
        guard let deviceTime else { return nil }
        let delay = received.timeIntervalSince1970 - deviceTime
        guard (-2...120).contains(delay) else { return nil }
        return min(received, Date(timeIntervalSince1970: deviceTime))
    }
}

private func u16(_ bytes: [UInt8], _ offset: Int) -> Int {
    Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
}

struct StrapFrames {
    private var pending: [UInt8] = []
    private var resynchronizing = false
    private(set) var discarded: UInt64 = 0

    static func command(_ number: UInt8, sequence: UInt8, payload: [UInt8] = [0]) -> Data {
        frame([0x23, sequence, number] + payload)
    }

    /// Adds the start byte, length and checksums that every strap packet has.
    static func frame(_ body: [UInt8]) -> Data {
        let size = body.count + 4
        let length = [UInt8(truncatingIfNeeded: size), UInt8(truncatingIfNeeded: size >> 8)]
        let checksum = crc32(body[...])
        let tail = stride(from: 0, to: 32, by: 8).map { UInt8(truncatingIfNeeded: checksum >> $0) }
        return Data([0xaa] + length + [crc8(length[...])] + body + tail)
    }

    mutating func append(_ data: Data) -> [[UInt8]] {
        pending.append(contentsOf: data)
        var frames: [[UInt8]] = []
        var index = 0
        var partial: Int?
        while pending.count - index >= 4 {
            let size = u16(pending, index + 1)
            guard pending[index] == 0xaa, (7...8192).contains(size),
                  Self.crc8(pending[(index + 1)..<(index + 3)]) == pending[index + 3] else {
                index += 1
                discarded &+= 1
                continue
            }
            let end = index + size + 4
            if end > pending.count {
                guard resynchronizing else { break }
                if partial == nil { partial = index }
                index += 1
                continue
            }
            let checksum = (0..<4).reduce(UInt32(0)) {
                $0 | UInt32(pending[end - 4 + $1]) << (8 * $1)
            }
            let body = pending[(index + 4)..<(end - 4)]
            if checksum == Self.crc32(body) ||
                checksum == Self.crc32(body, seed: 0x54764834, final: 0x0ffa5f26) {
                frames.append(Array(pending[index..<end]))
                resynchronizing = false
                partial = nil
                index = end
            } else {
                discarded &+= 1
                // A missing radio fragment can make the announced length eat
                // the start of the next genuine frame. Search for a CRC match.
                resynchronizing = true
                index += 1
            }
        }
        pending.removeFirst(partial ?? index)
        return frames
    }

    private static func crc8(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        bytes.reduce(0) { value, byte in
            (0..<8).reduce(value ^ byte) { crc, _ in
                (crc << 1) ^ (crc & 0x80 == 0 ? 0 : 0x07)
            }
        }
    }

    private static func crc32(
        _ bytes: ArraySlice<UInt8>, seed: UInt32 = 0xffffffff, final: UInt32 = 0xffffffff
    ) -> UInt32 {
        bytes.reduce(seed) { value, byte in
            (0..<8).reduce(value ^ UInt32(byte)) { crc, _ in
                (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320)
            }
        } ^ final
    }
}
