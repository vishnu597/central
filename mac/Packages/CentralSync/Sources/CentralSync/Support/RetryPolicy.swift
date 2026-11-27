import CentralCore
import Foundation

/// Exponential backoff with bounded jitter.
public struct RetryPolicy: Sendable, Hashable {
    public var baseDelay: TimeInterval
    public var multiplier: Double
    public var maxDelay: TimeInterval
    /// After this many failed attempts the item moves to `failed`.
    public var maxAttempts: Int
    /// Fraction of the delay used as ± jitter (0 disables jitter).
    public var jitter: Double

    public init(
        baseDelay: TimeInterval = 1,
        multiplier: Double = 2,
        maxDelay: TimeInterval = 300,
        maxAttempts: Int = 8,
        jitter: Double = 0.2
    ) {
        self.baseDelay = baseDelay
        self.multiplier = multiplier
        self.maxDelay = maxDelay
        self.maxAttempts = maxAttempts
        self.jitter = jitter
    }

    /// Delay before the next attempt, after `attempt` failures (1-based).
    /// `unitRandom` is in [0, 1); 0.5 means "no jitter".
    public func delay(afterAttempt attempt: Int, unitRandom: Double) -> TimeInterval {
        let exponent = Double(max(0, attempt - 1))
        let raw = min(maxDelay, baseDelay * pow(multiplier, exponent))
        let offset = raw * jitter * (unitRandom * 2 - 1)
        return min(maxDelay, max(0, raw + offset))
    }
}

/// Injectable randomness for jitter.
public struct RandomSource: Sendable {
    public let next: @Sendable () -> Double

    public init(_ next: @escaping @Sendable () -> Double) {
        self.next = next
    }

    public static let system = RandomSource { Double.random(in: 0..<1) }
    /// Always returns 0.5, i.e. zero jitter.
    public static let centered = RandomSource { 0.5 }
}
