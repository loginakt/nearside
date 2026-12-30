import Foundation
import Observation
import os
import Security
import UIKit

/// One streaming session, from tapping a game to leaving it. Survives lost connections.
@MainActor @Observable
final class StreamSession: Identifiable {
    enum State: Equatable {
        case connecting(String)
        case streaming
        case reconnecting(attempt: Int)
        case ended(String?)
    }

    struct Stats: Equatable {
        var mode: StreamMode
        var fps = 0
        var receivedKbps = 0
        var targetKbps = 0
        var roundTripMs: Int?
        var hostMs = 0.0
        var queueMs = 0.0
        var worstQueueMs = 0.0
        var networkQueueMs = 0.0
        var holdMs = 0.0
        var longestGapMs = 0.0
        var decodeMs = 0.0
        var skips = 0
        var totalLost = 0
        var totalFrames = 0
        var soundGaps = 0
        var reconnects = 0
        /// From tapping the game to the first picture.
        var startMs = 0
        /// From losing the connection to the next picture.
        var lastRecoveryMs = 0
    }

    nonisolated let id = UUID()
    let app: HostApp
    let video = VideoRenderer()
    private(set) var state = State.connecting("Finding your PC")
    private(set) var stats: Stats
    /// Set when another picture size would suit the connection better than the one it started with.
    private(set) var betterMode: StreamMode?
    var isKeyboardShown = false
    var isMenuShown = false { didSet { if isMenuShown != oldValue { gamepads.setMenu(open: isMenuShown) } } }
    /// Set by the menu while it is open.
    @ObservationIgnored var onMenuMove: ((MenuNavigator.Move) -> Void)?

    private var host: SavedHost
    private let store: HostStore
    private let network: NetworkWatcher
    private var choices: [StreamMode]
    private let gamepads = Gamepads()
    private let sound = SoundOutput()
    private let reconnect = ReconnectPolicy()

    private var engine: StreamEngine?
    private var connection: HostConnection?
    private var controller: QualityController
    private var controllerNetwork: NetworkWatcher.Kind
    private var mode: StreamMode
    private var work: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var bitrateRequest: Task<Void, Never>?
    /// The newest bitrate the PC hasn't been asked for yet.
    private var wantedKbps: Int?
    /// False once the PC's software turns out not to support changing the bitrate during a stream.
    private var canChangeBitrate = true
    private var ticksInTrouble = 0
    private var lastSkips: [Double] = []
    private var lastSoundGaps = 0
    /// What the stream ran at before the connection got worse, on a PC that can't change the bitrate during a stream.
    private var earlierKbps: Int?
    private var lastClimb = -Double.infinity
    private static let log = Logger(subsystem: "Nearside", category: "session")
    private var lastPackets = (video: UInt32(0), repaired: UInt32(0), bytes: UInt32(0))
    private var clockStart = ContinuousClock.now
    private var lostAt: ContinuousClock.Instant?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var isSuspended = false

    init(host: SavedHost, app: HostApp, store: HostStore, network: NetworkWatcher, screen: UIScreen) {
        self.host = host
        self.app = app
        self.store = store
        self.network = network
        let settings = store.settings
        let size = screen.nativeBounds.size
        let choices = StreamMode.choices(
            screenWidth: Int(size.width), screenHeight: Int(size.height), maxFPS: max(60, screen.maximumFramesPerSecond))
        self.choices = choices

        controllerNetwork = network.kind
        let controller = Self.controller(settings: settings, host: host, network: network)
        self.controller = controller
        let mode = settings.picksQuality ? StreamMode.best(for: controller.target, from: choices) : settings.manualMode ?? choices[0]
        self.mode = mode
        stats = Stats(mode: mode)
        stats.targetKbps = controller.target
        video.evensOutMotion = settings.evensOutMotion
    }

    /// Starts from what last ran well on this kind of connection.
    private static func controller(settings: Settings, host: SavedHost, network: NetworkWatcher) -> QualityController {
        guard settings.picksQuality else {
            return QualityController(start: settings.manualMbps * 1000, ceiling: settings.manualMbps * 1000)
        }
        let usual = host.goodKbps[network.kind.rawValue] ?? (network.kind == .wifi && !network.usesVPN ? 20_000 : 8_000)
        return QualityController(start: usual, ceiling: (network.kind == .mobile ? settings.maxMbpsOnMobile : settings.maxMbps) * 1000)
    }

    /// Moving between Wi-Fi and mobile data changes the limit and what to expect, even when the stream survives the move.
    private func matchNetwork() -> Bool {
        guard store.settings.picksQuality, network.kind != controllerNetwork, network.kind != .other else { return false }
        controllerNetwork = network.kind
        controller = Self.controller(settings: store.settings, host: store.host(host.id) ?? host, network: network)
        return true
    }

    // MARK: Starting and leaving

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        clockStart = .now
        gamepads.onMenuShortcut = { [weak self] in Task { @MainActor in self?.isMenuShown = true } }
        gamepads.onMenuMove = { [weak self] move in Task { @MainActor in self?.onMenuMove?(move) } }
        gamepads.start()
        sound.start()
        video.onFirstFrame = { [weak self] in Task { @MainActor in self?.pictureArrived() } }
        work = Task { await self.connect(attempt: nil) }
    }

    /// Leaves the stream. The game keeps running on the PC unless `quitGame` is set.
    func leave(quitGame: Bool = false, message: String? = nil) {
        guard !isEnded else { return }
        state = .ended(message)
        work?.cancel()
        ticker?.cancel()
        bitrateRequest?.cancel()
        gamepads.stop()
        sound.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        let (engine, connection) = (engine, connection)
        self.engine = nil
        Task {
            await engine?.stop()
            if quitGame { try? await connection?.quitApp() }
        }
    }

    func switchToBetterMode() {
        guard let betterMode else { return }
        isMenuShown = false
        if !canChangeBitrate, let earlierKbps {
            controller = QualityController(start: earlierKbps, ceiling: controller.ceiling)
            lastClimb = now
            self.earlierKbps = nil
        }
        rejoin(in: betterMode)
    }

    /// A picture size can only change by leaving and rejoining, which takes a moment.
    private func rejoin(in mode: StreamMode) {
        betterMode = nil
        self.mode = mode
        dropConnection()
    }

    private var isEnded: Bool { if case .ended = state { true } else { false } }
    private var now: Double { clockStart.duration(to: .now) / .seconds(1) }

    /// Where the time goes when connecting. Says nothing about which PC or where it is.
    private func note(_ step: String) {
        Self.log.notice("\(step, privacy: .public) at \(Int(self.now * 1000), privacy: .public) ms")
    }

    /// The type of an error without its message, which could contain an address.
    private static func kind(of error: Error) -> String { "\((error as NSError).domain) \((error as NSError).code)" }

    // MARK: Connecting

    /// `attempt` is nil the first time, and counts up after a lost connection. `old` is the connection this one replaces.
    private func connect(attempt: Int?, replacing old: StreamEngine? = nil) async {
        do {
            // Closing politely can take two seconds when nobody answers, so look for the PC meanwhile.
            async let closed: Void? = old?.stop()
            let identity = try await ClientIdentity.load()
            let patience = attempt == nil ? 3 : reconnect.giveUpAfter - secondsLost
            let found = try await HostFinder.reach(host, identity: identity, network: network, patience: patience)
            note("found the PC")
            _ = await closed
            note("old connection closed")
            guard found.info.isPaired else { throw HostConnection.Problem.notPaired }
            remember(found)

            let running = found.info.runningAppID
            if let running, running != app.id, attempt == nil {
                try await found.connection.quitApp()
            }
            if attempt != nil, running == nil {
                return leave(message: "The game closed on your PC while the phone was disconnected.")
            }
            if attempt == nil { state = .connecting("Starting \(app.title)") }

            _ = matchNetwork()
            // Reconnecting anyway, so this is the moment to stop asking for more picture than the connection carries.
            if attempt != nil, store.settings.picksQuality, let lighter = lighterMode { mode = lighter }
            let settings = store.settings
            let hdr = settings.hdr && app.supportsHDR && UIScreen.main.potentialEDRHeadroom > 1
            var key = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, key.count, &key) == errSecSuccess else {
                throw HostConnection.Problem.unexpectedReply
            }
            let launch = LaunchRequest(
                appID: app.id, mode: mode, hdr: hdr, playSoundOnPC: settings.playSoundOnPC, sessionKey: key,
                sessionKeyID: Int32.random(in: 0...Int32.max), controllerMask: Gamepads.connectedMask,
                surroundInfo: Int(ns_stereo_info))
            let sessionURL = try await found.connection.open(launch, resume: running == app.id)
            note("game is open")
            try Task.checkCancellation()

            if attempt == nil { state = .connecting("Waiting for the picture") }
            let engine = StreamEngine(video: video) { [weak self] event in
                if case .ended(let code) = event {
                    Task { @MainActor in self?.connectionEnded(code: code) }
                } else {
                    self?.gamepads.handle(event)
                }
            }
            self.engine = engine
            try await engine.start(StreamEngine.Setup(
                address: found.connection.address.host, info: found.info, sessionURL: sessionURL, mode: mode,
                kbps: controller.target, hdr: hdr, allowsHEVC: true, sessionKey: launch.sessionKey,
                sessionKeyID: launch.sessionKeyID, isRemote: network.usesVPN || network.kind != .wifi))
            try Task.checkCancellation()
            state = .streaming
            note("connected at \(mode.description), \(controller.target) kbps")
            gamepads.introduceAll()
            stats.mode = mode
            stats.targetKbps = controller.target
            startTicking()
            // Also finds out whether this PC can change it, while the connection is still good.
            if store.settings.picksQuality, canChangeBitrate { apply(controller.target) }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            note("couldn't connect (\(Self.kind(of: error)))")
            await engine?.stop()
            engine = nil
            if let attempt, !(error is HostConnection.Problem), !reconnect.shouldGiveUp(elapsed: secondsLost) {
                await retry(after: attempt)
            } else {
                leave(message: error.localizedDescription)
            }
        }
    }

    private func retry(after attempt: Int) async {
        let next = attempt + 1
        state = .reconnecting(attempt: next)
        try? await Task.sleep(for: .seconds(reconnect.wait(beforeAttempt: next)))
        guard !Task.isCancelled else { return }
        await connect(attempt: next)
    }

    private func remember(_ found: HostFinder.Found) {
        connection = found.connection
        host.addresses.removeAll { $0 == found.connection.address }
        host.addresses.insert(found.connection.address, at: 0)
        host.httpsPort = found.info.httpsPort
        store.change(host.id) {
            $0.addresses = host.addresses
            $0.httpsPort = host.httpsPort
            $0.name = found.info.name
        }
    }

    private func pictureArrived() {
        note("picture")
        if let lostAt {
            stats.lastRecoveryMs = Int(lostAt.duration(to: .now) / .milliseconds(1))
            self.lostAt = nil
        } else if stats.startMs == 0 {
            stats.startMs = Int(clockStart.duration(to: .now) / .milliseconds(1))
        }
    }

    // MARK: Losing and regaining the connection

    private var secondsLost: Double { lostAt.map { $0.duration(to: .now) / .seconds(1) } ?? 0 }

    private func connectionEnded(code: Int32) {
        guard state == .streaming else { return }
        switch code {
        case ML_ERROR_GRACEFUL_TERMINATION:
            leave(message: nil)
        case ML_ERROR_PROTECTED_CONTENT:
            leave(message: "Something on the PC's screen is copy-protected and can't be streamed.")
        case ML_ERROR_UNEXPECTED_EARLY_TERMINATION, ML_ERROR_FRAME_CONVERSION:
            leave(message: "The PC couldn't capture its screen. Restarting its streaming software usually fixes this.")
        default:
            dropConnection()
        }
    }

    private func dropConnection() {
        guard state == .streaming else { return }
        note("dropped the connection")
        state = .reconnecting(attempt: 0)
        lostAt = .now
        stats.reconnects += 1
        ticker?.cancel()
        bitrateRequest?.cancel()
        wantedKbps = nil
        let old = engine
        engine = nil
        work = Task { await self.connect(attempt: 0, replacing: old) }
    }

    func enteredBackground() {
        guard !isEnded else { return }
        gamepads.releaseAll()
        // A quick look at another app shouldn't end the stream. iOS allows roughly this long.
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated { self?.suspend() }
        }
        Task {
            try? await Task.sleep(for: .seconds(20))
            if self.backgroundTask != .invalid { self.suspend() }
        }
    }

    func enteredForeground() {
        endBackgroundTask()
        guard !isEnded else { return }
        sound.resume()
        if isSuspended {
            isSuspended = false
            lostAt = .now
            state = .reconnecting(attempt: 0)
            work = Task { await self.connect(attempt: 0) }
        } else if state == .streaming {
            video.restartPicture()
        }
    }

    private func suspend() {
        guard !isEnded, !isSuspended else { return endBackgroundTask() }
        isSuspended = true
        work?.cancel()
        ticker?.cancel()
        let old = engine
        engine = nil
        Task {
            await old?.stop()
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Once a second

    private static let ticksPerSecond = 5

    private func startTicking() {
        ticker?.cancel()
        _ = video.takeCounters()
        lastPackets = (0, 0, 0)
        ticker = Task {
            var silence = SilenceDetector()
            var clearSeconds = 0
            var tick = 0
            var second = VideoRenderer.Counters()
            var bytes = 0
            let network = self.network.changes
            while !Task.isCancelled {
                let slept = self.now
                try? await Task.sleep(for: .seconds(1 / Double(Self.ticksPerSecond)))
                guard !Task.isCancelled, self.state == .streaming else { return }
                if self.now - slept > 1 { self.note("the app stood still for \(Int((self.now - slept) * 1000)) ms") }
                // Having just changed networks is good reason to suspect the worst sooner.
                silence.limit = self.network.changes == network ? 3 : 1
                if silence.isSilent(totalBytes: Self.totalBytes(), now: self.now) { return self.dropConnection() }

                let counters = video.takeCounters()
                bytes += self.adjustQuality(counters)
                second.add(counters)
                tick += 1
                guard tick % Self.ticksPerSecond == 0 else { continue }
                self.show(second, bytes: bytes)
                clearSeconds = second.lost == 0 && second.received > 0 && second.networkQueueMs < 25 ? clearSeconds + 1 : 0
                // Not the last value, which may be from walking out of range.
                if clearSeconds % 10 == 9, self.store.settings.picksQuality { self.rememberQuality() }
                if tick % (60 * Self.ticksPerSecond) == 0 { gamepads.sendBatteries() }
                if second.skips > 0, self.lightenLoad() { return }
                self.offerBetterMode(clearSeconds: clearSeconds)
                (second, bytes) = (VideoRenderer.Counters(), 0)
            }
        }
    }

    private static func totalBytes() -> UInt64 {
        var picture = RTP_VIDEO_STATS(), audio = RTP_AUDIO_STATS()
        LiGetRTPVideoStats(&picture)
        LiGetRTPAudioStats(&audio)
        return UInt64(picture.byteCountReceived) + UInt64(audio.byteCountReceived)
    }

    /// Returns the bytes of picture that arrived since the last call.
    private func adjustQuality(_ counters: VideoRenderer.Counters) -> Int {
        var picture = RTP_VIDEO_STATS()
        LiGetRTPVideoStats(&picture)
        let bytes = Int(picture.byteCountReceived &- lastPackets.bytes)
        let sample = LinkSample(
            receivedKbps: Double(bytes * Self.ticksPerSecond) * 8 / 1000,
            framesReceived: counters.received, framesLost: counters.lost,
            packetsReceived: Int(picture.packetCountVideo &- lastPackets.video),
            packetsRepaired: Int(picture.packetCountFecRecovered &- lastPackets.repaired), queuedMs: counters.networkQueueMs)
        lastPackets = (picture.packetCountVideo, picture.packetCountFecRecovered, picture.byteCountReceived)
        guard store.settings.picksQuality else { return bytes }
        let hasMoved = matchNetwork()
        if canChangeBitrate {
            if let target = controller.update(sample, now: now) ?? (hasMoved ? controller.target : nil) { apply(target) }
        } else if hasMoved, controller.target < stats.targetKbps {
            rejoin(in: StreamMode.best(for: controller.target, from: choices))
        } else {
            // Rejoining is the only way down, so be sure first.
            ticksInTrouble = sample.isStruggling ? ticksInTrouble + 1 : max(0, ticksInTrouble - 1)
            let before = controller.target
            // Rejoining empties the queue, so there is no need to go extra low for that.
            var emptied = sample
            emptied.queuedMs = min(sample.queuedMs, 50)
            if ticksInTrouble >= 3 * Self.ticksPerSecond, let target = controller.update(emptied, now: now) {
                ticksInTrouble = 0
                // Going back up brought the trouble back, so aim for something in between next time.
                earlierKbps = now - lastClimb < 60 ? (before + target) / 2 : before
                rejoin(in: StreamMode.best(for: target, from: choices))
            }
        }
        return bytes
    }

    private func show(_ counters: VideoRenderer.Counters, bytes: Int) {
        var roundTrip: UInt32 = 0, variance: UInt32 = 0
        var next = stats
        next.roundTripMs = LiGetEstimatedRttInfo(&roundTrip, &variance) ? Int(roundTrip) : nil
        next.fps = counters.received
        next.receivedKbps = bytes * 8 / 1000
        next.hostMs = counters.hostMs
        next.queueMs = counters.queueMs
        next.worstQueueMs = counters.worstQueueMs
        next.networkQueueMs = counters.networkQueueMs
        next.holdMs = counters.holdMs
        next.longestGapMs = counters.longestGapMs
        next.decodeMs = counters.decodeMs
        next.skips += counters.skips
        next.totalLost += counters.lost
        next.totalFrames += counters.received
        // Counts from zero again after every reconnect.
        let gaps = Int(ns_audio_get_stats().gaps)
        next.soundGaps += gaps >= lastSoundGaps ? gaps - lastSoundGaps : gaps
        lastSoundGaps = gaps
        stats = next
    }

    private func apply(_ kbps: Int) {
        wantedKbps = kbps
        // One request at a time. On a full connection each takes a while, and cancelling it to send a newer value
        // would mean that none ever arrives.
        guard bitrateRequest == nil else { return }
        bitrateRequest = Task {
            defer { bitrateRequest = nil }
            var refusals = 0
            while !Task.isCancelled, let next = wantedKbps {
                wantedKbps = nil
                do {
                    try await connection?.setBitrate(next)
                    stats.targetKbps = next
                    refusals = 0
                } catch HostReply.Problem.refused(code: 400, _) {
                    note("the PC turned down \(next) kbps")
                } catch let error where error is HostReply.Problem || error is HostConnection.Problem {
                    // The PC answered, so this isn't the connection. Vibepollo also says no when it hasn't quite
                    // started the stream yet, so ask again before believing it.
                    refusals += 1
                    guard refusals >= 3 else {
                        if wantedKbps == nil { wantedKbps = next }
                        try? await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                    note("this PC can't change the bitrate during a stream")
                    canChangeBitrate = false
                    wantedKbps = nil
                    controller = QualityController(start: stats.targetKbps, ceiling: controller.ceiling)
                } catch {
                    guard !Task.isCancelled else { return }
                    note("a bitrate request got lost (\(Self.kind(of: error)))")
                    if wantedKbps == nil { wantedKbps = next }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
    }

    private func rememberQuality() {
        let kbps = controller.target
        guard kbps >= 2_000, store.host(host.id)?.goodKbps[controllerNetwork.rawValue] != kbps else { return }
        store.change(host.id) { $0.goodKbps[controllerNetwork.rawValue] = kbps }
    }

    /// A phone that keeps falling behind, usually because it is hot, needs fewer pixels whatever the connection can carry.
    private func lightenLoad() -> Bool {
        lastSkips = lastSkips.filter { now - $0 < 20 } + [now]
        let pixels = mode.width * mode.height * mode.fps
        let lighter = choices.filter { $0.width * $0.height * $0.fps * 5 <= pixels * 4 }
        guard store.settings.picksQuality, lastSkips.count >= 3, !lighter.isEmpty else { return false }
        note("this phone can't keep up with \(mode.description)")
        lastSkips = []
        choices = lighter
        rejoin(in: StreamMode.best(for: controller.target, from: choices))
        return true
    }

    /// Set when the connection carries far less than the current picture needs.
    private var lighterMode: StreamMode? {
        let best = StreamMode.best(for: controller.target, from: choices)
        return best.comfortableKbps < mode.comfortableKbps / 3 ? best : nil
    }

    private func offerBetterMode(clearSeconds: Int) {
        guard store.settings.picksQuality else { return }
        let goal = canChangeBitrate ? controller.target : max(earlierKbps ?? 0, controller.target)
        let best = StreamMode.best(for: goal, from: choices)
        // Worth a short interruption only for a clear improvement.
        let isSharper = clearSeconds >= 10 && (best.comfortableKbps > mode.comfortableKbps * 3 / 2 || goal > controller.target * 3 / 2)
        betterMode = isSharper ? best : lighterMode
    }
}
