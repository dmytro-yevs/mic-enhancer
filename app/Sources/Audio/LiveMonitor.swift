import Foundation

/// Live data shared between the DSP thread and the UI without locks:
/// - `history`: one `vc_frame_meters` record per 10 ms DSP frame (lock-free, newest-wins ring);
/// - `recorder`: the mic test take (original chain input and processed output, preallocated).
/// The DSP thread only writes into both; the main thread reads them. Nothing here is observable,
/// so the 100 Hz meter stream never goes through SwiftUI observation.
final class LiveMonitor: @unchecked Sendable {
    static let historyFrames = 1024                // ~10 s of 10 ms records
    static let takeSeconds = 5.0
    static let takeCapacity = Int(AudioPipeline.engineRate * 6)

    let history: OpaquePointer
    let recorder: OpaquePointer
    /// Constant chain latency in samples; set once the chain exists.
    var latencySamples = 1536

    init() {
        history = me_meter_history_create(UInt32(Self.historyFrames))!
        recorder = me_take_recorder_create(UInt32(Self.takeCapacity))!
    }

    deinit {
        me_meter_history_destroy(history)
        me_take_recorder_destroy(recorder)
    }

    /// Up to `count` of the newest records, oldest first, and the total record count.
    func latest(_ count: Int) -> (records: [vc_frame_meters], total: UInt64) {
        var total: UInt64 = 0
        let records = [vc_frame_meters](unsafeUninitializedCapacity: count) { buffer, initialized in
            initialized = Int(me_meter_history_latest(history, buffer.baseAddress, UInt32(count), &total))
        }
        return (records, total)
    }

    // MARK: Mic test take

    var takeState: Int32 { me_take_recorder_state(recorder) }
    /// 0...1 of the take recorded so far.
    var takeProgress: Double {
        let length = me_take_recorder_length(recorder)
        return length == 0 ? 0 : Double(me_take_recorder_progress(recorder)) / Double(length)
    }

    func startTake() {
        me_take_recorder_start(recorder, UInt32(Self.takeSeconds * AudioPipeline.engineRate), UInt32(latencySamples))
    }

    func cancelTake() { me_take_recorder_cancel(recorder) }

    /// Copies a finished take (state `ME_TAKE_DONE`) and returns the recorder to idle.
    func collectTake() -> (original: [Float], processed: [Float])? {
        guard takeState == Int32(ME_TAKE_DONE) else { return nil }
        let n = Int(me_take_recorder_length(recorder))
        let original = Array(UnsafeBufferPointer(start: me_take_recorder_original(recorder), count: n))
        let processed = Array(UnsafeBufferPointer(start: me_take_recorder_processed(recorder), count: n))
        me_take_recorder_cancel(recorder)
        return (original, processed)
    }
}
