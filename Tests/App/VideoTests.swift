import AVFoundation
import VideoToolbox
import XCTest
@testable import Nearside

/// Feeds real compressed video through the renderer, packed the way the connection library delivers it.
@MainActor
final class VideoTests: XCTestCase {
    func testShowsHEVC() async throws { try await check(kCMVideoCodecType_HEVC, format: VIDEO_FORMAT_H265) }
    func testShowsH264() async throws { try await check(kCMVideoCodecType_H264, format: VIDEO_FORMAT_H264) }

    private func check(_ codec: CMVideoCodecType, format: Int32) async throws {
        let frames = try TestVideo.make(codec: codec, count: 90)
        let renderer = VideoRenderer()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        renderer.layer.frame = window.bounds
        window.layer.addSublayer(renderer.layer)

        XCTAssertEqual(renderer.setup(format: format), 0)
        var accepted = 0
        for frame in frames {
            let now = CACurrentMediaTime()
            if frame.withUnit({ renderer.decode($0, captured: now, arrived: now) }) { accepted += 1 }
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(500))
        let output = renderer.layer.sampleBufferRenderer
        let counters = renderer.takeCounters()
        XCTAssertNotEqual(output.status, .failed, String(describing: output.error))
        XCTAssertEqual(accepted, frames.count, "Frames were refused: \(String(describing: output.error))")

        let shown = try XCTUnwrap(output.displayedPixelBuffer(), "Nothing on the screen")
        XCTAssertEqual(CVPixelBufferGetWidth(shown), 640)
        print("RESULT video \(format == VIDEO_FORMAT_H264 ? "H.264" : "HEVC"): \(accepted) of \(frames.count) frames accepted, \(String(format: "%.1f", counters.decodeMs)) ms to decode one, skipped ahead \(counters.skips) times, and the picture is on the screen")
    }

    /// Damaged video must never crash the app, and must lead to a request for a fresh picture or be ignored.
    func testDamagedVideo() async throws {
        let frames = try TestVideo.make(codec: kCMVideoCodecType_HEVC, count: 30)
        let renderer = VideoRenderer()
        XCTAssertEqual(renderer.setup(format: VIDEO_FORMAT_H265), 0)
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            for var frame in frames {
                for piece in frame.pieces.indices where Int.random(in: 0..<3, using: &random) == 0 {
                    frame.pieces[piece].data.removeLast(Int.random(in: 0...frame.pieces[piece].data.count, using: &random))
                    for i in frame.pieces[piece].data.indices where Int.random(in: 0..<10, using: &random) == 0 {
                        frame.pieces[piece].data[i] = .random(in: 0...255, using: &random)
                    }
                }
                let now = CACurrentMediaTime()
                _ = frame.withUnit { renderer.decode($0, captured: now, arrived: now) }
            }
        }
    }
}

/// Compresses a simple moving picture with Apple's encoder and splits it into pieces with start markers.
struct TestVideo {
    struct Frame {
        var pieces: [(type: Int32, data: [UInt8])]
        var isKeyFrame: Bool

        /// Builds the library's linked list for as long as `body` runs.
        func withUnit<T>(_ body: (PDECODE_UNIT) -> T) -> T {
            let entries = UnsafeMutablePointer<LENTRY>.allocate(capacity: max(pieces.count, 1))
            defer { entries.deallocate() }
            let buffers = pieces.map { piece in
                let copy = UnsafeMutablePointer<CChar>.allocate(capacity: max(piece.data.count, 1))
                for (i, byte) in piece.data.enumerated() { copy[i] = CChar(bitPattern: byte) }
                return copy
            }
            defer { buffers.forEach { $0.deallocate() } }
            for i in pieces.indices {
                entries[i] = LENTRY(next: i + 1 < pieces.count ? entries + i + 1 : nil, data: buffers[i],
                                    length: Int32(pieces[i].data.count), bufferType: pieces[i].type)
            }
            var unit = DECODE_UNIT()
            unit.frameType = isKeyFrame ? FRAME_TYPE_IDR : FRAME_TYPE_PFRAME
            unit.fullLength = Int32(pieces.reduce(0) { $0 + $1.data.count })
            unit.bufferList = pieces.isEmpty ? nil : entries
            return body(&unit)
        }
    }

    static func make(codec: CMVideoCodecType, count: Int) throws -> [Frame] {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 640, height: 360, codecType: codec, encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard let session else { throw XCTSkip("This machine has no encoder for the test (\(status))") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        var samples: [CMSampleBuffer] = []
        let lock = NSLock()
        for i in 0..<count {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &buffer)
            let picture = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(picture, [])
            memset(CVPixelBufferGetBaseAddress(picture)!, Int32(40 + i * 2), CVPixelBufferGetDataSize(picture))
            CVPixelBufferUnlockBaseAddress(picture, [])
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: picture, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
                duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, sample in
                    if let sample { lock.withLock { samples.append(sample) } }
                }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return try samples.map { try frame($0, isHEVC: codec == kCMVideoCodecType_HEVC) }
    }

    private static func frame(_ sample: CMSampleBuffer, isHEVC: Bool) throws -> Frame {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyFrame = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let marker: [UInt8] = [0, 0, 0, 1]
        var pieces: [(type: Int32, data: [UInt8])] = []
        if isKeyFrame {
            let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let types = isHEVC ? [BUFFER_TYPE_VPS, BUFFER_TYPE_SPS, BUFFER_TYPE_PPS] : [BUFFER_TYPE_SPS, BUFFER_TYPE_PPS]
            for (i, type) in types.enumerated() {
                var bytes: UnsafePointer<UInt8>?, size = 0
                let read = isHEVC ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
                XCTAssertEqual(read(format, i, &bytes, &size, nil, nil), noErr)
                pieces.append((type, marker + UnsafeBufferPointer(start: bytes, count: size)))
            }
        }
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        var data = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count, destination: &data)
        // Swap each length for a marker.
        var picture: [UInt8] = [], offset = 0
        while offset + 4 <= data.count {
            let length = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            picture += marker + data[(offset + 4)..<(offset + 4 + length)]
            offset += 4 + length
        }
        pieces.append((BUFFER_TYPE_PICDATA, picture))
        return Frame(pieces: pieces, isKeyFrame: isKeyFrame)
    }
}
