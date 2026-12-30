import Foundation

/// Decides when each frame should appear.
///
/// Frames leave the PC evenly spaced but arrive unevenly. Showing each one the moment it arrives looks
/// like stutter; holding every frame for a fixed time adds lag. This holds frames only as long as the
/// connection's recent unevenness needs, which is close to nothing on a good connection.
public struct PlayoutClock: Sendable {
    /// The longest a frame may be held back, in seconds.
    public let maxHold: Double
    /// How long frames are being held at the moment.
    public private(set) var hold = 0.0
    public private(set) var lateFrames = 0

    private var delays: [Double] = []
    private var next = 0
    private var sinceUpdate = 0
    private var fastest = Double.infinity
    private var lastShown = -Double.infinity
    private static let memory = 240

    public init(maxHold: Double = 0.025) {
        self.maxHold = maxHold
        delays.reserveCapacity(PlayoutClock.memory)
    }

    /// `captured` is the PC's clock and `arrived` is the phone's. They do not need to agree.
    /// Returns when to show the frame on the phone's clock, or nil to show it straight away.
    public mutating func showTime(captured: Double, arrived: Double) -> Double? {
        let delay = arrived - captured
        if delays.count < PlayoutClock.memory {
            delays.append(delay)
        } else {
            delays[next] = delay
        }
        next = (next + 1) % PlayoutClock.memory

        // A jump of a second or more means a new clock, for example after the PC changed display mode.
        if abs(delay - fastest) > 1, fastest.isFinite {
            self = PlayoutClock(maxHold: maxHold)
            delays.append(delay)
            next = 1
        }

        sinceUpdate += 1
        if delay < fastest || sinceUpdate >= 15 || delays.count < 15 {
            sinceUpdate = 0
            let sorted = delays.sorted()
            fastest = sorted[0]
            let needed = min(sorted[(sorted.count - 1) * 95 / 100] - fastest, maxHold)
            // React to trouble at once, and relax slowly so the motion stays even.
            hold = needed > hold ? needed : max(needed, hold - 0.0005)
        }

        let due = max(captured + fastest + hold, lastShown)
        guard due > arrived else {
            if arrived - due > 0.002 { lateFrames += 1 }
            lastShown = arrived
            return nil
        }
        lastShown = due
        return due
    }
}
