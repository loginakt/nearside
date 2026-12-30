import Foundation

/// What the connection did during one short interval.
public struct LinkSample: Sendable {
    public var receivedKbps: Double
    public var framesReceived: Int
    public var framesLost: Int
    public var packetsReceived: Int
    public var packetsRepaired: Int
    /// Milliseconds that everything is waiting in a queue somewhere along the way. See `QueueMeter`.
    public var queuedMs: Double

    public init(receivedKbps: Double, framesReceived: Int, framesLost: Int, packetsReceived: Int,
                packetsRepaired: Int, queuedMs: Double) {
        self.receivedKbps = receivedKbps
        self.framesReceived = framesReceived
        self.framesLost = framesLost
        self.packetsReceived = packetsReceived
        self.packetsRepaired = packetsRepaired
        self.queuedMs = queuedMs
    }

    var frameLoss: Double {
        let total = framesReceived + framesLost
        return total == 0 ? 0 : Double(framesLost) / Double(total)
    }

    var packetLoss: Double {
        packetsReceived == 0 ? 0 : Double(packetsRepaired) / Double(packetsReceived)
    }

    /// Bad enough that anyone would notice.
    public var isStruggling: Bool { frameLoss > 0.1 || queuedMs > 100 || framesReceived == 0 }
}

/// Notices a queue building up from when frames arrive, which is much sooner than a ping would.
///
/// Even the luckiest frame of an interval is late when there is a queue. One that is late on its own is not a queue.
public struct QueueMeter: Sendable {
    private var fastest: [(time: Double, delay: Double)] = []
    private var current = Double.infinity
    private var lastQueue = 0.0

    public init() {}

    /// `captured` is the PC's clock and `arrived` is the phone's. They do not need to agree.
    public mutating func add(captured: Double, arrived: Double) {
        current = min(current, arrived - captured)
    }

    /// Ends an interval. Returns the milliseconds of queue during it, or the last known when no frame arrived.
    public mutating func take(now: Double) -> Double {
        guard current.isFinite else { return lastQueue }
        defer { current = .infinity }
        // A leap means one of the clocks was reset, not that frames took seconds longer.
        if let last = fastest.last, abs(current - last.delay) > 5 { fastest = [] }
        fastest.removeAll { now - $0.time > 60 || $0.delay >= current }
        fastest.append((now, current))
        lastQueue = (current - fastest[0].delay) * 1000
        return lastQueue
    }
}

/// Chooses the bitrate. Falls quickly when the connection fills up, climbs carefully when it is clear.
///
/// The main signal is delay: when more is sent than the connection can carry, packets queue somewhere
/// along the way and arrive later before any are lost. Loss without extra delay is usually radio noise,
/// where lowering quality would blur the picture and fix nothing.
public struct QualityController: Sendable {
    public let floor: Int
    public let ceiling: Int
    public private(set) var target: Int

    private var lastChange = -Double.infinity
    private var lastTrouble = -Double.infinity
    private var lastFrame: Double?
    /// The rate that last filled the connection, so the climb slows down near it instead of hitting it again.
    private var wall: (kbps: Double, time: Double)?

    public init(start: Int, floor: Int = 1_000, ceiling: Int) {
        self.floor = floor
        self.ceiling = max(floor, ceiling)
        target = min(max(start, floor), self.ceiling)
    }

    /// Returns a new bitrate when it should change. Call a few times a second.
    public mutating func update(_ sample: LinkSample, now: Double) -> Int? {
        if sample.framesReceived > 0 || lastFrame == nil { lastFrame = now }
        let starved = now - lastFrame! >= 0.7
        let losingFrames = sample.frameLoss > 0.02
        let heavyLoss = sample.frameLoss > 0.25 || sample.packetLoss > 0.12
        let filling = sample.queuedMs > 25 || (losingFrames && sample.queuedMs > 8)

        if starved || heavyLoss || filling {
            lastTrouble = now
            // Give each change time to work before judging it.
            guard now - lastChange >= 0.6 else { return nil }
            // While the connection is full, what gets through is what it can carry.
            let carried = min(sample.receivedKbps, Double(target))
            if !starved, carried > Double(floor) {
                wall = (carried, now)
                // Go low enough to empty the queue in about a second.
                return move(to: carried * max(0.5, 0.9 - sample.queuedMs / 1000), now: now)
            }
            wall = (Double(target), now)
            return move(to: Double(target) * 0.5, now: now)
        }

        if losingFrames { lastTrouble = now }
        // A connection that has only just emptied gets most of its speed back at once.
        if let wall, now - wall.time < 5, now - lastTrouble >= 0.4, Double(target) < wall.kbps * 0.8 {
            return move(to: wall.kbps * 0.85, now: now)
        }
        guard now - lastTrouble >= 2, now - lastChange >= 1 else { return nil }
        // A still picture needs few bits. Getting them through proves nothing about a higher rate.
        guard sample.receivedKbps >= Double(target) * 0.5 else { return nil }

        let isNearWall = wall.map { now - $0.time < 45 && Double(target) > $0.kbps * 0.8 } ?? false
        return move(to: Double(target) * (isNearWall ? 1.03 : 1.15), now: now)
    }

    private mutating func move(to kbps: Double, now: Double) -> Int? {
        let next = min(max(Int(kbps), floor), ceiling)
        // Tiny changes are not worth a request.
        guard abs(next - target) * 50 >= target || (next != target && (next == floor || next == ceiling)) else { return nil }
        target = next
        lastChange = now
        return next
    }
}
