import Foundation

/// A picture size and frame rate.
public struct StreamMode: Hashable, Codable, Sendable, CustomStringConvertible {
    public let width: Int
    public let height: Int
    public let fps: Int

    public init(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        self.fps = fps
    }

    public var description: String { "\(width)×\(height) at \(fps)" }

    /// The bitrate below which this mode starts to look worse than a smaller one would.
    /// HEVC needs roughly 0.045 bits per pixel for games; error correction adds a fifth.
    public var comfortableKbps: Int {
        Int(Double(width * height * fps) * 0.045 * 1.2 / 1000)
    }

    /// Every mode worth offering on a screen, best first. Motion is favoured over sharpness, because
    /// this is for playing with a controller.
    public static func choices(screenWidth: Int, screenHeight: Int, maxFPS: Int) -> [StreamMode] {
        let long = max(screenWidth, screenHeight), short = min(screenWidth, screenHeight)
        let steps: [(scale: Double, fps: Int)] = [(1, 120), (0.75, 120), (1, 60), (0.75, 60), (0.5, 60), (0.375, 60), (0.375, 30)]
        return steps.filter { $0.fps <= maxFPS }.map { step in
            // Video encoders need even sizes.
            StreamMode(width: Int(Double(long) * step.scale) / 2 * 2, height: Int(Double(short) * step.scale) / 2 * 2, fps: step.fps)
        }
    }

    public static func best(for kbps: Int, from choices: [StreamMode]) -> StreamMode {
        precondition(!choices.isEmpty)
        return choices.first { $0.comfortableKbps <= kbps } ?? choices[choices.count - 1]
    }
}
