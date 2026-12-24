import Compression
import Foundation

/// Stores strap packets in less space without losing a bit. Everything packed is unpacked
/// and compared first. A packet that doesn't come back exactly is kept as it arrived.
enum FramePacking {
    // MARK: Full motion packets

    /// Strap packets start with 0xAA, so this first byte marks a packed one.
    private static let packedMotion: UInt8 = 1
    private static let motionLength = 1928

    /// Where a motion packet keeps its series of 100 values: acceleration and rotation
    /// in three directions as 16 bits, then one 32-bit series.
    private static let series: [(offset: Int, wide: Bool)] =
        [89, 289, 489, 692, 892, 1092].map { ($0, false) } + [(1524, true)]
    private static let samples = 100
    private static let blockLength = 20
    private static let other: [Int] = {
        let used = Set(series.flatMap { Array($0.offset..<$0.offset + samples * ($0.wide ? 4 : 2)) })
        return (0..<motionLength).filter { !used.contains($0) }
    }()

    static func pack(_ frame: [UInt8]) -> [UInt8] {
        guard frame.count == motionLength, frame[0] != packedMotion else { return frame }
        var packed = [packedMotion]
        appendRest(of: frame, to: &packed)
        var bits = BitWriter()
        for part in series {
            let values = (0..<samples).map { index -> Int in
                let at = part.offset + index * (part.wide ? 4 : 2)
                let low = UInt16(frame[at]) | UInt16(frame[at + 1]) << 8
                guard part.wide else { return Int(Int16(bitPattern: low)) }
                return Int(Int32(bitPattern: UInt32(low) | UInt32(frame[at + 2]) << 16 | UInt32(frame[at + 3]) << 24))
            }
            append(values, to: &bits)
        }
        packed += bits.finished
        return packed.count < frame.count && unpack(packed) == frame ? packed : frame
    }

    /// The original packet, or nil when a packed one is damaged.
    static func unpack(_ stored: [UInt8]) -> [UInt8]? {
        guard stored.first == packedMotion else { return stored }
        var frame = [UInt8](repeating: 0, count: motionLength)
        guard let start = readRest(of: stored, into: &frame) else { return nil }
        var bits = BitReader(bytes: stored, position: start * 8)
        for part in series {
            guard let values = read(from: &bits) else { return nil }
            for (index, value) in values.enumerated() {
                let at = part.offset + index * (part.wide ? 4 : 2)
                let raw = UInt32(truncatingIfNeeded: value)
                for byte in 0..<(part.wide ? 4 : 2) { frame[at + byte] = UInt8(truncatingIfNeeded: raw >> (8 * byte)) }
            }
        }
        return frame
    }

    /// The bytes outside the series are mostly zero: a count of zeros, a count of others, the others.
    private static func appendRest(of frame: [UInt8], to packed: inout [UInt8]) {
        var index = 0
        while index < other.count {
            var zeros = 0
            while index < other.count, zeros < 255, frame[other[index]] == 0 { zeros += 1; index += 1 }
            let start = index
            // A single zero costs less inside a run than starting a new one.
            while index < other.count, index - start < 255 {
                if frame[other[index]] == 0, index + 1 >= other.count || frame[other[index + 1]] == 0 { break }
                index += 1
            }
            packed += [UInt8(zeros), UInt8(index - start)]
            packed += other[start..<index].map { frame[$0] }
        }
    }

    private static func readRest(of stored: [UInt8], into frame: inout [UInt8]) -> Int? {
        var at = 1, index = 0
        while index < other.count {
            guard at + 1 < stored.count else { return nil }
            index += Int(stored[at])
            let count = Int(stored[at + 1])
            at += 2
            guard count > 0 || stored[at - 2] > 0, index + count <= other.count, at + count <= stored.count else { return nil }
            for offset in 0..<count { frame[other[index + offset]] = stored[at + offset] }
            index += count
            at += count
        }
        return at
    }

    /// Movement is smooth, so each value is stored as its distance from where the last few
    /// were heading. Small distances take few bits (Rice coding, sized for every 20 values).
    private static func append(_ values: [Int], to bits: inout BitWriter) {
        let choices = (0...3).map { order in
            (1..<values.count).map { fold(values[$0] - predicted(values, at: $0, order: order)) }
        }
        let costs = choices.map { distances in
            stride(from: 0, to: distances.count, by: blockLength).reduce(0) {
                $0 + bestSize(distances[$1..<min($1 + blockLength, distances.count)]).cost
            }
        }
        let order = costs.indices.min { costs[$0] < costs[$1] }!
        bits.append(UInt64(order), count: 2)
        bits.append(UInt64(UInt32(truncatingIfNeeded: values[0])), count: 32)
        for start in stride(from: 0, to: choices[order].count, by: blockLength) {
            let block = choices[order][start..<min(start + blockLength, choices[order].count)]
            let size = bestSize(block).size
            bits.append(UInt64(size), count: 5)
            for distance in block {
                bits.appendUnary(distance >> size)
                bits.append(UInt64(distance & ((1 << size) - 1)), count: size)
            }
        }
    }

    private static func read(from bits: inout BitReader) -> [Int]? {
        guard let order = bits.read(2), let first = bits.read(32) else { return nil }
        var values = [Int(Int32(bitPattern: UInt32(first)))]
        while values.count < samples {
            guard let size = bits.read(5) else { return nil }
            for _ in 0..<min(blockLength, samples - values.count) {
                guard let high = bits.readUnary(), let low = bits.read(Int(size)) else { return nil }
                let folded = high << Int(size) | Int(low)
                let distance = folded & 1 == 0 ? folded >> 1 : -(folded >> 1) - 1
                values.append(predicted(values, at: values.count, order: Int(order)) &+ distance)
            }
        }
        return values
    }

    private static func predicted(_ values: [Int], at index: Int, order: Int) -> Int {
        switch min(order, index) {
        case 0: 0
        case 1: values[index - 1]
        case 2: 2 &* values[index - 1] &- values[index - 2]
        default: 3 &* values[index - 1] &- 3 &* values[index - 2] &+ values[index - 3]
        }
    }

    private static func fold(_ value: Int) -> Int { value >= 0 ? 2 * value : -2 * value - 1 }

    private static func bestSize(_ block: ArraySlice<Int>) -> (size: Int, cost: Int) {
        var best = (size: 0, cost: Int.max)
        for size in 0..<32 {
            let cost = block.reduce(5) { $0 + ($1 >> size) + 1 + size }
            if cost < best.cost { best = (size, cost) }
        }
        return best
    }

    // MARK: Stored records

    /// Packs records of one length. Neighbors are nearly alike, so each byte is stored as its
    /// change from the record before, one byte position at a time, then compressed.
    static func pack(records: [Data]) -> Data? {
        guard let length = records.first?.count, length > 0, length <= Int(UInt16.max), records.count <= Int(UInt16.max),
              records.allSatisfy({ $0.count == length }) else { return nil }
        let rows = records.map { [UInt8]($0) }
        var changes: [UInt8] = []
        changes.reserveCapacity(length * rows.count)
        for column in 0..<length {
            var last: UInt8 = 0
            for row in rows { changes.append(row[column] &- last); last = row[column] }
        }
        var output = [UInt8](repeating: 0, count: changes.count + 256)
        let size = compression_encode_buffer(&output, output.count, changes, changes.count, nil, COMPRESSION_ZLIB)
        guard size > 0 else { return nil }
        let packed = Data([UInt8(length & 255), UInt8(length >> 8), UInt8(rows.count & 255), UInt8(rows.count >> 8)] + output[..<size])
        return unpackRecords(packed) == records.map { Data($0) } ? packed : nil
    }

    static func unpackRecords(_ packed: Data) -> [Data]? {
        let bytes = [UInt8](packed)
        guard bytes.count > 4 else { return nil }
        let length = Int(bytes[0]) | Int(bytes[1]) << 8, count = Int(bytes[2]) | Int(bytes[3]) << 8
        guard length > 0, count > 0 else { return nil }
        // One spare byte shows when the contents are longer than they claim.
        var changes = [UInt8](repeating: 0, count: length * count + 1)
        let body = Array(bytes[4...])
        guard compression_decode_buffer(&changes, changes.count, body, body.count, nil, COMPRESSION_ZLIB) == length * count else { return nil }
        var rows = [[UInt8]](repeating: [UInt8](repeating: 0, count: length), count: count)
        for column in 0..<length {
            var last: UInt8 = 0
            for row in 0..<count {
                last = last &+ changes[column * count + row]
                rows[row][column] = last
            }
        }
        return rows.map { Data($0) }
    }
}

private struct BitWriter {
    private var bytes: [UInt8] = []
    private var held: UInt64 = 0
    private var count = 0

    var finished: [UInt8] { count > 0 ? bytes + [UInt8(truncatingIfNeeded: held << (8 - count))] : bytes }

    mutating func append(_ value: UInt64, count added: Int) {
        for bit in stride(from: added - 1, through: 0, by: -1) {
            held = held << 1 | (value >> bit & 1)
            count += 1
            if count == 8 { bytes.append(UInt8(truncatingIfNeeded: held)); held = 0; count = 0 }
        }
    }

    mutating func appendUnary(_ value: Int) {
        for _ in 0..<value { append(1, count: 1) }
        append(0, count: 1)
    }
}

private struct BitReader {
    let bytes: [UInt8]
    var position: Int

    mutating func read(_ count: Int) -> UInt64? {
        guard position + count <= bytes.count * 8 else { return nil }
        var value: UInt64 = 0
        for _ in 0..<count {
            value = value << 1 | UInt64(bytes[position >> 3] >> (7 - UInt8(position & 7)) & 1)
            position += 1
        }
        return value
    }

    mutating func readUnary() -> Int? {
        var value = 0
        while let bit = read(1) {
            if bit == 0 { return value }
            value += 1
        }
        return nil
    }
}
