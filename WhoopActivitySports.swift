// From whoop-activity 1.5.0 (swift/WhoopActivity/Sources/WhoopActivityCore), unchanged.
import Foundation

/// Pool evidence only within a located sport clip. A nil answer preserves the generic type.
public func identifySport(logits: [[Float]], parent: [Float], config: ModelCard.Sports)
    -> (type: String, confidence: Double)? {
    let width = config.classes.count
    guard logits.count == parent.count, width >= 2 else { return nil }
    var sums = [Double](repeating: 0, count: width)
    var used = 0
    var weight = 0.0
    for (row, value) in zip(logits, parent) {
        let w = Double(value)
        guard row.count == width else { return nil }
        guard w >= config.minParent, w <= 1, row.allSatisfy({ $0.isFinite }) else { continue }
        for j in 0..<width { sums[j] += w * Double(row[j]) }
        used += 1
        weight += w
    }
    guard used >= config.minWindows, weight > 0, let peak = sums.max() else { return nil }
    let scores = sums.map { exp(($0 - peak) / weight) }
    let total = scores.reduce(0, +)
    let rank = scores.indices.sorted { scores[$0] > scores[$1] }
    let type = config.classes[rank[0]], score = scores[rank[0]] / total
    guard type != "other", score >= config.minScore,
          score - scores[rank[1]] / total >= config.minMargin else { return nil }
    return (type, score)
}
