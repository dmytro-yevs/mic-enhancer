import Foundation
import Observation

/// Levels of one take signal, per 10 ms frame, plus its voice level and noise floor.
struct TakeLevels: Equatable {
    var frames: [Float]   // RMS per frame, dBFS
    var voiceDb: Float
    var noiseDb: Float
}

struct TakeResult: Equatable {
    var original: TakeLevels
    var enhanced: TakeLevels
}

/// "Test your mic": records 5 s of the original microphone signal and the enhanced output
/// (time-aligned on the DSP thread by `LiveMonitor`) and plays them back with an A/B switch.
/// The result lives only in memory.
@MainActor @Observable
final class MicTest {
    enum Phase: Equatable { case idle, recording, result }
    enum Take: Int { case original = 0, enhanced = 1 }

    private(set) var phase: Phase = .idle
    private(set) var result: TakeResult?
    /// The take that is audible while playing, nil when stopped.
    private(set) var playing: Take?
    /// Why the last test could not record, shown in the test row until the next start.
    private(set) var failure: String?

    @ObservationIgnored private let controller: AppController
    @ObservationIgnored private let player = TakePlayer()
    @ObservationIgnored private var waitTask: Task<Void, Never>?

    static let frameLength = 480

    init(controller: AppController) {
        self.controller = controller
        player.onFinish = { [weak self] in self?.playing = nil }
    }

    /// 0...1 of the take recorded so far (not observed: read it from a TimelineView).
    var recordingProgress: Double { controller.monitor.takeProgress }
    /// 0...1 playback position (not observed).
    var playbackProgress: Double { player.length == 0 ? 0 : Double(player.position) / Double(player.length) }

    /// How long a take may go without progress (pipeline did not start or stopped) before
    /// the test gives up. Time spent waiting for the permission prompt does not count.
    private static let stallTimeout: Duration = .seconds(3)

    func start() {
        guard controller.enabled else { return }
        stopPlayback()
        result = nil
        failure = nil
        controller.monitor.startTake()
        phase = .recording
        controller.testDemand = true
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            let clock = ContinuousClock()
            var lastProgress = -1.0
            var lastAdvance = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.phase == .recording else { return }
                if self.controller.monitor.takeState == Int32(ME_TAKE_DONE) { return self.finish() }
                let progress = self.recordingProgress
                if progress != lastProgress || self.controller.status == .waitingForPermission {
                    lastProgress = progress
                    lastAdvance = clock.now
                } else if clock.now - lastAdvance > Self.stallTimeout {
                    let status = self.controller.status
                    self.cancel()
                    self.failure = status.isRunning || status == .standby
                        ? "The microphone stopped. Try again." : status.text
                    log.error("Mic test stalled: \(status.text, privacy: .public)")
                    return
                }
            }
        }
    }

    func cancel() {
        guard phase == .recording else { return }
        waitTask?.cancel()
        controller.monitor.cancelTake()
        controller.testDemand = false
        phase = .idle
    }

    func dismiss() {
        cancel()
        failure = nil
        stopPlayback()
        result = nil
        player.load([], [])
        phase = .idle
    }

    /// Play `take`; tapping the audible take pauses, tapping the other one switches at the same position.
    func toggle(_ take: Take) {
        if playing == take {
            player.pause()
            playing = nil
        } else if playing != nil {
            player.select(take.rawValue)
            playing = take
        } else {
            do {
                try player.play(from: player.position, audible: take.rawValue)
                playing = take
            } catch {
                log.error("Test playback failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The panel closed: stop recording and playback, keep a finished result.
    func panelClosed() {
        cancel()
        stopPlayback()
    }

    private func stopPlayback() {
        player.pause()
        playing = nil
    }

    private func finish() {
        controller.testDemand = false
        guard let take = controller.monitor.collectTake() else { phase = .idle; return }
        let original = Self.frameLevels(take.original)
        let enhanced = Self.frameLevels(take.processed)
        let voiceFrames = Self.voiceFrames(original)
        result = TakeResult(original: Self.levels(original, voice: voiceFrames),
                            enhanced: Self.levels(enhanced, voice: voiceFrames))
        player.load(take.original, take.processed)
        phase = .result
    }

    // MARK: Analysis

    private static func frameLevels(_ signal: [Float]) -> [Float] {
        stride(from: 0, to: signal.count - frameLength + 1, by: frameLength).map { start in
            var energy: Float = 0
            for i in start..<start + frameLength { energy += signal[i] * signal[i] }
            return max(-120, 10 * log10(max(energy / Float(frameLength), 1e-12)))
        }
    }

    /// Frames of the original at least 12 dB above its noise floor (10th percentile) are voice.
    private static func voiceFrames(_ levels: [Float]) -> [Bool] {
        guard !levels.isEmpty else { return [] }
        let floor = levels.sorted()[levels.count / 10]
        return levels.map { $0 > floor + 12 }
    }

    /// Voice level: mean of the loudest fifth of the voice frames. Noise: median of the others.
    private static func levels(_ frames: [Float], voice: [Bool]) -> TakeLevels {
        let voiced = zip(frames, voice).filter(\.1).map(\.0).sorted(by: >)
        let quiet = zip(frames, voice).filter { !$0.1 }.map(\.0).sorted()
        let top = voiced.prefix(max(1, voiced.count / 5))
        let voiceDb = top.isEmpty ? (frames.max() ?? -120) : top.reduce(0, +) / Float(top.count)
        let noiseDb = quiet.isEmpty ? (frames.min() ?? -120) : quiet[quiet.count / 2]
        return TakeLevels(frames: frames, voiceDb: voiceDb, noiseDb: noiseDb)
    }
}
