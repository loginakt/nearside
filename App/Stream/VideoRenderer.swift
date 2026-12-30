import AVFoundation
import os
import UIKit

/// Takes compressed frames from the connection, decodes them, and shows them in the system's video layer.
///
/// This runs on its own thread, so frames never wait for the screen's next refresh or for the app's
/// interface before decoding starts. The system layer is composited directly, which is the shortest path
/// to the screen that iOS offers.
final class VideoRenderer: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()

    /// Called on the video thread when the first picture of a stream has been handed over.
    var onFirstFrame: (@Sendable () -> Void)?
    /// When off, every frame is shown the moment it arrives.
    var evensOutMotion = true

    struct Counters {
        var received = 0
        var lost = 0
        /// How long frames are waiting somewhere in the network.
        var networkQueueMs = 0.0
        var holdMs = 0.0
        /// Time the PC spent capturing and compressing, averaged.
        var hostMs = 0.0
        /// From a frame's last packet arriving to it being handed to the decoder, averaged and worst.
        var queueMs = 0.0
        var worstQueueMs = 0.0
        /// Time the phone spent decompressing a frame, averaged.
        var decodeMs = 0.0
        /// Times the phone fell behind and skipped ahead.
        var skips = 0
        /// The longest wait between two frames.
        var longestGapMs = 0.0

        mutating func add(_ other: Counters) {
            let total = Double(max(received + other.received, 1))
            queueMs = (queueMs * Double(received) + other.queueMs * Double(other.received)) / total
            if other.received > 0 { (hostMs, holdMs, decodeMs) = (other.hostMs, other.holdMs, other.decodeMs) }
            skips += other.skips
            received += other.received
            lost += other.lost
            networkQueueMs = max(networkQueueMs, other.networkQueueMs)
            worstQueueMs = max(worstQueueMs, other.worstQueueMs)
            longestGapMs = max(longestGapMs, other.longestGapMs)
        }
    }

    private static let log = Logger(subsystem: "Nearside", category: "video")
    /// Being further behind than this is worse than the short stutter of skipping ahead.
    private static let mostDelay = 0.25
    private let output: AVSampleBufferVideoRenderer
    private let decoder = PictureDecoder()
    private var format: Int32 = 0
    private var description: CMVideoFormatDescription?
    private var parameterSets: [Data] = []

    private let lock = NSLock()
    private var counters = Counters()
    private var queueMeter = QueueMeter()
    private var hostTotal = 0.0, hostCount = 0, queueTotal = 0.0, decodeTotal = 0.0, decodeCount = 0
    private var lastFrameNumber: Int32?
    private var lastArrival: Double?
    private var isRunning = false
    private var finished = DispatchSemaphore(value: 0)
    private var needsKeyFrame = false

    /// Guards what the decoder's thread uses to show pictures.
    private let showing = NSLock()
    private var clock = PlayoutClock()
    private var pictureFormat: CMVideoFormatDescription?
    private var isFirst = true

    init() {
        output = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.preventsDisplaySleepDuringVideoPlayback = true

        // Frames carry times on the phone's own clock.
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            layer.controlTimebase = timebase
        }
    }

    // MARK: Called by the connection library

    func setup(format: Int32) -> Int32 {
        self.format = format
        description = nil
        parameterSets = []
        lastFrameNumber = nil
        lastArrival = nil
        // The PC's clock starts again with every connection.
        lock.withLock { queueMeter = QueueMeter() }
        showing.withLock { (clock, isFirst) = (PlayoutClock(), true) }
        return 0
    }

    func start() {
        lock.withLock { isRunning = true }
        finished = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            run()
            finished.signal()
        }
        thread.name = "Nearside video"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.withLock { isRunning = false }
        LiWakeWaitForVideoFrame()
        finished.wait()
        decoder.stop()
    }

    /// Returns what happened since the last call.
    func takeCounters() -> Counters {
        lock.withLock {
            var result = counters
            result.hostMs = hostCount > 0 ? hostTotal / Double(hostCount) : 0
            result.networkQueueMs = queueMeter.take(now: CACurrentMediaTime())
            result.queueMs = counters.received > 0 ? queueTotal / Double(counters.received) : 0
            result.decodeMs = decodeCount > 0 ? decodeTotal / Double(decodeCount) : 0
            counters = Counters()
            (hostTotal, hostCount, queueTotal, decodeTotal, decodeCount) = (0, 0, 0, 0, 0)
            return result
        }
    }

    /// Needed after the app returns from the background, where iOS takes the decoder away.
    func restartPicture() {
        lock.withLock { needsKeyFrame = true }
        LiRequestIdrFrame()
    }

    // MARK: The video thread

    private func run() {
        while lock.withLock({ isRunning }) {
            var handle: VIDEO_FRAME_HANDLE?
            var unit: PDECODE_UNIT?
            guard LiWaitForNextVideoFrame(&handle, &unit), let unit else { continue }
            autoreleasepool {
                let arrived = CACurrentMediaTime() - Double(LiGetMicroseconds() - unit.pointee.enqueueTimeUs) / 1_000_000
                let captured = Double(unit.pointee.presentationTimeUs) / 1_000_000
                count(unit.pointee, arrived: arrived)
                let accepted = decode(unit, captured: captured, arrived: arrived)
                LiCompleteVideoFrame(handle, accepted ? DR_OK : DR_NEED_IDR)
            }
        }
    }

    private func count(_ unit: DECODE_UNIT, arrived: Double) {
        let queued = Double(LiGetMicroseconds() - unit.enqueueTimeUs) / 1000
        lock.withLock {
            counters.received += 1
            // The first packet, because the rest of a big frame takes longer for reasons other than a queue.
            let firstPacket = arrived - Double(unit.enqueueTimeUs - unit.receiveTimeUs) / 1_000_000
            queueMeter.add(captured: Double(unit.presentationTimeUs) / 1_000_000, arrived: firstPacket)
            if let last = lastFrameNumber, unit.frameNumber > last + 1 { counters.lost += Int(unit.frameNumber - last - 1) }
            if let last = lastArrival { counters.longestGapMs = max(counters.longestGapMs, (arrived - last) * 1000) }
            queueTotal += queued
            counters.worstQueueMs = max(counters.worstQueueMs, queued)
            if unit.frameHostProcessingLatency > 0 {
                hostTotal += Double(unit.frameHostProcessingLatency) / 10
                hostCount += 1
            }
        }
        lastFrameNumber = unit.frameNumber
        lastArrival = arrived
    }

    /// Returns false when the stream has to start again from a complete picture.
    func decode(_ unit: PDECODE_UNIT, captured: Double, arrived: Double) -> Bool {
        let isKeyFrame = unit.pointee.frameType == FRAME_TYPE_IDR
        let now = CACurrentMediaTime()
        let delay = max(now - arrived, decoder.delay(now: now))
        if delay > Self.mostDelay, description != nil {
            Self.log.notice("Skipping ahead, \(Int(delay * 1000), privacy: .public) ms behind")
            lock.withLock { (needsKeyFrame, counters.skips) = (true, counters.skips + 1) }
        }
        if lock.withLock({ needsKeyFrame }) {
            decoder.stop()
            description = nil
            guard isKeyFrame else { return false }
            lock.withLock { needsKeyFrame = false }
        }

        var sets: [Data] = []
        var picture = Data()
        picture.reserveCapacity(Int(unit.pointee.fullLength))
        var entry: PLENTRY? = unit.pointee.bufferList
        while let current = entry?.pointee {
            let bytes = UnsafeRawBufferPointer(start: current.data, count: Int(current.length))
            if current.bufferType == BUFFER_TYPE_PICDATA {
                picture.append(contentsOf: bytes)
            } else {
                sets.append(AnnexB.body(of: Data(bytes)))
            }
            entry = current.next
        }

        if isKeyFrame, !sets.isEmpty, sets != parameterSets || description == nil {
            description = Self.makeDescription(sets, isHEVC: format & VIDEO_FORMAT_MASK_H265 != 0)
            parameterSets = sets
            if let made = description, !decoder.start(made) { description = nil }
            Self.log.notice("New picture format, understood: \(self.description != nil, privacy: .public), pieces: \(sets.map(\.count), privacy: .public)")
        }
        guard let description, let sample = Self.makeSample(picture, description: description) else {
            Self.log.error("Frame refused. Complete picture: \(isKeyFrame, privacy: .public)")
            return false
        }
        return decoder.decode(sample) { [weak self] outcome, seconds in
            guard let self else { return }
            switch outcome {
            case .picture(let image):
                self.lock.withLock { (self.decodeTotal, self.decodeCount) = (self.decodeTotal + seconds * 1000, self.decodeCount + 1) }
                self.show(image, captured: captured)
            case .nothing: break
            case .failed(let status):
                Self.log.error("Frame couldn't be decoded, error \(status, privacy: .public)")
                self.lock.withLock { self.needsKeyFrame = true }
            }
        }
    }

    // MARK: The decoder's thread

    private func show(_ image: CVImageBuffer, captured: Double) {
        showing.lock()
        defer { showing.unlock() }
        // Decoding takes a little longer for some frames than others, so the clock evens that out as well.
        let due = evensOutMotion ? clock.showTime(captured: captured, arrived: CACurrentMediaTime()) : nil
        lock.withLock { counters.holdMs = evensOutMotion ? clock.hold * 1000 : 0 }

        if pictureFormat.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) ?? true {
            pictureFormat = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &pictureFormat)
        }
        let time = CMTime(seconds: due ?? CACurrentMediaTime(), preferredTimescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        guard let pictureFormat, CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: pictureFormat, sampleTiming: &timing, sampleBufferOut: &made) == noErr,
            let sample = made else { return }
        if due == nil, let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                attachments, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        if output.status == .failed || output.requiresFlushToResumeDecoding { output.flush() }
        output.enqueue(sample)
        if isFirst {
            isFirst = false
            onFirstFrame?()
        }
    }

    // MARK: Tools

    private static func makeDescription(_ sets: [Data], isHEVC: Bool) -> CMVideoFormatDescription? {
        var result: CMVideoFormatDescription?
        let sizes = sets.map(\.count)
        let memory = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: max(set.count, 1))
            set.copyBytes(to: copy, count: set.count)
            return copy
        }
        defer { memory.forEach { $0.deallocate() } }
        let pointers = memory.map { UnsafePointer($0) }
        if isHEVC {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &result)
        } else {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &result)
        }
        return result
    }

    private static func makeSample(_ picture: Data, description: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard let bytes = picture.withUnsafeBytes({ AnnexB.lengthPrefixed($0.bindMemory(to: UInt8.self)) }) else { return nil }
        var block: CMBlockBuffer?
        // The block buffer takes ownership and frees the memory when the decoder is done with it.
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: bytes.baseAddress, blockLength: bytes.count, blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr,
            let block else {
            free(bytes.baseAddress)
            return nil
        }

        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
