import Foundation

/// The decisions behind Lantern steering the camera's own picture. Pure, so
/// they're tested against a simulated camera; the app feeds them
/// measurements (`CameraAnalysis`) and sends the results to `PTZControl`.
public enum CameraAssist {
    /// Keeps a face well exposed with the camera's manual exposure level.
    /// Small, slow steps (viewers shouldn't see it breathe), nothing inside
    /// a dead band, and nothing at all without a face.
    public enum Exposure {
        public static let deadBand = 0.035
        public static let maxStep = 0.012

        /// The next level, or nil to leave it.
        public static func next(level: Double, faceBrightness: Double?, target: Double) -> Double? {
            guard let measured = faceBrightness else { return nil }
            let error = target - measured
            guard abs(error) > deadBand else { return nil }
            let step = min(maxStep, max(-maxStep, error * 0.3))
            let next = min(1, max(0, level + step))
            return next == level ? nil : next
        }
    }

    /// Sets manual red and blue so a white sheet in the middle of the
    /// picture comes out neutral. One step per measurement.
    public enum WhiteBalance {
        public static let tolerance = 0.02

        public struct Step: Equatable, Sendable {
            public var red: Double
            public var blue: Double
            public var done: Bool
        }

        public static func next(red: Double, blue: Double, centre rgb: SIMD3<Double>) -> Step {
            guard rgb.y > 0.02 else { return Step(red: red, blue: blue, done: true) }   // too dark to judge
            let r = rgb.x / rgb.y, b = rgb.z / rgb.y
            let done = abs(r - 1) < tolerance && abs(b - 1) < tolerance
            func adjust(_ gain: Double, _ ratio: Double) -> Double {
                min(1, max(0, gain + min(0.06, max(-0.06, (1 - ratio) * 0.25))))
            }
            return Step(red: done ? red : adjust(red, r), blue: done ? blue : adjust(blue, b), done: done)
        }

        /// Whether a picture is plausibly a white sheet: bright, and not far
        /// off neutral (so a coloured wall isn't "corrected" to grey).
        public static func looksWhite(_ rgb: SIMD3<Double>) -> Bool {
            guard rgb.y > 0.15 else { return false }
            return abs(rgb.x / rgb.y - 1) < 0.5 && abs(rgb.z / rgb.y - 1) < 0.5
        }
    }

    /// Contrast focus: a coarse sweep through the whole range, then a fine
    /// one around the sharpest point. The camera is told each position, and
    /// the sharpness measured once the lens has settled.
    public struct FocusSweep: Sendable {
        public static let coarseSteps = 12
        public static let fineSteps = 6

        private var plan: [Double]
        private var results: [(position: Double, sharpness: Double)] = []
        private var refined = false

        public init() {
            plan = (0...Self.coarseSteps).map { Double($0) / Double(Self.coarseSteps) }
        }

        /// The next position to measure, or nil when finished.
        public var nextPosition: Double? { plan.first }

        /// The sharpness at the position `nextPosition` returned.
        public mutating func record(sharpness: Double) {
            guard let p = plan.first else { return }
            plan.removeFirst()
            results.append((p, sharpness))
            if plan.isEmpty, !refined, let best = best {
                refined = true
                let span = 1 / Double(Self.coarseSteps)
                plan = (0...Self.fineSteps).map { best - span + 2 * span * Double($0) / Double(Self.fineSteps) }
                    .filter { (0...1).contains($0) && abs($0 - best) > 1e-9 }
            }
        }

        public var best: Double? { results.max { $0.sharpness < $1.sharpness }?.position }
        public var isFinished: Bool { refined && plan.isEmpty }
        /// Measurements taken in total (for progress).
        public var measured: Int { results.count }
        public static let totalMeasurements = coarseSteps + 1 + fineSteps
    }
}
