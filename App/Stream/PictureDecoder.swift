import QuartzCore
import VideoToolbox

/// Turns compressed frames into pictures with the phone's video hardware.
///
/// The system's video layer can do this by itself, but it never says when it falls behind, for example on a hot phone,
/// and then the delay grows without limit. This keeps count, so the stream can skip ahead instead.
final class PictureDecoder: @unchecked Sendable {
    enum Outcome {
        case picture(CVImageBuffer)
        case nothing
        case failed(OSStatus)
    }

    private let lock = NSLock()
    private var session: VTDecompressionSession?
    /// When each unfinished frame was handed over.
    private var waiting: [Int: Double] = [:]
    private var nextID = 0

    /// Seconds that the oldest unfinished frame has been waiting.
    func delay(now: Double) -> Double { lock.withLock { waiting.values.min().map { now - $0 } ?? 0 } }

    func start(_ description: CMVideoFormatDescription) -> Bool {
        stop()
        var made: VTDecompressionSession?
        let shareable = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: nil, imageBufferAttributes: shareable,
            outputCallback: nil, decompressionSessionOut: &made)
        guard status == noErr, let made else { return false }
        VTSessionSetProperty(made, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        lock.withLock { session = made }
        return true
    }

    /// Forgets every unfinished frame.
    func stop() {
        let old = lock.withLock {
            defer { (session, waiting) = (nil, [:]) }
            return session
        }
        if let old { VTDecompressionSessionInvalidate(old) }
    }

    /// Calls `done` on another thread, in order, with how many seconds it took. Frames forgotten by `stop` are never reported.
    func decode(_ sample: CMSampleBuffer, done: @escaping @Sendable (Outcome, Double) -> Void) -> Bool {
        let began = CACurrentMediaTime()
        let (current, id) = lock.withLock {
            nextID += 1
            if session != nil { waiting[nextID] = began }
            return (session, nextID)
        }
        guard let current else { return false }
        let status = VTDecompressionSessionDecodeFrame(
            current, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil
        ) { [weak self] status, _, image, _, _ in
            guard let self, self.lock.withLock({ self.waiting.removeValue(forKey: id) }) != nil else { return }
            let outcome: Outcome = if status != noErr { .failed(status) } else if let image { .picture(image) } else { .nothing }
            done(outcome, CACurrentMediaTime() - began)
        }
        if status != noErr { lock.withLock { waiting[id] = nil } }
        return status == noErr
    }
}
