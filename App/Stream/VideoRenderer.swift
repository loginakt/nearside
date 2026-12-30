import AVFoundation
import os
import UIKit

/// Takes compressed frames from the connection and hands them to the system's video layer.
///
/// This runs on its own thread, so frames never wait for the screen's next refresh or for the app's
/// interface before decoding starts. The system layer decodes in hardware and is composited directly,
/// which is the shortest path to the screen that iOS offers.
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
        /// The longest wait between two frames.
        var longestGapMs = 0.0

        mutating func add(_ other: Counters) {
            let total = Double(max(received + other.received, 1))
            queueMs = (queueMs * Double(received) + other.queueMs * Double(other.received)) / total
            if other.received > 0 { (hostMs, holdMs) = (other.hostMs, other.holdMs) }
            received += other.received
            lost += other.lost
            networkQueueMs = max(networkQueueMs, other.networkQueueMs)
            worstQueueMs = max(worstQueueMs, other.worstQueueMs)
            longestGapMs = max(longestGapMs, other.longestGapMs)
        }
    }

    private static let log = Logger(subsystem: "Nearside", category: "video")
    private let output: AVSampleBufferVideoRenderer
    private var format: Int32 = 0
    private var description: CMVideoFormatDescription?
    private var parameterSets: [Data] = []

    private let lock = NSLock()
    private var counters = Counters()
    private var queueMeter = QueueMeter()
    private var hostTotal = 0.0, hostCount = 0, queueTotal = 0.0
    private var lastFrameNumber: Int32?
    private var lastArrival: Double?
    private var isRunning = false
    private var finished = DispatchSemaphore(value: 0)
    private var needsKeyFrame = false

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
    }

    /// Returns what happened since the last call.
    func takeCounters() -> Counters {
        lock.withLock {
            var result = counters
            result.hostMs = hostCount > 0 ? hostTotal / Double(hostCount) : 0
            result.networkQueueMs = queueMeter.take(now: CACurrentMediaTime())
            result.queueMs = counters.received > 0 ? queueTotal / Double(counters.received) : 0
            counters = Counters()
            (hostTotal, hostCount, queueTotal) = (0, 0, 0)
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
        var clock = PlayoutClock()
        var isFirst = true
        while lock.withLock({ isRunning }) {
            var handle: VIDEO_FRAME_HANDLE?
            var unit: PDECODE_UNIT?
            guard LiWaitForNextVideoFrame(&handle, &unit), let unit else { continue }
            autoreleasepool {
                let arrived = CACurrentMediaTime() - Double(LiGetMicroseconds() - unit.pointee.enqueueTimeUs) / 1_000_000
                let captured = Double(unit.pointee.presentationTimeUs) / 1_000_000
                let due = evensOutMotion ? clock.showTime(captured: captured, arrived: arrived) : nil
                count(unit.pointee, arrived: arrived, clock: clock)
                let shown = show(unit, at: due)
                LiCompleteVideoFrame(handle, shown ? DR_OK : DR_NEED_IDR)
                if shown, isFirst {
                    isFirst = false
                    onFirstFrame?()
                }
            }
        }
    }

    private func count(_ unit: DECODE_UNIT, arrived: Double, clock: PlayoutClock) {
        let queued = Double(LiGetMicroseconds() - unit.enqueueTimeUs) / 1000
        lock.withLock {
            counters.received += 1
            // The first packet, because the rest of a big frame takes longer for reasons other than a queue.
            let firstPacket = arrived - Double(unit.enqueueTimeUs - unit.receiveTimeUs) / 1_000_000
            queueMeter.add(captured: Double(unit.presentationTimeUs) / 1_000_000, arrived: firstPacket)
            if let last = lastFrameNumber, unit.frameNumber > last + 1 { counters.lost += Int(unit.frameNumber - last - 1) }
            if let last = lastArrival { counters.longestGapMs = max(counters.longestGapMs, (arrived - last) * 1000) }
            counters.holdMs = evensOutMotion ? clock.hold * 1000 : 0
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

    /// Returns false when the decoder has to start again from a complete picture.
    func show(_ unit: PDECODE_UNIT, at due: Double?) -> Bool {
        let isKeyFrame = unit.pointee.frameType == FRAME_TYPE_IDR
        if output.status == .failed || output.requiresFlushToResumeDecoding {
            let reason = output.error.map { String(describing: $0 as NSError) } ?? "paused by the system"
            Self.log.error("Decoder restarted: \(reason, privacy: .public)")
            output.flush()
            description = nil
        }
        if lock.withLock({ needsKeyFrame }) {
            guard isKeyFrame else { return false }
            output.flush()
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
            Self.log.notice("New picture format, understood: \(self.description != nil, privacy: .public), pieces: \(sets.map(\.count), privacy: .public)")
        }
        guard let description, let sample = Self.makeSample(picture, description: description, due: due) else {
            Self.log.error("Frame refused. Complete picture: \(isKeyFrame, privacy: .public)")
            return false
        }
        output.enqueue(sample)
        return true
    }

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

    private static func makeSample(_ picture: Data, description: CMVideoFormatDescription, due: Double?) -> CMSampleBuffer? {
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

        let time = CMTime(seconds: due ?? CACurrentMediaTime(), preferredTimescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample else { return nil }

        if due == nil, let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(list) > 0 {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                attachments, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
