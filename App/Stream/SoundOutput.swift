import AVFoundation

/// Plays the stream's sound. The decoding and buffering are in the C bridge.
@MainActor
final class SoundOutput {
    private let engine = AVAudioEngine()
    private var observers: [NSObjectProtocol] = []

    func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: .mixWithOthers)
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let source = AVAudioSourceNode(format: format) { _, _, frames, output in
            ns_audio_render(output, frames)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        run()

        // Plugging in headphones or taking a call stops the engine.
        let center = NotificationCenter.default
        for name in [Notification.Name.AVAudioEngineConfigurationChange, AVAudioSession.interruptionNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.run() }
            })
        }
    }

    func resume() {
        try? AVAudioSession.sharedInstance().setActive(true)
        run()
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine.stop()
        engine.attachedNodes.filter { $0 is AVAudioSourceNode }.forEach(engine.detach)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func run() {
        guard !engine.isRunning else { return }
        engine.prepare()
        try? engine.start()
    }
}
