import Foundation
import os

/// Runs the connection library, which allows one connection at a time and reports through C functions.
final class StreamEngine: @unchecked Sendable {
    struct Setup: Sendable {
        var address: String
        var info: HostInfo
        var sessionURL: String?
        var mode: StreamMode
        var kbps: Int
        var hdr: Bool
        var allowsHEVC: Bool
        var sessionKey: [UInt8]
        var sessionKeyID: Int32
        /// True for VPNs and the internet, where large packets may be split or dropped.
        var isRemote: Bool
    }

    enum Event: Sendable {
        case ended(code: Int32)
        case rumble(controller: UInt16, low: UInt16, high: UInt16)
        case triggerRumble(controller: UInt16, left: UInt16, right: UInt16)
        case motionWanted(controller: UInt16, type: UInt8, hertz: UInt16)
        case light(controller: UInt16, red: UInt8, green: UInt8, blue: UInt8)
    }

    struct StartFailure: LocalizedError {
        let stage: String
        let code: Int32
        var errorDescription: String? { "The stream couldn't start (\(stage), error \(code))." }
    }

    let video: VideoRenderer
    private let onEvent: @Sendable (Event) -> Void

    /// Starting and stopping both block, and must never overlap, even between two engines.
    private static let queue = DispatchQueue(label: "nearside.connection", qos: .userInteractive)
    private static let current = OSAllocatedUnfairLock<StreamEngine?>(uncheckedState: nil)
    private static let log = Logger(subsystem: "Nearside", category: "connection")
    private let failure = OSAllocatedUnfairLock<StartFailure?>(initialState: nil)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(video: VideoRenderer, onEvent: @escaping @Sendable (Event) -> Void) {
        self.video = video
        self.onEvent = onEvent
    }

    func start(_ setup: Setup) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.queue.async { [self] in
                    continuation.resume(with: Result { try begin(setup) })
                }
            }
        } onCancel: {
            interrupt()
        }
    }

    func stop() async {
        interrupt()
        await withCheckedContinuation { continuation in
            Self.queue.async { [self] in
                if Self.isCurrent(self) {
                    LiStopConnection()
                    Self.current.withLockUnchecked { $0 = nil }
                }
                continuation.resume()
            }
        }
    }

    /// Makes a start that is still in progress give up. Safe from any thread.
    private func interrupt() {
        cancelled.withLock { $0 = true }
        if Self.isCurrent(self) { LiInterruptConnection() }
    }

    private static func isCurrent(_ engine: StreamEngine) -> Bool {
        current.withLockUnchecked { $0 === engine }
    }

    private static func send(_ event: Event) {
        current.withLockUnchecked { $0 }?.onEvent(event)
    }

    private func begin(_ setup: Setup) throws {
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        Self.current.withLockUnchecked { $0 = self }
        ns_set_log_handler { message in
            guard let message else { return }
            // Messages can contain addresses, so the system hides them unless a debugger is attached.
            let text = String(cString: message).trimmingCharacters(in: .newlines)
            StreamEngine.log.debug("\(text, privacy: .private)")
        }

        var config = STREAM_CONFIGURATION()
        LiInitializeStreamConfiguration(&config)
        config.width = Int32(setup.mode.width)
        config.height = Int32(setup.mode.height)
        config.fps = Int32(setup.mode.fps)
        config.bitrate = Int32(setup.kbps)
        config.packetSize = setup.isRemote ? 1024 : 1392
        config.streamingRemotely = setup.isRemote ? STREAM_CFG_REMOTE : STREAM_CFG_AUTO
        config.audioConfiguration = ns_stereo
        config.supportedVideoFormats = VIDEO_FORMAT_H264
        if setup.allowsHEVC { config.supportedVideoFormats |= VIDEO_FORMAT_H265 }
        if setup.hdr { config.supportedVideoFormats |= VIDEO_FORMAT_H265_MAIN10 }
        config.clientRefreshRateX100 = Int32(setup.mode.fps * 100)
        config.colorSpace = setup.hdr ? COLORSPACE_REC_2020 : COLORSPACE_REC_709
        config.colorRange = COLOR_RANGE_LIMITED
        config.encryptionFlags = Int32(bitPattern: UInt32(ENCFLG_ALL))
        ns_set_session_key(&config, setup.sessionKey, setup.sessionKeyID)

        var connection = Self.connectionCallbacks()
        var picture = Self.videoCallbacks()
        var sound = Self.soundCallbacks()

        let result = Self.withStrings(setup.address, setup.info.appVersion, setup.info.gfeVersion, setup.sessionURL) {
            address, version, gfe, url in
            var server = SERVER_INFORMATION()
            LiInitializeServerInformation(&server)
            server.address = address
            server.serverInfoAppVersion = version
            server.serverInfoGfeVersion = gfe
            server.rtspSessionUrl = url
            server.serverCodecModeSupport = setup.info.codecSupport
            return LiStartConnection(&server, &config, &connection, &picture, &sound, nil, 0, nil, 0)
        }

        if result != 0 {
            Self.current.withLockUnchecked { $0 = nil }
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            throw failure.withLock { $0 } ?? StartFailure(stage: "connecting", code: result)
        }
    }

    private static func withStrings<T>(_ a: String, _ b: String, _ c: String?, _ d: String?,
                                       _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> T) -> T {
        let copies = [strdup(a), strdup(b), c.flatMap { strdup($0) }, d.flatMap { strdup($0) }]
        defer { copies.forEach { free($0) } }
        return body(copies[0]!, copies[1]!, copies[2].map { UnsafePointer($0) }, copies[3].map { UnsafePointer($0) })
    }

    // MARK: Callbacks. These arrive on the library's threads.

    private static func connectionCallbacks() -> CONNECTION_LISTENER_CALLBACKS {
        var callbacks = CONNECTION_LISTENER_CALLBACKS()
        LiInitializeConnectionCallbacks(&callbacks)
        callbacks.stageFailed = { stage, code in
            let name = String(cString: LiGetStageName(stage))
            StreamEngine.current.withLockUnchecked { $0 }?.failure.withLock { $0 = StartFailure(stage: name, code: code) }
        }
        callbacks.connectionTerminated = { StreamEngine.send(.ended(code: $0)) }
        callbacks.rumble = { StreamEngine.send(.rumble(controller: $0, low: $1, high: $2)) }
        callbacks.rumbleTriggers = { StreamEngine.send(.triggerRumble(controller: $0, left: $1, right: $2)) }
        callbacks.setMotionEventState = { StreamEngine.send(.motionWanted(controller: $0, type: $1, hertz: $2)) }
        callbacks.setControllerLED = { StreamEngine.send(.light(controller: $0, red: $1, green: $2, blue: $3)) }
        return callbacks
    }

    private static func videoCallbacks() -> DECODER_RENDERER_CALLBACKS {
        var callbacks = DECODER_RENDERER_CALLBACKS()
        LiInitializeVideoCallbacks(&callbacks)
        callbacks.setup = { format, _, _, _, _, _ in
            StreamEngine.current.withLockUnchecked { $0 }?.video.setup(format: format) ?? -1
        }
        callbacks.start = { StreamEngine.current.withLockUnchecked { $0 }?.video.start() }
        callbacks.stop = { StreamEngine.current.withLockUnchecked { $0 }?.video.stop() }
        callbacks.capabilities = CAPABILITY_PULL_RENDERER | CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC
        return callbacks
    }

    private static func soundCallbacks() -> AUDIO_RENDERER_CALLBACKS {
        var callbacks = AUDIO_RENDERER_CALLBACKS()
        LiInitializeAudioCallbacks(&callbacks)
        callbacks.`init` = ns_audio_open
        callbacks.cleanup = ns_audio_close
        callbacks.decodeAndPlaySample = ns_audio_decode
        callbacks.capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION | CAPABILITY_DIRECT_SUBMIT
        return callbacks
    }
}
