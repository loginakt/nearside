import Foundation

/// When to try again after a connection drops, and when to give up.
public struct ReconnectPolicy: Sendable {
    public let giveUpAfter: Double
    public init(giveUpAfter: Double = 120) { self.giveUpAfter = giveUpAfter }

    /// Seconds to wait before an attempt, counting from zero. The first is immediate.
    public func wait(beforeAttempt attempt: Int) -> Double {
        attempt == 0 ? 0 : min(0.5 * pow(2, Double(attempt - 1)), 5)
    }

    public func shouldGiveUp(elapsed: Double) -> Bool { elapsed >= giveUpAfter }
}

/// Notices a dead connection from traffic alone, which is sooner than the ten seconds the
/// streaming protocol itself waits.
public struct SilenceDetector: Sendable {
    /// Seconds without traffic before the connection counts as dead.
    public var limit: Double
    private var lastBytes: UInt64?
    private var lastChange = 0.0

    public init(limit: Double = 3) { self.limit = limit }

    /// Sound is sent all the time, so no new bytes at all means nothing is getting through.
    public mutating func isSilent(totalBytes: UInt64, now: Double) -> Bool {
        if totalBytes != lastBytes {
            lastBytes = totalBytes
            lastChange = now
        }
        return now - lastChange >= limit
    }
}
