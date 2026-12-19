import Foundation

/// Exponential backoff with jitter, capped (plan §7.2).
public struct RestartPolicy: Sendable, Equatable {
    public var initial: Duration
    public var multiplier: Double
    public var cap: Duration
    /// 0…1: how much of each delay is randomised. 0.2 means ±20 %.
    public var jitter: Double
    /// Give up after this many attempts; nil retries forever (the default for
    /// anything that matters on air).
    public var maxAttempts: Int?

    public init(initial: Duration = .milliseconds(500), multiplier: Double = 2, cap: Duration = .seconds(10), jitter: Double = 0.2, maxAttempts: Int? = nil) {
        self.initial = initial
        self.multiplier = multiplier
        self.cap = cap
        self.jitter = jitter
        self.maxAttempts = maxAttempts
    }

    public static let standard = RestartPolicy()
    /// For APIs (YouTube, Lampstand) where hammering doesn't help.
    public static let slow = RestartPolicy(initial: .seconds(5), multiplier: 2, cap: .seconds(120), jitter: 0.3)

    /// The delay before `attempt` (1-based), or nil if we've given up.
    public func delay(forAttempt attempt: Int, random: Double = Double.random(in: 0...1)) -> Duration? {
        if let maxAttempts, attempt > maxAttempts { return nil }
        let exponent = Double(max(0, attempt - 1))
        let base = min(initial.seconds * pow(multiplier, exponent), cap.seconds)
        let spread = base * jitter
        let jittered = base - spread + 2 * spread * min(max(random, 0), 1)
        return .milliseconds(Int((min(jittered, cap.seconds) * 1000).rounded()))
    }
}

public extension Duration {
    var seconds: Double {
        let (s, attos) = components
        return Double(s) + Double(attos) / 1e18
    }
}
