import Foundation

/// What the connection did during one short interval.
public struct LinkSample: Sendable {
    public var receivedKbps: Double
    public var framesReceived: Int
    public var framesLost: Int
    public var packetsReceived: Int
    public var packetsRepaired: Int
    public var roundTripMs: Double?

    public init(receivedKbps: Double, framesReceived: Int, framesLost: Int, packetsReceived: Int,
                packetsRepaired: Int, roundTripMs: Double?) {
        self.receivedKbps = receivedKbps
        self.framesReceived = framesReceived
        self.framesLost = framesLost
        self.packetsReceived = packetsReceived
        self.packetsRepaired = packetsRepaired
        self.roundTripMs = roundTripMs
    }

    var frameLoss: Double {
        let total = framesReceived + framesLost
        return total == 0 ? 0 : Double(framesLost) / Double(total)
    }

    var packetLoss: Double {
        packetsReceived == 0 ? 0 : Double(packetsRepaired) / Double(packetsReceived)
    }
}

/// Chooses the bitrate. Falls quickly when the connection fills up, climbs carefully when it is clear.
///
/// The main signal is delay: when more is sent than the connection can carry, packets queue somewhere
/// along the way and the round trip gets longer before anything is lost. Loss without extra delay is
/// usually radio noise, where lowering quality would blur the picture and fix nothing.
public struct QualityController: Sendable {
    public let floor: Int
    public let ceiling: Int
    public private(set) var target: Int

    private var roundTrips: [(time: Double, ms: Double)] = []
    private var lastDrop = -Double.infinity
    private var lastTrouble = -Double.infinity
    /// The rate that last caused trouble, so the climb slows down near it instead of hitting it again.
    private var wall: (kbps: Double, time: Double)?

    public init(start: Int, floor: Int = 1_000, ceiling: Int) {
        self.floor = floor
        self.ceiling = max(floor, ceiling)
        target = min(max(start, floor), self.ceiling)
    }

    /// Returns a new bitrate when it should change. Call about once a second.
    public mutating func update(_ sample: LinkSample, now: Double) -> Int? {
        if let ms = sample.roundTripMs { roundTrips.append((now, ms)) }
        roundTrips.removeAll { now - $0.time > 60 }
        let usual = roundTrips.map(\.ms).min() ?? 0
        let queued = max(0, (sample.roundTripMs ?? usual) - usual)

        let filling = queued > max(25, usual * 0.6)
        let starved = sample.framesReceived == 0
        let losingFrames = sample.frameLoss > 0.02
        let heavyLoss = sample.frameLoss > 0.10 || sample.packetLoss > 0.10

        if starved || heavyLoss || filling || (losingFrames && queued > max(10, usual * 0.25)) {
            lastTrouble = now
            // Give each change time to work before judging it.
            guard now - lastDrop >= 1.5 else { return nil }
            lastDrop = now
            // While the connection is full, what gets through is what it can carry.
            let carried = sample.receivedKbps
            if carried > Double(floor), carried < Double(target) * 1.1 {
                wall = (carried, now)
                return move(to: min(carried * 0.85, Double(target) * 0.85))
            }
            wall = (Double(target), now)
            return move(to: Double(target) * (starved ? 0.5 : 0.7))
        }

        if losingFrames { lastTrouble = now }
        guard now - lastTrouble >= 3 else { return nil }
        // A still picture needs few bits. Getting them through proves nothing about a higher rate.
        guard sample.receivedKbps >= Double(target) * 0.5 else { return nil }

        var step = 1.15
        if let wall, now - wall.time < 45 {
            let near = Double(target) / wall.kbps
            if near > 0.8 { step = 1.03 }
        }
        return move(to: Double(target) * step)
    }

    private mutating func move(to kbps: Double) -> Int? {
        let next = min(max(Int(kbps), floor), ceiling)
        // Tiny changes are not worth a request.
        guard abs(next - target) * 50 >= target || (next != target && (next == floor || next == ceiling)) else { return nil }
        target = next
        return next
    }
}
