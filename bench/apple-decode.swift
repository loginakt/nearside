// Times Apple's HEVC decoder one frame at a time, at the sizes a phone streams.
// Build and run on a Mac: swiftc -O bench/apple-decode.swift -o decode && ./decode
import CoreMedia
import Foundation
import VideoToolbox

struct BenchError: Error, CustomStringConvertible {
    let description: String
}

func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw BenchError(description: "\(what) failed with status \(status)") }
}

/// A moving gradient with noisy blocks, so frames are neither trivial nor pure static.
func makeFrame(width: Int, height: Int, index: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
    try check(
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &buffer),
        "CVPixelBufferCreate")
    guard let buffer else { throw BenchError(description: "no pixel buffer") }

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
            throw BenchError(description: "no plane \(plane)")
        }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
        for y in 0..<rows {
            for x in 0..<stride {
                let block = UInt32(truncatingIfNeeded: (x / 16) &* 73_856_093 ^ (y / 16) &* 19_349_663 ^ (index / 4))
                let noise = Int((block &* 2_654_435_761) >> 27)
                pixels[y * stride + x] = UInt8(16 + (x + y + index * 4 + noise) % 219)
            }
        }
    }
    return buffer
}

func encode(width: Int, height: Int, fps: Int, bitrate: Int, count: Int) throws -> [CMSampleBuffer] {
    var created: VTCompressionSession?
    try check(
        VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created),
        "VTCompressionSessionCreate")
    guard let session = created else { throw BenchError(description: "no encoder") }
    defer { VTCompressionSessionInvalidate(session) }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 100_000 as CFNumber)

    let lock = NSLock()
    var samples: [CMSampleBuffer] = []
    for index in 0..<count {
        let frame = try makeFrame(width: width, height: height, index: index)
        let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))
        try check(
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: frame, presentationTimeStamp: time, duration: .invalid,
                frameProperties: nil, infoFlagsOut: nil
            ) { status, _, sample in
                guard status == noErr, let sample else { return }
                lock.lock()
                samples.append(sample)
                lock.unlock()
            },
            "VTCompressionSessionEncodeFrame")
    }
    try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "CompleteFrames")
    return samples
}

func measure(width: Int, height: Int, fps: Int, bitrate: Int) throws {
    let samples = try encode(width: width, height: height, fps: fps, bitrate: bitrate, count: 360)
    guard let first = samples.first, let format = CMSampleBufferGetFormatDescription(first) else {
        throw BenchError(description: "the encoder produced nothing")
    }

    var created: VTDecompressionSession?
    let output = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ] as CFDictionary
    try check(
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: output, outputCallback: nil, decompressionSessionOut: &created),
        "VTDecompressionSessionCreate")
    guard let session = created else { throw BenchError(description: "no decoder") }
    defer { VTDecompressionSessionInvalidate(session) }

    var hardware: CFTypeRef?
    VTSessionCopyProperty(
        session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
        allocator: nil, valueOut: &hardware)

    var times: [Double] = []
    for (index, sample) in samples.enumerated() {
        var decoded = false
        let start = DispatchTime.now().uptimeNanoseconds
        // No async flag, so this returns once the picture is ready.
        try check(
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                status, _, image, _, _ in decoded = status == noErr && image != nil
            },
            "VTDecompressionSessionDecodeFrame")
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        guard decoded else { throw BenchError(description: "frame \(index) did not decode") }
        if index >= 60 { times.append(elapsed) }  // Skip warm-up.
    }
    times.sort()
    let bytes = samples.reduce(0) { $0 + CMSampleBufferGetTotalSampleSize($1) }
    print(String(
        format: "%dx%d@%d  hardware=%@  frames=%d  median=%.2f ms  p95=%.2f ms  min=%.2f ms  avg frame=%d KB",
        width, height, fps, (hardware as? Bool).map { $0 ? "yes" : "no" } ?? "unknown", times.count,
        times[times.count / 2], times[times.count * 95 / 100], times[0], bytes / samples.count / 1024))
}

do {
    for _ in 1...3 {
        try measure(width: 1434, height: 660, fps: 60, bitrate: 10_000_000)
        try measure(width: 2868, height: 1320, fps: 120, bitrate: 60_000_000)
    }
} catch {
    print("Benchmark failed: \(error)")
    exit(1)
}
