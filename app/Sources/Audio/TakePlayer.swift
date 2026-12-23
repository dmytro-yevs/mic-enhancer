import AVFoundation

/// Plays the two signals of a mic test take in sync on the current default output
/// (AVAudioEngine, no device is changed). Both players always run together; the A/B switch only
/// flips their volumes, so switching keeps the exact position. The engine runs only while playing.
@MainActor
final class TakePlayer {
    private let engine = AVAudioEngine()
    private let players = [AVAudioPlayerNode(), AVAudioPlayerNode()]
    private let format = AVAudioFormat(standardFormatWithSampleRate: AudioPipeline.engineRate, channels: 1)!
    private var signals: [[Float]] = [[], []]
    private var startFrame = 0
    private var generation = 0
    private var connected = false
    private var active = false
    private var configurationObserver: NSObjectProtocol?

    /// Called when playback reaches the end or the output device changes under it.
    var onFinish: (() -> Void)?

    init() {
        // The engine stops itself when the default output changes or goes away; the completion
        // handler may then never fire, so end playback here.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                log.notice("Test playback stopped: output configuration changed")
                self.stop()
                self.onFinish?()
            }
        }
    }

    var length: Int { signals[0].count }

    func load(_ first: [Float], _ second: [Float]) {
        stop()
        signals = [first, second]
        startFrame = 0
    }

    /// Starts both signals at `frame`; only `audible` (0 or 1) is heard.
    func play(from frame: Int, audible: Int) throws {
        stop()
        guard length > 0 else { return }
        if !connected {
            for player in players {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
            }
            connected = true
        }
        engine.prepare()
        try engine.start()
        active = true
        startFrame = min(max(0, frame), length - 1)
        generation += 1
        let current = generation
        for (index, player) in players.enumerated() {
            guard let buffer = makeBuffer(signals[index], from: startFrame) else { continue }
            let done: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)? = index == 0 ? Self.completion { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == current else { return }
                    self.stop()
                    self.startFrame = 0
                    self.onFinish?()
                }
            } : nil
            player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack, completionHandler: done)
        }
        select(audible)
        // Start both on the same host time so they stay sample-aligned.
        let start = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.05))
        for player in players { player.play(at: start) }
    }

    func select(_ audible: Int) {
        for (index, player) in players.enumerated() { player.volume = index == audible ? 1 : 0 }
    }

    /// Current position in frames (the start position while stopped).
    var position: Int {
        guard players[0].isPlaying, let nodeTime = players[0].lastRenderTime,
              let time = players[0].playerTime(forNodeTime: nodeTime) else { return startFrame }
        return min(length, startFrame + max(0, Int(time.sampleTime)))
    }

    /// Stops and returns the position reached.
    @discardableResult
    func pause() -> Int {
        let reached = position
        stop()
        startFrame = reached >= length ? 0 : reached
        return startFrame
    }

    func stop() {
        active = false
        generation += 1
        for player in players where connected { player.stop() }
        if engine.isRunning { engine.stop() }
    }

    /// Built outside the main actor: AVAudioPlayerNode calls it on an audio thread.
    private nonisolated static func completion(_ body: @escaping @Sendable () -> Void)
        -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { _ in body() }
    }

    private func makeBuffer(_ signal: [Float], from frame: Int) -> AVAudioPCMBuffer? {
        let count = signal.count - frame
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        signal.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + frame, count: count) }
        buffer.frameLength = AVAudioFrameCount(count)
        return buffer
    }
}
