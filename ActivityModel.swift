import Accelerate
import Foundation

/// whoop-activity's window and timeline models, run without ONNX Runtime.
///
/// `ActivityModel.bin` holds both graphs. Without it, workouts are detected from
/// heart rate alone.
final class ActivityModel {
    struct Tensor {
        var shape: [Int]
        var data: [Float]
        var count: Int { data.count }
    }

    enum Failure: Error { case unsupported(String), shape(String), missing }

    private enum Input { case value(Int), constant(Int) }

    private struct Operation {
        let op: String
        var inputs: [Input]
        let output: Int
        let attributes: [String: [Double]]

        func int(_ name: String, _ fallback: Int) -> Int { attributes[name]?.first.map(Self.whole) ?? fallback }
        func ints(_ name: String) -> [Int]? { attributes[name]?.map(Self.whole) }
        /// Bounds such as "to the end" are stored as very large numbers.
        static func whole(_ value: Double) -> Int { Int(max(-1e15, min(1e15, value))) }
    }

    private struct Graph {
        let inputs: [Int]
        let outputs: [Int]
        let values: Int
        let operations: [Operation]
        /// For each operation, the values no later operation reads, so they can be freed.
        let released: [[Int]]
    }

    let card: ModelCard
    let version: String
    private var constants: [Tensor] = []
    private var window: Graph!
    private var temporal: Graph!

    var name: String { "whoop-activity \(version)" }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count > 8, bytes[0..<4].elementsEqual(Array("MHAM".utf8)) else { return nil }
        let length = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
        guard length > 0, 8 + length <= bytes.count, (bytes.count - 8 - length) % 4 == 0,
              let meta = try? JSONSerialization.jsonObject(with: Data(bytes[8..<(8 + length)])) as? [String: Any],
              meta["format"] as? Int == 1, let version = meta["version"] as? String,
              let cardObject = meta["card"], let cardData = try? JSONSerialization.data(withJSONObject: cardObject),
              let card = try? JSONDecoder().decode(ModelCard.self, from: cardData),
              let table = meta["constants"] as? [String: [String: Any]],
              let graphs = meta["graphs"] as? [String: Any] else { return nil }
        self.card = card
        self.version = version
        let floats: [Float] = bytes[(8 + length)...].withUnsafeBytes { raw in
            (0..<(raw.count / 4)).map { Float(bitPattern: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        var index: [String: Int] = [:]
        for (key, entry) in table {
            guard let offset = entry["offset"] as? Int, let shape = entry["shape"] as? [Int],
                  shape.allSatisfy({ $0 >= 0 }) else { return nil }
            let count = shape.reduce(1, *)
            guard offset >= 0, offset + count <= floats.count else { return nil }
            index[key] = constants.count
            constants.append(Tensor(shape: shape, data: Array(floats[offset..<(offset + count)])))
        }
        guard let window = graphs["window"] as? [String: Any], let temporal = graphs["temporal"] as? [String: Any],
              let windowGraph = parse(window, constants: index), let temporalGraph = parse(temporal, constants: index),
              windowGraph.inputs.count == 1, windowGraph.outputs.count == 2,
              temporalGraph.inputs.count == 1, temporalGraph.outputs.count == 1 else { return nil }
        self.window = windowGraph
        self.temporal = temporalGraph
        // Reject a file that does not run, rather than failing later in the background.
        let classes = card.classes.count
        guard classes >= 2, card.classes.contains("sports"), card.classes.contains("walking"),
              let check = try? classify(Array(repeating: 0, count: WhoopActivityConstants.windowSamples * 3)),
              check.probs.count == classes, check.probs.allSatisfy(\.isFinite),
              check.sport.count == (card.sports?.classes.count ?? check.sport.count),
              let refined = try? refine([check.probs], rms: [0], hrElevation: [.nan], times: [0]),
              refined.first?.count == classes else { return nil }
    }

    static func installed() -> ActivityModel? {
        Bundle.main.url(forResource: "ActivityModel", withExtension: "bin")
            .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
            .flatMap(ActivityModel.init)
    }

    private func parse(_ object: [String: Any], constants index: [String: Int]) -> Graph? {
        guard let inputs = object["inputs"] as? [Int], let outputs = object["outputs"] as? [Int],
              let values = object["values"] as? Int, let list = object["operations"] as? [[String: Any]] else { return nil }
        var operations: [Operation] = []
        for item in list {
            guard let op = item["op"] as? String, let output = item["output"] as? Int, (0..<values).contains(output),
                  let rawInputs = item["inputs"] as? [Any] else { return nil }
            var parsed: [Input] = []
            for raw in rawInputs {
                if let value = raw as? Int, (0..<values).contains(value) {
                    parsed.append(.value(value))
                } else if let name = (raw as? [String: Any])?["constant"] as? String, let constant = index[name] {
                    parsed.append(.constant(constant))
                } else { return nil }
            }
            var attributes: [String: [Double]] = [:]
            for (key, value) in item["attributes"] as? [String: Any] ?? [:] {
                if let number = value as? NSNumber { attributes[key] = [number.doubleValue] }
                else if let list = value as? [NSNumber] { attributes[key] = list.map(\.doubleValue) }
            }
            var operation = Operation(op: op, inputs: parsed, output: output, attributes: attributes)
            // Gemm multiplies by the weights' transpose: store it transposed once.
            if op == "Gemm", parsed.count >= 2, case let .constant(w) = parsed[1], constants[w].shape.count == 2 {
                let rows = constants[w].shape[0], columns = constants[w].shape[1]
                var flipped = [Float](repeating: 0, count: rows * columns)
                vDSP_mtrans(constants[w].data, 1, &flipped, 1, vDSP_Length(columns), vDSP_Length(rows))
                operation.inputs[1] = .constant(constants.count)
                constants.append(Tensor(shape: [columns, rows], data: flipped))
            }
            operations.append(operation)
        }
        var last: [Int: Int] = [:]
        for (step, operation) in operations.enumerated() {
            for case let .value(v) in operation.inputs { last[v] = step }
        }
        var released = [[Int]](repeating: [], count: operations.count)
        for (value, step) in last where !outputs.contains(value) { released[step].append(value) }
        return Graph(inputs: inputs, outputs: outputs, values: values, operations: operations, released: released)
    }

    // MARK: Using the models

    /// Stage 1: class probabilities (in `card.classes` order) and sport scores for one
    /// 10 s window of 200 × 3 samples in g.
    func classify(_ accel: [Float]) throws -> (probs: [Float], sport: [Float]) {
        let samples = WhoopActivityConstants.windowSamples
        guard accel.count == samples * 3 else { throw Failure.shape("window") }
        let out = try run(window, [Tensor(shape: [1, samples, 3], data: accel)])
        guard out[0].count == card.classes.count else { throw Failure.shape("logits") }
        return (softmax(out[0].data, nClasses: card.classes.count)[0], out[1].data)
    }

    /// Stage 2: re-scores every window from the windows around it. `rms` is each
    /// window's motion in g, `hrElevation` its median pulse above resting (NaN when
    /// unknown) and `times` the window starts in order.
    func refine(_ probs: [[Float]], rms: [Double], hrElevation: [Double], times: [Double]) throws -> [[Float]] {
        let classes = card.classes.count
        guard !probs.isEmpty, probs.count == rms.count, rms.count == times.count, times.count == hrElevation.count
        else { throw Failure.shape("timeline") }
        let features = temporalFeatures(probs: probs, rms: rms, hrElev: hrElevation, t: times)
        return softmax(try timeline(features, length: probs.count), nClasses: classes)
    }

    /// The timeline model on ready-made features ([length × (classes + 4)]): log probabilities.
    func timeline(_ features: [Float], length: Int) throws -> [Float] {
        let classes = card.classes.count
        guard length > 0, features.count == length * (classes + 4) else { throw Failure.shape("timeline") }
        let out = try run(temporal, [Tensor(shape: [1, length, classes + 4], data: features)])
        guard out[0].count == length * classes else { throw Failure.shape("timeline logits") }
        return out[0].data
    }

    // MARK: The interpreter

    private func run(_ graph: Graph, _ inputs: [Tensor]) throws -> [Tensor] {
        var values = [Tensor?](repeating: nil, count: graph.values)
        for (slot, tensor) in zip(graph.inputs, inputs) { values[slot] = tensor }
        for (step, operation) in graph.operations.enumerated() {
            let arguments: [Tensor] = try operation.inputs.map {
                switch $0 {
                case let .value(v): guard let tensor = values[v] else { throw Failure.missing }; return tensor
                case let .constant(c): return constants[c]
                }
            }
            values[operation.output] = try apply(operation, arguments)
            for v in graph.released[step] { values[v] = nil }
        }
        return try graph.outputs.map { guard let tensor = values[$0] else { throw Failure.missing }; return tensor }
    }

    private func apply(_ o: Operation, _ x: [Tensor]) throws -> Tensor {
        guard let first = x.first else { throw Failure.shape(o.op) }
        switch o.op {
        case "Conv": return try convolve(o, x)
        case "Gemm": return try gemm(o, x)
        case "Add": return try Self.combine(x, op: o.op) { $0 + $1 }
        case "Sub": return try Self.combine(x, op: o.op) { $0 - $1 }
        case "Mul": return try Self.combine(x, op: o.op) { $0 * $1 }
        case "Div": return try Self.combine(x, op: o.op) { $0 / $1 }
        case "Sigmoid":
            var e = vDSP.multiply(-1, first.data)
            var n = Int32(e.count)
            vvexpf(&e, e, &n)
            e = vDSP.add(1, e)
            vvrecf(&e, e, &n)
            return Tensor(shape: first.shape, data: e)
        case "Sqrt", "Exp", "Log":
            var y = first.data
            var n = Int32(y.count)
            switch o.op {
            case "Sqrt": vvsqrtf(&y, first.data, &n)
            case "Exp": vvexpf(&y, first.data, &n)
            default: vvlogf(&y, first.data, &n)
            }
            return Tensor(shape: first.shape, data: y)
        case "Clip":
            let low = x.count > 1 ? x[1].data.first ?? -.infinity : -.infinity
            let high = x.count > 2 ? x[2].data.first ?? .infinity : .infinity
            return Tensor(shape: first.shape, data: first.data.map { $0.isNaN ? $0 : Swift.min(Swift.max($0, low), high) })
        case "IsNaN": return Tensor(shape: first.shape, data: first.data.map { $0.isNaN ? 1 : 0 })
        case "Where":
            guard x.count == 3 else { throw Failure.shape(o.op) }
            return try Self.broadcast(x) { $0[0] != 0 ? $0[1] : $0[2] }
        case "Cast":
            // Only true/false to float, which this store already holds as 0 and 1.
            guard o.int("to", 0) == 1 else { throw Failure.unsupported("Cast") }
            return first
        case "ReduceMean", "ReduceMax", "ReduceSum": return try reduce(o, first)
        case "Concat": return try concatenate(x, axis: o.int("axis", 0))
        case "Transpose":
            let perm = o.ints("perm") ?? Array((0..<first.shape.count).reversed())
            return try transpose(first, perm)
        case "Unsqueeze":
            guard let axes = o.ints("axes") else { throw Failure.shape(o.op) }
            let rank = first.shape.count + axes.count
            var shape = first.shape
            for axis in axes.map({ $0 < 0 ? $0 + rank : $0 }).sorted() {
                guard (0...shape.count).contains(axis) else { throw Failure.shape(o.op) }
                shape.insert(1, at: axis)
            }
            return Tensor(shape: shape, data: first.data)
        case "Slice": return try slice(o, first)
        case "Softmax", "LogSoftmax": return try normalize(first, axis: o.int("axis", -1), log: o.op == "LogSoftmax")
        default: throw Failure.unsupported(o.op)
        }
    }

    private func convolve(_ o: Operation, _ x: [Tensor]) throws -> Tensor {
        let input = x[0], weights = x[1]
        guard x.count >= 2, input.shape.count == 3, weights.shape.count == 3, input.shape[1] == weights.shape[1],
              o.int("group", 1) == 1 else { throw Failure.unsupported("Conv") }
        let batch = input.shape[0], channels = input.shape[1], length = input.shape[2]
        let outputs = weights.shape[0], kernel = weights.shape[2]
        let stride = o.int("strides", 1), dilation = o.int("dilations", 1)
        let pads = o.ints("pads") ?? [0, 0]
        guard stride > 0, dilation > 0, pads.count == 2 else { throw Failure.unsupported("Conv") }
        let produced = (length + pads[0] + pads[1] - dilation * (kernel - 1) - 1) / stride + 1
        guard produced > 0 else { throw Failure.shape("Conv") }
        let depth = channels * kernel
        var columns = [Float](repeating: 0, count: depth * produced)
        var out = [Float](repeating: 0, count: batch * outputs * produced)
        let bias = x.count > 2 ? x[2].data : nil
        for b in 0..<batch {
            input.data.withUnsafeBufferPointer { source in
                columns.withUnsafeMutableBufferPointer { target in
                    for c in 0..<channels {
                        let row = source.baseAddress! + (b * channels + c) * length
                        for k in 0..<kernel {
                            let column = target.baseAddress! + (c * kernel + k) * produced
                            var position = k * dilation - pads[0]
                            for t in 0..<produced {
                                column[t] = position >= 0 && position < length ? row[position] : 0
                                position += stride
                            }
                        }
                    }
                }
            }
            out.withUnsafeMutableBufferPointer { result in
                let base = result.baseAddress! + b * outputs * produced
                vDSP_mmul(weights.data, 1, columns, 1, base, 1, vDSP_Length(outputs), vDSP_Length(produced),
                          vDSP_Length(depth))
                if let bias {
                    for channel in 0..<outputs {
                        var value = bias[channel]
                        vDSP_vsadd(base + channel * produced, 1, &value, base + channel * produced, 1,
                                   vDSP_Length(produced))
                    }
                }
            }
        }
        return Tensor(shape: [batch, outputs, produced], data: out)
    }

    private func gemm(_ o: Operation, _ x: [Tensor]) throws -> Tensor {
        // Weights were transposed when the file was read, so this is input × weights.
        guard x.count >= 2, o.int("transB", 0) == 1, o.int("transA", 0) == 0,
              (o.attributes["alpha"]?.first ?? 1) == 1, (o.attributes["beta"]?.first ?? 1) == 1,
              x[0].shape.count == 2, x[1].shape.count == 2, x[0].shape[1] == x[1].shape[0]
        else { throw Failure.unsupported("Gemm") }
        let rows = x[0].shape[0], inner = x[0].shape[1], columns = x[1].shape[1]
        var out = [Float](repeating: 0, count: rows * columns)
        vDSP_mmul(x[0].data, 1, x[1].data, 1, &out, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(inner))
        if x.count > 2 {
            guard x[2].count == columns else { throw Failure.shape("Gemm bias") }
            for r in 0..<rows {
                out.withUnsafeMutableBufferPointer { result in
                    let row = result.baseAddress! + r * columns
                    vDSP_vadd(row, 1, x[2].data, 1, row, 1, vDSP_Length(columns))
                }
            }
        }
        return Tensor(shape: [rows, columns], data: out)
    }

    /// Elementwise arithmetic with numpy-style broadcasting.
    private static func combine(_ x: [Tensor], op: String, _ f: (Float, Float) -> Float) throws -> Tensor {
        guard x.count == 2 else { throw Failure.shape(op) }
        let a = x[0], b = x[1]
        if a.shape == b.shape {
            switch op {
            case "Add": return Tensor(shape: a.shape, data: vDSP.add(a.data, b.data))
            case "Sub": return Tensor(shape: a.shape, data: vDSP.subtract(a.data, b.data))
            case "Mul": return Tensor(shape: a.shape, data: vDSP.multiply(a.data, b.data))
            default: return Tensor(shape: a.shape, data: vDSP.divide(a.data, b.data))
            }
        }
        return try broadcast(x) { f($0[0], $0[1]) }
    }

    private static func broadcast(_ x: [Tensor], _ f: ([Float]) -> Float) throws -> Tensor {
        let rank = x.map(\.shape.count).max() ?? 0
        let shapes = x.map { Array(repeating: 1, count: rank - $0.shape.count) + $0.shape }
        var shape = [Int](repeating: 1, count: rank)
        for s in shapes {
            for d in 0..<rank where s[d] != 1 {
                guard shape[d] == 1 || shape[d] == s[d] else { throw Failure.shape("broadcast \(shapes)") }
                shape[d] = s[d]
            }
        }
        let strides: [[Int]] = shapes.map { s in
            var stride = 1
            var result = [Int](repeating: 0, count: rank)
            for d in (0..<rank).reversed() {
                result[d] = s[d] == 1 ? 0 : stride
                stride *= s[d]
            }
            return result
        }
        let total = shape.reduce(1, *)
        var out = [Float](repeating: 0, count: total)
        var index = [Int](repeating: 0, count: rank)
        var offsets = [Int](repeating: 0, count: x.count)
        var arguments = [Float](repeating: 0, count: x.count)
        for position in 0..<total {
            for i in 0..<x.count { arguments[i] = x[i].data[offsets[i]] }
            out[position] = f(arguments)
            var d = rank - 1
            while d >= 0 {
                index[d] += 1
                for i in 0..<x.count { offsets[i] += strides[i][d] }
                if index[d] < shape[d] { break }
                for i in 0..<x.count { offsets[i] -= strides[i][d] * shape[d] }
                index[d] = 0
                d -= 1
            }
        }
        return Tensor(shape: shape, data: out)
    }

    private func reduce(_ o: Operation, _ input: Tensor) throws -> Tensor {
        let rank = input.shape.count
        let axes = Set((o.ints("axes") ?? Array(0..<rank)).map { $0 < 0 ? $0 + rank : $0 })
        guard axes.allSatisfy({ (0..<rank).contains($0) }) else { throw Failure.shape(o.op) }
        var current = input
        for axis in axes.sorted(by: >) {
            let outer = current.shape[..<axis].reduce(1, *), n = current.shape[axis]
            let inner = current.shape[(axis + 1)...].reduce(1, *)
            var out = [Float](repeating: 0, count: outer * inner)
            for a in 0..<outer {
                for c in 0..<inner {
                    var value: Float = o.op == "ReduceMax" ? -.infinity : 0
                    for k in 0..<n {
                        let v = current.data[(a * n + k) * inner + c]
                        value = o.op == "ReduceMax" ? Swift.max(value, v) : value + v
                    }
                    out[a * inner + c] = o.op == "ReduceMean" ? value / Float(n) : value
                }
            }
            current.shape[axis] = 1
            current.data = out
        }
        if o.int("keepdims", 1) == 0 {
            current.shape = current.shape.enumerated().filter { !axes.contains($0.offset) }.map(\.element)
        }
        return current
    }

    private func concatenate(_ x: [Tensor], axis raw: Int) throws -> Tensor {
        guard let rank = x.first?.shape.count else { throw Failure.shape("Concat") }
        let axis = raw < 0 ? raw + rank : raw
        guard (0..<rank).contains(axis), x.allSatisfy({ $0.shape.count == rank }) else { throw Failure.shape("Concat") }
        for t in x {
            for d in 0..<rank where d != axis {
                guard t.shape[d] == x[0].shape[d] else { throw Failure.shape("Concat") }
            }
        }
        let outer = x[0].shape[..<axis].reduce(1, *), inner = x[0].shape[(axis + 1)...].reduce(1, *)
        var shape = x[0].shape
        shape[axis] = x.map { $0.shape[axis] }.reduce(0, +)
        var out: [Float] = []
        out.reserveCapacity(shape.reduce(1, *))
        for a in 0..<outer {
            for t in x {
                let block = t.shape[axis] * inner
                out.append(contentsOf: t.data[(a * block)..<((a + 1) * block)])
            }
        }
        return Tensor(shape: shape, data: out)
    }

    private func transpose(_ input: Tensor, _ perm: [Int]) throws -> Tensor {
        let rank = input.shape.count
        guard perm.sorted() == Array(0..<rank) else { throw Failure.shape("Transpose") }
        var strides = [Int](repeating: 1, count: rank)
        for d in stride(from: rank - 2, through: 0, by: -1) { strides[d] = strides[d + 1] * input.shape[d + 1] }
        let shape = perm.map { input.shape[$0] }
        if rank == 3 {
            var out = [Float](repeating: 0, count: input.count)
            var position = 0
            for i in 0..<shape[0] {
                for j in 0..<shape[1] {
                    let base = i * strides[perm[0]] + j * strides[perm[1]]
                    for k in 0..<shape[2] {
                        out[position] = input.data[base + k * strides[perm[2]]]
                        position += 1
                    }
                }
            }
            return Tensor(shape: shape, data: out)
        }
        return try gather(shape, input) { index in zip(index, perm).reduce(0) { $0 + $1.0 * strides[$1.1] } }
    }

    private func slice(_ o: Operation, _ input: Tensor) throws -> Tensor {
        let rank = input.shape.count
        guard let starts = o.ints("starts"), let ends = o.ints("ends"), starts.count == ends.count
        else { throw Failure.shape("Slice") }
        let axes = (o.ints("axes") ?? Array(0..<starts.count)).map { $0 < 0 ? $0 + rank : $0 }
        let steps = o.ints("steps") ?? Array(repeating: 1, count: starts.count)
        guard axes.count == starts.count, steps.count == starts.count, steps.allSatisfy({ $0 > 0 }),
              axes.allSatisfy({ (0..<rank).contains($0) }) else { throw Failure.unsupported("Slice") }
        var begin = [Int](repeating: 0, count: rank), step = [Int](repeating: 1, count: rank)
        var shape = input.shape
        for i in 0..<axes.count {
            let d = axes[i], n = input.shape[d]
            let lo = Swift.min(Swift.max(starts[i] < 0 ? starts[i] + n : starts[i], 0), n)
            let hi = Swift.min(Swift.max(ends[i] < 0 ? ends[i] + n : ends[i], 0), n)
            begin[d] = lo
            step[d] = steps[i]
            shape[d] = hi > lo ? (hi - lo + steps[i] - 1) / steps[i] : 0
        }
        var strides = [Int](repeating: 1, count: rank)
        for d in stride(from: rank - 2, through: 0, by: -1) { strides[d] = strides[d + 1] * input.shape[d + 1] }
        return try gather(shape, input) { index in
            (0..<rank).reduce(0) { $0 + (begin[$1] + index[$1] * step[$1]) * strides[$1] }
        }
    }

    private func gather(_ shape: [Int], _ input: Tensor, _ offset: ([Int]) -> Int) throws -> Tensor {
        let total = shape.reduce(1, *)
        var out = [Float](repeating: 0, count: total)
        var index = [Int](repeating: 0, count: shape.count)
        for position in 0..<total {
            let source = offset(index)
            guard source >= 0, source < input.count else { throw Failure.shape("gather") }
            out[position] = input.data[source]
            var d = shape.count - 1
            while d >= 0 {
                index[d] += 1
                if index[d] < shape[d] { break }
                index[d] = 0
                d -= 1
            }
        }
        return Tensor(shape: shape, data: out)
    }

    private func normalize(_ input: Tensor, axis raw: Int, log: Bool) throws -> Tensor {
        let rank = input.shape.count
        let axis = raw < 0 ? raw + rank : raw
        guard (0..<rank).contains(axis) else { throw Failure.shape("Softmax") }
        let outer = input.shape[..<axis].reduce(1, *), n = input.shape[axis]
        let inner = input.shape[(axis + 1)...].reduce(1, *)
        var out = input.data
        for a in 0..<outer {
            for c in 0..<inner {
                var peak = -Float.infinity
                for k in 0..<n { peak = Swift.max(peak, input.data[(a * n + k) * inner + c]) }
                var sum: Float = 0
                for k in 0..<n { sum += Foundation.exp(input.data[(a * n + k) * inner + c] - peak) }
                for k in 0..<n {
                    let i = (a * n + k) * inner + c
                    out[i] = log ? input.data[i] - peak - Foundation.log(sum) : Foundation.exp(input.data[i] - peak) / sum
                }
            }
        }
        return Tensor(shape: input.shape, data: out)
    }
}
