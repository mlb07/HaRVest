import Foundation
import simd

struct StepCount: Equatable {
    let steps: Int
    /// Motion the count is based on, including short gaps that were filled.
    let seconds: Double
    /// Time with no packets from the strap. Steps are only estimated for gaps of two packets or fewer.
    let missingSeconds: Double
}

/// Uninterrupted wrist acceleration, in g.
struct MotionSegment {
    var samples: [SIMD3<Double>]
    var rate: Double
}

enum MotionSegments {
    private static let samplesPerPacket = 100
    /// Consecutive R10 packets are stamped 0.9613 seconds apart, about 104 samples a second.
    static let packetSeconds = 0.9613

    /// Joins full motion packets using the strap's clock. One or two lost packets are filled with
    /// the motion just before them, because a walk rarely changes that fast. A longer gap ends the segment.
    static func join(_ frames: [[UInt8]]) -> (segments: [MotionSegment], missingSeconds: Double) {
        let packets = frames.compactMap { frame -> (time: Double, samples: [SIMD3<Double>])? in
            guard frame.count == 1928, frame[4] == 0x2b, frame[5] == 10,
                  let time = StrapClock.timestamp(frame, at: 11) else { return nil }
            return (time, samples(frame))
        }.sorted { $0.time < $1.time }

        var segments: [MotionSegment] = []
        var missing = 0.0
        var run: [SIMD3<Double>] = []
        var started = 0.0
        for (index, packet) in packets.enumerated() {
            if run.isEmpty { started = packet.time }
            run += packet.samples
            let gap = index + 1 < packets.count ? packets[index + 1].time - packet.time : .infinity
            let spacings = gap / packetSeconds
            let lost = spacings < 3.5 ? Int(spacings.rounded()) - 1 : 0
            if gap.isFinite, spacings > 1.2 { missing += gap - packetSeconds }
            if lost >= 0, abs(spacings - Double(lost + 1)) < 0.2, run.count >= lost * samplesPerPacket {
                run += run.suffix(lost * samplesPerPacket)
                continue
            }
            let packetsBefore = Double(run.count / samplesPerPacket - 1)
            let spacing = packetsBefore > 0 ? (packet.time - started) / packetsBefore : packetSeconds
            segments.append(.init(samples: run, rate: Double(samplesPerPacket) / spacing))
            run = []
        }
        return (segments, missing)
    }

    static func samples(_ frame: [UInt8]) -> [SIMD3<Double>] {
        func value(_ offset: Int) -> Double {
            Double(Int16(bitPattern: UInt16(frame[offset]) | UInt16(frame[offset + 1]) << 8)) / 4096
        }
        return (0..<samplesPerPacket).map { .init(value(89 + 2 * $0), value(289 + 2 * $0), value(489 + 2 * $0)) }
    }
}

/// Counts steps from continuous wrist acceleration. Two small convolutional
/// networks find footfalls, and boosted trees count from the rhythm of each
/// 10-second window.
final class StepCounter {
    private static let rate = 25
    private static let window = 250
    private static let windowSeconds = 10.0
    private static let baseFeatures = 27

    private struct File: Decodable {
        struct Layer: Decodable {
            let inputs: Int, outputs: Int, width: Int, dilation: Int
            let weights: Data, bias: Data
        }
        let version: Int
        let name: String
        let first: [Layer], second: [Layer]
        let baseline: Double
        let treeSizes: [Int]
        let feature: Data, threshold: Data, left: Data, right: Data, value: Data
    }

    private struct Layer {
        let inputs: Int, outputs: Int, width: Int, dilation: Int
        let weights: [Float], bias: [Float]

        init?(_ file: File.Layer) {
            inputs = file.inputs; outputs = file.outputs; width = file.width; dilation = file.dilation
            weights = values(file.weights); bias = values(file.bias)
            guard inputs > 0, outputs > 0, width % 2 == 1, dilation > 0,
                  weights.count == inputs * outputs * width, bias.count == outputs else { return nil }
        }

        /// `signal` holds one row per input channel.
        func callAsFunction(_ signal: [Float], count: Int) -> [Float] {
            var result = [Float](repeating: 0, count: outputs * count)
            signal.withUnsafeBufferPointer { signal in
                weights.withUnsafeBufferPointer { weights in
                    result.withUnsafeMutableBufferPointer { result in
                        for output in 0..<outputs {
                            let row = output * count
                            for index in 0..<count { result[row + index] = bias[output] }
                            for input in 0..<inputs {
                                for tap in 0..<width {
                                    let weight = weights[(output * inputs + input) * width + tap]
                                    let shift = (tap - width / 2) * dilation
                                    let from = max(0, -shift), to = min(count, count - shift)
                                    guard from < to else { continue }
                                    let source = input * count + shift
                                    for index in from..<to { result[row + index] += weight * signal[source + index] }
                                }
                            }
                        }
                    }
                }
            }
            return result
        }
    }

    private struct Node {
        let feature: Int, left: Int, right: Int
        let threshold: Double, value: Double
    }

    /// Saved with each count, so a newer model counts old recordings again.
    let name: String
    private let firstNetwork: [Layer]
    private let secondNetwork: [Layer]
    private let baseline: Double
    private let nodes: [Node]
    private let roots: [Int]

    /// Nil when the file is empty or damaged.
    init?(_ data: Data) {
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1 else { return nil }
        name = file.name
        firstNetwork = file.first.compactMap(Layer.init)
        secondNetwork = file.second.compactMap(Layer.init)
        guard firstNetwork.count == file.first.count, secondNetwork.count == file.second.count,
              firstNetwork.first?.inputs == 4, secondNetwork.first?.inputs == 4,
              firstNetwork.last?.outputs == 2, secondNetwork.last?.outputs == 2 else { return nil }
        baseline = file.baseline
        let feature: [Int16] = values(file.feature), left: [Int16] = values(file.left), right: [Int16] = values(file.right)
        let threshold: [Double] = values(file.threshold), value: [Double] = values(file.value)
        let count = file.treeSizes.reduce(0, +)
        guard count > 0, [feature.count, left.count, right.count, threshold.count, value.count].allSatisfy({ $0 == count }) else {
            return nil
        }
        var roots: [Int] = [], nodes: [Node] = []
        for size in file.treeSizes {
            let root = nodes.count
            roots.append(root)
            for index in root..<(root + size) {
                // Children always follow their parent, so a lookup must end.
                let isLeaf = feature[index] < 0
                let next = (Int(left[index]), Int(right[index]))
                guard isLeaf || (Int(feature[index]) < 90 && min(next.0, next.1) > index - root && max(next.0, next.1) < size) else {
                    return nil
                }
                nodes.append(.init(feature: Int(feature[index]), left: root + next.0, right: root + next.1,
                                   threshold: threshold[index], value: value[index]))
            }
        }
        self.roots = roots
        self.nodes = nodes
    }

    static func installed() -> StepCounter? {
        Bundle.main.url(forResource: "StepModel", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }.flatMap(StepCounter.init)
    }

    /// Nil when there isn't enough motion to count.
    func count(_ frames: [[UInt8]]) -> StepCount? {
        let motion = MotionSegments.join(frames)
        let seconds = motion.segments.reduce(0) { $0 + Double($1.samples.count) / $1.rate }
        guard seconds >= Self.windowSeconds else { return nil }
        let steps = motion.segments.reduce(0) { $0 + self.steps(in: $1) }
        return .init(steps: Int(steps.rounded()), seconds: seconds, missingSeconds: motion.missingSeconds)
    }

    func steps(in segment: MotionSegment) -> Double {
        guard segment.samples.count >= 100, segment.rate > 30 else { return 0 }
        let channels = Self.channels(segment)
        let count = channels[0].count
        let starts = Array(stride(from: 0, to: count, by: Self.window))
        let coverage = starts.map { Double(min(Self.window, count - $0)) / Double(Self.window) }
        let windows = zip(starts, coverage).map { start, share in
            channels.map { Array($0[start..<(start + Int((share * Double(Self.window)).rounded()))]) }
        }
        let first = windows.map { footfalls($0, firstNetwork) }
        let second = windows.map { footfalls($0, secondNetwork) }
        let features = Self.features(windows, first, coverage)

        return starts.indices.reduce(0) { total, index in
            let trees = max(0, tree(features[index]) * coverage[index])
            var estimate = (trees + second[index]) / 2
            // The first network misses most running steps, so it votes only when it agrees.
            if abs(first[index] - estimate) <= 3 * coverage[index] {
                estimate = trees / 2 + first[index] / 4 + second[index] / 4
            }
            return total + Self.anchored(estimate, features[index], coverage[index])
        }
    }

    private func footfalls(_ window: [[Float]], _ layers: [Layer]) -> Double {
        let count = window[0].count
        var signal = window.flatMap { $0 }
        for (index, layer) in layers.enumerated() {
            signal = layer(signal, count: count)
            if index < layers.count - 1 { for i in signal.indices { signal[i] /= 1 + exp(-signal[i]) } }
        }
        return (0..<count).reduce(0) {
            $0 + 1 / ((1 + exp(-Double(signal[$1]))) * (1 + exp(-Double(signal[count + $1]))))
        } / 7
    }

    private func tree(_ features: [Double]) -> Double {
        roots.reduce(baseline) { total, root in
            var node = nodes[root]
            while node.feature >= 0 { node = nodes[features[node.feature] <= node.threshold ? node.left : node.right] }
            return total + node.value
        }
    }

    /// Averages in the spectral cadence where at least two channels agree on it.
    private static func anchored(_ estimate: Double, _ features: [Double], _ coverage: Double) -> Double {
        let votes = stride(from: 7, to: baseFeatures, by: 6).filter { features[$0 + 1] >= 0.43 }.map { features[$0] }
        guard votes.count >= 2, coverage >= 0.97, features[2] < 2 else { return estimate }
        let cadence = votes.reduce(0, +) / Double(votes.count)
        let spread = sqrt(votes.reduce(0) { $0 + pow($1 - cadence, 2) } / Double(votes.count))
        guard spread < 0.10, (1.1...2.6).contains(cadence),
              abs(estimate / coverage - windowSeconds * cadence) <= 2.8 else { return estimate }
        return (estimate + windowSeconds * cadence * coverage) / 2
    }
}

// MARK: - Signal

extension StepCounter {
    /// Four orientation-free channels at 25 Hz: vertical, horizontal, change and magnitude.
    /// The training data was sampled at 15 Hz, so the strap's motion passes through the same rate.
    private static func channels(_ segment: MotionSegment) -> [[Float]] {
        let axes = (0..<3).map { axis in
            upsampled(sampledAt15(smoothed(segment.samples.map { $0[axis] }, rate: segment.rate), rate: segment.rate))
        }
        let gravity = axes.map(gaussian)
        var result = [[Float]](repeating: [], count: 4)
        var previous: SIMD3<Double>?
        for index in axes[0].indices {
            let motion = SIMD3(axes[0][index], axes[1][index], axes[2][index])
            let down = SIMD3(gravity[0][index], gravity[1][index], gravity[2][index])
            let vertical = down / max(simd_length(down), 0.1)
            let dynamic = motion - down
            let up = simd_dot(dynamic, vertical)
            let row = [up, simd_length(dynamic - up * vertical), simd_length(motion - (previous ?? motion)), simd_length(motion) - 1]
            for channel in 0..<4 { result[channel].append(Float(min(4, max(-4, row[channel])))) }
            previous = motion
        }
        return result
    }

    /// Fourth-order 7 Hz Butterworth low-pass, run forward and backward.
    private static func smoothed(_ signal: [Double], rate: Double) -> [Double] {
        let edge = 15
        let last = signal.count - 1
        var values = (1...edge).reversed().map { 2 * signal[0] - signal[$0] } + signal
            + (1...edge).map { 2 * signal[last] - signal[last - $0] }
        let k = tan(.pi * 7 / rate)
        for _ in 0..<2 {
            for pole in [1.0, 3.0] {
                let damping = 2 * sin(pole * .pi / 8) * k
                let scale = 1 / (1 + damping + k * k)
                let b = k * k * scale
                let a1 = 2 * (k * k - 1) * scale, a2 = (1 - damping + k * k) * scale
                // Start from the steady state of the first value.
                var z2 = (b - a2) * values[0]
                var z1 = z2 + (2 * b - a1) * values[0]
                for index in values.indices {
                    let x = values[index]
                    let y = b * x + z1
                    z1 = 2 * b * x - a1 * y + z2
                    z2 = b * x - a2 * y
                    values[index] = y
                }
            }
            values.reverse()
        }
        return Array(values[edge..<(edge + signal.count)])
    }

    private static func sampledAt15(_ signal: [Double], rate: Double) -> [Double] {
        let duration = Double(signal.count - 1) / rate
        return (0..<Int((duration * 15).rounded(.up))).map { index in
            let position = Double(index) / 15 * rate
            let low = min(Int(position), signal.count - 2)
            return signal[low] + (position - Double(low)) * (signal[low + 1] - signal[low])
        }
    }

    /// Windowed-sinc filter for 15 to 25 Hz.
    private static let resampling: [Double] = {
        func bessel(_ x: Double) -> Double {
            var term = 1.0, sum = 1.0
            for k in 1...30 { term *= pow(x / (2 * Double(k)), 2); sum += term }
            return sum
        }
        let taps = (0...100).map { index -> Double in
            let offset = Double(index - 50)
            let sinc = offset == 0 ? 0.2 : sin(.pi * offset / 5) / (.pi * offset)
            return sinc * bessel(5 * sqrt(1 - pow(offset / 50, 2))) / bessel(5)
        }
        let total = taps.reduce(0, +)
        return taps.map { $0 * 5 / total }
    }()

    private static func upsampled(_ signal: [Double]) -> [Double] {
        let count = signal.count
        let slope = (signal[count - 1] - signal[0]) / Double(count - 1)
        func value(_ index: Int) -> Double {
            if index < 0 { return signal[0] + Double(index) * slope }
            return index < count ? signal[index] : signal[count - 1] + Double(index - count + 1) * slope
        }
        return (0..<((count * 5 + 2) / 3)).map { index in
            let center = 3 * index + 50
            // Both bounds keep the filter index inside 0...100.
            let from = Int((Double(center - 100) / 5).rounded(.up)), to = center / 5
            return (from...to).reduce(0) { $0 + value($1) * resampling[center - 5 * $1] }
        }
    }

    private static let gaussianWeights: [Double] = {
        let weights = (-65...65).map { exp(-0.5 * pow(Double($0) / 16.25, 2)) }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }()

    private static func gaussian(_ signal: [Double]) -> [Double] {
        signal.indices.map { index in
            (0...130).reduce(0) { $0 + gaussianWeights[$1] * signal[mirrored(index + $1 - 65, signal.count)] }
        }
    }

    /// Repeats the edge value, then runs back: c b a | a b c | c b a.
    private static func mirrored(_ index: Int, _ count: Int) -> Int {
        if index >= 0 && index < count { return index }
        let wrapped = ((index % (2 * count)) + 2 * count) % (2 * count)
        return wrapped < count ? wrapped : 2 * count - 1 - wrapped
    }
}

// MARK: - Rhythm features

extension StepCounter {
    private static let bins = 27...135
    private static let frequencies = bins.map { Double($0) * Double(rate) / 1024 }
    private static let cosine = (0..<1024).map { cos(2 * .pi * Double($0) / 1024) }

    /// The column order is fixed by the model.
    private static func features(_ windows: [[[Float]]], _ estimates: [Double], _ coverage: [Double]) -> [[Double]] {
        let base = windows.indices.map { index -> [Double] in
            let count = coverage[index] >= 0.30 ? estimates[index] / coverage[index] : 0
            let nearby = Array(estimates[max(0, index - 1)..<min(estimates.count, index + 2)])
            return [count, mean(nearby), deviation(nearby)] + windows[index].flatMap { spectrum($0.map(Double.init), count: count) }
        }
        let periodicity = windows.map { window in
            let centered = window.map { channel -> [Double] in
                let values = channel.map(Double.init), center = mean(values)
                return values.map { $0 - center }
            }
            return centered.flatMap(rhythm) + centered.map { sqrt(mean($0.map { $0 * $0 })) }
        }
        let columns = [0, 1, 2, 3, 4, 6, 8, 9, 10, 12, 14, 15, 16, 18, 20, 21, 22, 24, 26]
        func averaged(_ index: Int, _ reach: Int) -> [Double] {
            let rows = (index - reach...index + reach).map { base[min(base.count - 1, max(0, $0))] }
            return columns.map { column in mean(rows.map { $0[column] }) }
        }
        return base.indices.map { index in
            let peak = (index - 2...index + 2).map { base[mirrored($0, base.count)][0] }.max() ?? 0
            return base[index] + periodicity[index] + averaged(index, 1) + averaged(index, 4) + [peak]
        }
    }

    private static func spectrum(_ signal: [Double], count: Double) -> [Double] {
        let center = mean(signal)
        let size = Double(signal.count)
        let taper = signal.indices.map { signal.count == 1 ? 1 : 0.5 - 0.5 * cos(2 * .pi * Double($0) / size) }
        let tapered = zip(signal, taper).map { ($0 - center) * $1 }
        let scale = 2 / (Double(rate) * taper.reduce(0) { $0 + $1 * $1 })
        let power = bins.map { bin -> Double in
            var real = 0.0, imaginary = 0.0
            for index in tapered.indices {
                let phase = bin * index & 1023
                real += tapered[index] * cosine[phase]
                imaginary += tapered[index] * cosine[(phase + 768) & 1023]
            }
            return (real * real + imaginary * imaginary) * scale
        }
        let total = max(power.reduce(0, +), 1e-8)
        let relative = power.map { $0 / total }
        func strongest(_ values: [Double]) -> Int { values.indices.reduce(0) { values[$1] > values[$0] ? $1 : $0 } }
        func share(_ peak: Int) -> Double { relative[max(0, peak - 5)..<min(relative.count, peak + 6)].reduce(0, +) }
        let peak = strongest(relative)
        let near = frequencies.map { abs($0 - count / windowSeconds) <= 0.40 }
        let nearby = near.contains(true) ? strongest(zip(relative, near).map { $1 ? $0 : 0 }) : peak
        return [deviation(signal), signal.map(abs).max() ?? 0, frequencies[peak], share(peak), frequencies[nearby], share(nearby)]
    }

    private static func rhythm(_ centered: [Double]) -> [Double] {
        var correlation = [Double](repeating: 0, count: 55)
        for lag in 0..<min(55, centered.count) {
            for index in lag..<centered.count { correlation[lag] += centered[index] * centered[index - lag] }
        }
        let energy = max(correlation[0], 1e-8)
        func strongest(_ lags: Range<Int>) -> Double { (correlation[lags].max() ?? 0) / energy }
        let sizes = centered.map(abs).sorted()
        func quantile(_ share: Double) -> Double {
            let position = share * Double(sizes.count - 1), low = Int(position)
            return sizes[low] + (position - Double(low)) * (sizes[min(low + 1, sizes.count - 1)] - sizes[low])
        }
        return [strongest(9..<21), strongest(21..<41), strongest(41..<55), quantile(0.5), quantile(0.9)]
    }

    private static func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(values.count) }

    private static func deviation(_ values: [Double]) -> Double {
        let center = mean(values)
        return sqrt(values.reduce(0) { $0 + ($1 - center) * ($1 - center) } / Double(values.count))
    }
}

private func values<Value: BitwiseCopyable>(_ data: Data) -> [Value] {
    [UInt8](data).withUnsafeBytes { bytes in
        (0..<(bytes.count / MemoryLayout<Value>.stride)).map {
            bytes.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Value>.stride, as: Value.self)
        }
    }
}
