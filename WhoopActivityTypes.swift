// From whoop-activity 1.5.0 (swift/WhoopActivity/Sources/WhoopActivityCore). Only minBurstSeconds differs.
import Foundation

/// Fixed by the model.
public enum WhoopActivityConstants {
    public static let sampleRateHz: Double = 20       // model input rate
    public static let windowSeconds: Double = 10
    public static let windowSamples: Int = 200        // 10 s at 20 Hz
    public static let hrLength: Int = 10              // 1 Hz HR values per window
    public static let gravity: Double = 9.80665       // m/s² per g
    /// Shortest motion burst that is still classified (duty-cycled capture, e.g. 3–8 s per minute).
    /// 2.9, not 3: three 1 s packets of 100 Hz samples span 2.99 s from first to last sample.
    /// HaRVest: a WHOOP 4.0 samples at about 104 Hz, so three full packets span 2.87 s. 2.85 keeps them.
    public static let minBurstSeconds: Double = 2.85
    /// Median spacing between windows above this → the duty-cycled session parameters are used.
    public static let dutySpacingSeconds: Double = 20
    /// Continuous capture: one window every 10 s (the spacing the timeline model expects).
    public static let gridSeconds: Double = 10
    public static let gymFamily: Set<String> = ["strength", "hiit", "jump_rope", "rowing", "elliptical"]
}

/// One raw accelerometer sample. `t` in seconds (any epoch), x/y/z in **g** (divide m/s² by 9.80665).
public struct AccelSample: Sendable {
    public var t: Double
    public var x: Double
    public var y: Double
    public var z: Double
    public init(t: Double, x: Double, y: Double, z: Double) {
        self.t = t; self.x = x; self.y = y; self.z = z
    }
}

/// One heart-rate sample. `t` in seconds on the same clock as the accelerometer.
public struct HrSample: Sendable {
    public var t: Double
    public var bpm: Double
    public init(t: Double, bpm: Double) { self.t = t; self.bpm = bpm }
}

/// Session-detection parameters.
public struct SessionParams: Codable, Sendable {
    public var smoothS: Double
    public var onThr: Double
    public var offThr: Double
    public var maxGapS: Double
    public var minWorkoutS: Double
    public var minWalkS: Double
    public var includeWalks: Bool
    public var minHrElevBpm: Double
    public var gymOnThr: Double
    public var gymOffThr: Double
    public var hrKeepBpm: Double
    public var minWalkConf: Double

    enum CodingKeys: String, CodingKey {
        case smoothS = "smooth_s", onThr = "on_thr", offThr = "off_thr", maxGapS = "max_gap_s"
        case minWorkoutS = "min_workout_s", minWalkS = "min_walk_s", includeWalks = "include_walks"
        case minHrElevBpm = "min_hr_elev_bpm", gymOnThr = "gym_on_thr", gymOffThr = "gym_off_thr"
        case hrKeepBpm = "hr_keep_bpm", minWalkConf = "min_walk_conf"
    }
}

/// The settings stored with the model.
public struct ModelCard: Codable, Sendable {
    public struct Sports: Codable, Sendable {
        public var classes: [String]
        public var minWindows: Int
        public var minParent: Double
        public var minScore: Double
        public var minMargin: Double
        enum CodingKeys: String, CodingKey {
            case classes, minWindows = "min_windows", minParent = "min_parent"
            case minScore = "min_score", minMargin = "min_margin"
        }
    }
    public var sports: Sports? = nil
    public struct ParamSet: Codable, Sendable {
        public var params: SessionParams
        public var paramsDutyCycled: SessionParams?
        enum CodingKeys: String, CodingKey {
            case params, paramsDutyCycled = "params_duty_cycled"
        }
    }
    public struct Postprocess: Codable, Sendable {
        /// Tuned for the output of the temporal model (stage 2).
        public var params: SessionParams
        public var paramsDutyCycled: SessionParams?
        /// Fallback when the temporal model is not used.
        public var stage1Only: ParamSet?
        enum CodingKeys: String, CodingKey {
            case params, paramsDutyCycled = "params_duty_cycled", stage1Only = "stage1_only"
        }
    }
    public struct Temporal: Codable, Sendable {
        public var file: String
    }
    public var file: String?
    public var version: String?
    public var classes: [String]
    public var workoutClasses: [String]
    public var recommendedHopS: Double?
    /// false/absent: don't give HR to the window model (v1.2 learned "HR present = not sports"); HR still feeds
    /// the temporal model and the session rules.
    public var windowModelUsesHr: Bool?
    public var temporal: Temporal?
    public var postprocess: Postprocess

    enum CodingKeys: String, CodingKey {
        case file, version, classes, workoutClasses = "workout_classes", recommendedHopS = "recommended_hop_s",
             windowModelUsesHr = "window_model_uses_hr", temporal, postprocess, sports
    }

    public static func load(from url: URL) throws -> ModelCard {
        try JSONDecoder().decode(ModelCard.self, from: Data(contentsOf: url))
    }
}

/// A detected workout (or walk).
public struct Session: Sendable, Equatable {
    public var start: Double            // seconds, same clock as the input
    public var end: Double
    public var durationS: Double
    public var type: String             // "running", "cycling", ..., or "walking"
    public var confidence: Double       // share for the broad class before naming a sport
    public var parentType: String? = nil
    public var sportConfidence: Double? = nil
    public var breakdown: [(String, Double)]   // mean class probabilities over the session, >= 0.02, descending
    public var medianHrAboveRest: Double?

    public static func == (a: Session, b: Session) -> Bool {
        a.start == b.start && a.end == b.end && a.type == b.type && a.confidence == b.confidence &&
            a.parentType == b.parentType && a.sportConfidence == b.sportConfidence &&
            a.medianHrAboveRest == b.medianHrAboveRest &&
            a.breakdown.map(\.0) == b.breakdown.map(\.0) && a.breakdown.map(\.1) == b.breakdown.map(\.1)
    }
}

/// Model-ready windows cut from a stream.
public struct Windows: Sendable {
    /// count × 200 × 3, row-major (window, sample, axis), in g.
    public var accel: [Float]
    /// count × 10 bpm; NaN where missing.
    public var hr: [Float]
    /// Window start times (seconds).
    public var starts: [Double]
    public var count: Int { starts.count }
    /// true when all 10 HR values are valid.
    public var hrValid: [Bool]
    /// Median window HR minus resting HR (NaN when HR incomplete) — used by the HR gate.
    public var hrElev: [Double]
}
