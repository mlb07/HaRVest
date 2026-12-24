import Accelerate
import Foundation

/// Small networks that vote on how likely each breathing rate is, every half minute of the night.
/// They read a picture of the night: time down, breathing rate across.
final class BreathingNetwork {
    static let rates = (0...96).map { 6 + Double($0) / 4 }

    /// Without `BreathingModel.bin`, no breathing rate is shown.
    static var shared: BreathingNetwork? = Bundle.main.url(forResource: "BreathingModel", withExtension: "bin")
        .flatMap { try? Data(contentsOf: $0) }.flatMap(BreathingNetwork.init)

    private static let across = rates.count
    private static let inputs = 5

    private struct Layer {
        let inputs: Int, outputs: Int, tall: Int, wide: Int, dilation: Int
        let weights: [Float], bias: [Float]

        /// `picture` holds one plane per input channel, each `across` values wide.
        func callAsFunction(_ picture: [Float], across: Int) -> [Float] {
            let plane = picture.count / inputs, lines = plane / across
            var result = [Float](repeating: 0, count: outputs * plane)
            if tall == 1, wide == 1 {
                vDSP_mmul(weights, 1, picture, 1, &result, 1, vDSP_Length(outputs), vDSP_Length(plane), vDSP_Length(inputs))
            } else {
                // A few lines of time at a time keep the memory small.
                let most = min(16, lines), taps = inputs * tall * wide
                var rows = [Float](repeating: 0, count: taps * most * across)
                var part = [Float](repeating: 0, count: outputs * most * across)
                picture.withUnsafeBufferPointer { picture in
                    for start in stride(from: 0, to: lines, by: most) {
                        let height = min(most, lines - start), size = height * across
                        vDSP.clear(&rows)
                        rows.withUnsafeMutableBufferPointer { rows in
                            for tap in 0..<taps {
                                let input = tap / (tall * wide), down = tap / wide % tall, shift = tap % wide - wide / 2
                                let skip = max(0, -shift), length = across - abs(shift)
                                for line in 0..<height {
                                    let from = start + line + (down - tall / 2) * dilation
                                    guard from >= 0, from < lines else { continue }
                                    (rows.baseAddress! + tap * size + line * across + skip).update(
                                        from: picture.baseAddress! + input * plane + from * across + skip + shift, count: length)
                                }
                            }
                        }
                        vDSP_mmul(weights, 1, rows, 1, &part, 1, vDSP_Length(outputs), vDSP_Length(size), vDSP_Length(taps))
                        result.withUnsafeMutableBufferPointer { result in
                            part.withUnsafeBufferPointer { part in
                                for output in 0..<outputs {
                                    (result.baseAddress! + output * plane + start * across).update(
                                        from: part.baseAddress! + output * size, count: size)
                                }
                            }
                        }
                    }
                }
            }
            result.withUnsafeMutableBufferPointer { result in
                for output in 0..<outputs {
                    let row = result.baseAddress! + output * plane
                    vDSP_vsadd(row, 1, [bias[output]], row, 1, vDSP_Length(plane))
                }
            }
            return result
        }
    }

    private struct Network {
        let place: [Float]
        let first: Layer
        let early: [(Layer, Layer)]
        let gather: Layer, mix: Layer, spread: Layer, join: Layer
        let late: [(Layer, Layer)]
        let last: Layer
        let usual: [Float]

        func callAsFunction(_ picture: [Float]) -> [Float] {
            let across = BreathingNetwork.across, lines = picture.count / BreathingNetwork.inputs / across
            var x = rectified(first(picture + (0..<lines).flatMap { _ in place }, across: across))
            for block in early { x = apply(block, to: x) }
            // Look across every rate at once, to tell a breath from its double or its half.
            let seen = turned(gather(x, across: across), rows: lines, columns: across)
            let whole = spread(rectified(mix(seen, across: lines)), across: lines)
            x = join(x + turned(whole, rows: across, columns: lines), across: across)
            for block in late { x = apply(block, to: x) }
            var result = last(x, across: across)
            for index in result.indices { result[index] += usual[index % across] }
            return result
        }

        private func apply(_ block: (Layer, Layer), to x: [Float]) -> [Float] {
            vDSP.add(x, block.1(rectified(block.0(x, across: BreathingNetwork.across)), across: BreathingNetwork.across))
        }

        private func rectified(_ x: [Float]) -> [Float] { vDSP.threshold(x, to: 0, with: .clampToThreshold) }

        /// Swaps time and rate in every plane.
        private func turned(_ x: [Float], rows: Int, columns: Int) -> [Float] {
            var result = [Float](repeating: 0, count: x.count)
            x.withUnsafeBufferPointer { x in
                result.withUnsafeMutableBufferPointer { result in
                    for start in stride(from: 0, to: x.count, by: rows * columns) {
                        vDSP_mtrans(x.baseAddress! + start, 1, result.baseAddress! + start, 1,
                                    vDSP_Length(columns), vDSP_Length(rows))
                    }
                }
            }
            return result
        }
    }

    private let networks: [Network]
    /// The share of belief that must sit within one breath a minute of the answer.
    let certainty: Double

    /// Nil when the file is damaged.
    init?(_ data: Data) {
        let bytes = [UInt8](data)
        var cursor = 0
        func word() -> UInt32? {
            guard cursor + 4 <= bytes.count else { return nil }
            defer { cursor += 4 }
            return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[cursor + $1]) << (8 * UInt32($1)) }
        }
        func numbers(_ count: Int) -> [Float]? {
            guard count > 0, count < 1_000_000, cursor + 2 * count <= bytes.count else { return nil }
            defer { cursor += 2 * count }
            let values = (0..<count).map { Float(Float16(bitPattern: UInt16(bytes[cursor + 2 * $0]) | UInt16(bytes[cursor + 2 * $0 + 1]) << 8)) }
            return values.allSatisfy(\.isFinite) ? values : nil
        }
        func layer(_ inputs: Int, _ outputs: Int?) -> Layer? {
            let head = (0..<5).compactMap { _ in word().map(Int.init) }
            guard head.count == 5, head[0] == inputs, outputs == nil || head[1] == outputs, (1...1024).contains(head[1]),
                  [1, 3].contains(head[2]), [1, 5].contains(head[3]), (1...64).contains(head[4]),
                  let weights = numbers(head[0] * head[1] * head[2] * head[3]), let bias = numbers(head[1]) else { return nil }
            return .init(inputs: head[0], outputs: head[1], tall: head[2], wide: head[3], dilation: head[4],
                         weights: weights, bias: bias)
        }
        func blocks(_ size: Int) -> [(Layer, Layer)]? {
            var result: [(Layer, Layer)] = []
            for _ in 0..<3 {
                guard let a = layer(size, size), let b = layer(size, size) else { return nil }
                result.append((a, b))
            }
            return result
        }
        let across = Self.across
        guard word() == 0x4854_5242, let count = word(), (1...8).contains(count),
              let level = word().map({ Float(bitPattern: $0) }), (0...1).contains(level) else { return nil }
        var loaded: [Network] = []
        for _ in 0..<count {
            guard let place = numbers(across), let first = layer(Self.inputs + 1, nil), let early = blocks(first.outputs),
                  let gather = layer(first.outputs, nil), let mix = layer(gather.outputs * across, nil),
                  let spread = layer(mix.outputs, nil), spread.outputs % across == 0,
                  let join = layer(first.outputs + spread.outputs / across, first.outputs), let late = blocks(first.outputs),
                  let last = layer(first.outputs, 1), let usual = numbers(across) else { return nil }
            loaded.append(.init(place: place, first: first, early: early, gather: gather, mix: mix, spread: spread,
                                join: join, late: late, last: last, usual: usual))
        }
        guard cursor == bytes.count else { return nil }
        networks = loaded
        certainty = Double(level)
    }

    /// One row per half minute with the belief in each rate, adding up to one.
    /// `power` is the strength of each rate in the pulse; it is empty where beats are missing.
    func beliefs(power: [[Double]], pulse: [Double]) -> [[Double]]? {
        let across = Self.across, lines = power.count
        let logs = power.map { $0.map { log($0 + 1e-7) } }
        let levels = logs.map { $0.isEmpty ? 0 : $0.reduce(0, +) / Double(across) }
        guard lines == pulse.count, let usual = median(zip(logs, levels).compactMap { $0.isEmpty ? nil : $1 }) else { return nil }
        let tilt = Self.rates.map { 2 * log($0) }, lean = tilt.reduce(0, +) / Double(across)
        var picture = [Float](repeating: 0, count: Self.inputs * lines * across)
        for time in 0..<lines {
            let half = max(pulse[time], 30) / 2
            for rate in 0..<across {
                let at = time * across + rate
                picture[4 * lines * across + at] = Float(min(Self.rates[rate] / half, 2) - 0.5)
                guard !logs[time].isEmpty else { continue }
                let value = logs[time][rate] - levels[time]
                picture[at] = Float(value / 2)
                picture[lines * across + at] = Float((value + tilt[rate] - lean) / 2)
                picture[2 * lines * across + at] = Float(min(max((levels[time] - usual) / 3, -3), 3))
                picture[3 * lines * across + at] = 1
            }
        }
        var total = [[Double]](repeating: [Double](repeating: 0, count: across), count: lines)
        for network in networks {
            let raw = network(picture)
            guard raw.allSatisfy(\.isFinite) else { return nil }
            for time in 0..<lines {
                let row = raw[(time * across)..<((time + 1) * across)].map(Double.init), top = row.max()!
                let sizes = row.map { exp($0 - top) }, sum = sizes.reduce(0, +)
                for rate in 0..<across { total[time][rate] += sizes[rate] / sum / Double(networks.count) }
            }
        }
        return total
    }
}
