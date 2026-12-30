import CoreGraphics
import Foundation

/// Turns touches into mouse actions, the way a laptop trackpad does.
///
/// One finger moves, a tap clicks, a two-finger tap right-clicks, two fingers scroll,
/// and a tap followed straight away by a drag holds the button down.
public struct Trackpad {
    public enum Button: Equatable, Sendable { case left, right }
    public enum Action: Equatable, Sendable {
        case move(Int16, Int16)
        case scroll(Int16)
        case button(Button, isDown: Bool)
    }

    private var center: CGPoint?
    private var fingers = 0
    private var mostFingers = 0
    private var startTime = 0.0
    private var travelled = 0.0
    private var lastTap = -Double.infinity
    private var isDragging = false
    private var leftover = CGPoint.zero

    public init() {}

    public mutating func update(points: [CGPoint], time: Double) -> [Action] {
        guard !points.isEmpty else { return lift(time: time) }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let middle = CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
        var actions: [Action] = []

        if fingers == 0 {
            (startTime, travelled, mostFingers, leftover) = (time, 0, 0, .zero)
            if time - lastTap < 0.25, points.count == 1 {
                isDragging = true
                actions.append(.button(.left, isDown: true))
            }
        } else if points.count == fingers, let center {
            let x = middle.x - center.x, y = middle.y - center.y
            travelled += hypot(x, y)
            // Ignore the small wobble of a tap.
            if travelled > 6 || isDragging { actions += slide(x: x, y: y) }
        }
        fingers = points.count
        mostFingers = max(mostFingers, fingers)
        center = middle
        return actions
    }

    public mutating func cancel() -> [Action] {
        fingers = 0
        center = nil
        defer { isDragging = false }
        return isDragging ? [.button(.left, isDown: false)] : []
    }

    private mutating func slide(x: CGFloat, y: CGFloat) -> [Action] {
        if fingers >= 2 {
            leftover.y += y * 4
            let amount = leftover.y.rounded(.towardZero)
            leftover.y -= amount
            return amount == 0 ? [] : [.scroll(Self.clamp(amount))]
        }
        // Slow movements are precise and quick ones cover the screen.
        let gain = 1.2 + min(hypot(x, y) / 12, 1.8)
        leftover.x += x * gain
        leftover.y += y * gain
        let whole = CGPoint(x: leftover.x.rounded(.towardZero), y: leftover.y.rounded(.towardZero))
        leftover.x -= whole.x
        leftover.y -= whole.y
        return whole == .zero ? [] : [.move(Self.clamp(whole.x), Self.clamp(whole.y))]
    }

    private mutating func lift(time: Double) -> [Action] {
        guard fingers > 0 else { return [] }
        fingers = 0
        center = nil
        if isDragging {
            isDragging = false
            return [.button(.left, isDown: false)]
        }
        guard time - startTime < 0.25, travelled <= 6 else { return [] }
        if mostFingers == 1 {
            lastTap = time
            return [.button(.left, isDown: true), .button(.left, isDown: false)]
        }
        return mostFingers == 2 ? [.button(.right, isDown: true), .button(.right, isDown: false)] : []
    }

    private static func clamp(_ value: CGFloat) -> Int16 { Int16(min(max(value, -32_000), 32_000)) }
}
