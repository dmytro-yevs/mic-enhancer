import AudioToolbox
import CoreAudio
import Foundation

struct PipelineError: Error, CustomStringConvertible {
    let description: String
    init(_ what: String, _ status: OSStatus = noErr) {
        description = status == noErr ? what : "\(what) (OSStatus \(status))"
    }
}

/// Real-time audio path:
/// physical mic (AUHAL input) -> mono -> ring -> DSP thread (resample to 48 kHz, vc_process_frame)
/// -> ring -> driver sink (AUHAL output, mono copied to every channel).
/// After each frame the DSP thread also feeds `LiveMonitor` (meter history, mic test take).
///
/// The chain is owned by the caller and outlives the pipeline; the caller resets it between runs.
/// Created and torn down on the main thread. The render callbacks and the DSP thread only touch
/// preallocated buffers, the lock-free rings and C atomics.
final class AudioPipeline: @unchecked Sendable {
    static let engineRate: Double = 48_000
    private static let maxSlice = 16_384               // largest input callback we accept
    private static let noData: OSStatus = 0x6E6F6474    // 'nodt', converter input is drained

    private let chain: OpaquePointer
    private let meterHistory: OpaquePointer // owned by LiveMonitor, which outlives the pipeline
    private let takeRecorder: OpaquePointer
    private let frameLength: Int
    private let inputRing: OpaquePointer
    private let outputRing: OpaquePointer
    private let captureBuffer: UnsafeMutablePointer<Float>
    private let converterBuffer: UnsafeMutablePointer<Float>
    private let frameIn: UnsafeMutablePointer<Float>
    private let frameOut: UnsafeMutablePointer<Float>
    private let frameMeters = UnsafeMutablePointer<vc_frame_meters>.allocate(capacity: 1)
    private let flags = UnsafeMutablePointer<Int32>.allocate(capacity: 3) // running, input ticks, output ticks
    private let wake = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private var converter: AudioConverterRef?
    private var threadStarted = false

    /// Device-side input sample rate, for diagnostics.
    private(set) var inputRate: Double = 0

    var inputTicks: Int32 { me_atomic_load(flags + 1) }
    var outputTicks: Int32 { me_atomic_load(flags + 2) }

    init(chain: OpaquePointer, monitor: LiveMonitor) {
        self.chain = chain
        meterHistory = monitor.history
        takeRecorder = monitor.recorder
        frameLength = vc_frame_length(chain)
        // 48000 rounds up to 65536 samples: about 1.4 s at 48 kHz.
        inputRing = me_ring_create(UInt32(Self.engineRate))!
        outputRing = me_ring_create(UInt32(Self.engineRate))!
        captureBuffer = .allocate(capacity: Self.maxSlice)
        converterBuffer = .allocate(capacity: Self.maxSlice)
        frameIn = .allocate(capacity: frameLength)
        frameOut = .allocate(capacity: frameLength)
        flags.initialize(repeating: 0, count: 3)
    }

    deinit {
        stop()
        me_ring_destroy(inputRing)
        me_ring_destroy(outputRing)
        captureBuffer.deallocate()
        converterBuffer.deallocate()
        frameIn.deallocate()
        frameOut.deallocate()
        frameMeters.deallocate()
        flags.deallocate()
    }

    // MARK: Lifecycle

    func start(inputDevice: AudioObjectID, sinkDevice: AudioObjectID) throws {
        stop()
        do {
            let input = try Self.makeHAL(device: inputDevice, capture: true)
            inputUnit = input
            try configureInput(input)
            let output = try Self.makeHAL(device: sinkDevice, capture: false)
            outputUnit = output
            try configureOutput(output, channels: max(1, AudioDevices.channelCount(sinkDevice, scope: kAudioObjectPropertyScopeOutput)))

            me_atomic_store(flags, 1)
            startThread()
            try check(AudioOutputUnitStart(output), "Start sink output")
            try check(AudioOutputUnitStart(input), "Start microphone capture")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let inputUnit { AudioOutputUnitStop(inputUnit) }
        if let outputUnit { AudioOutputUnitStop(outputUnit) }
        if threadStarted {
            me_atomic_store(flags, 0)
            wake.signal()
            exited.wait()
            threadStarted = false
        }
        for unit in [inputUnit, outputUnit].compactMap({ $0 }) {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        inputUnit = nil
        outputUnit = nil
        if let converter { AudioConverterDispose(converter) }
        converter = nil
        // Both audio threads are stopped: drain the rings.
        me_ring_skip(inputRing, me_ring_available(inputRing))
        me_ring_skip(outputRing, me_ring_available(outputRing))
    }

    // MARK: Setup

    private static func makeHAL(device: AudioObjectID, capture: Bool) throws -> AudioUnit {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw PipelineError("AUHAL not available") }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "Create AUHAL")
        guard let unit = instance else { throw PipelineError("Create AUHAL") }
        do {
            // Element 1 is the input (capture) side, element 0 the output (playback) side.
            try setProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(capture ? 1 : 0))
            try setProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(capture ? 0 : 1))
            try setProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        return unit
    }

    private func configureInput(_ unit: AudioUnit) throws {
        // The device side of the input element carries the hardware rate; AUHAL cannot resample
        // input, so the client side keeps that rate and we convert on the DSP thread.
        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size),
                  "Read microphone format")
        guard hardware.mSampleRate > 0 else { throw PipelineError("Microphone reports no sample rate") }
        inputRate = hardware.mSampleRate

        var client = Self.monoFloat(rate: hardware.mSampleRate, channels: 1)
        try Self.setProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, client)
        var channelMap: [Int32] = [0] // client channel 0 <- device channel 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1,
                                       &channelMap, UInt32(MemoryLayout<Int32>.size)), "Set channel map")
        try Self.setProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(Self.maxSlice))

        var callback = AURenderCallbackStruct(inputProc: { refCon, actionFlags, timeStamp, bus, frames, _ in
            Unmanaged<AudioPipeline>.fromOpaque(refCon).takeUnretainedValue()
                .capture(actionFlags, timeStamp, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Set input callback")
        try check(AudioUnitInitialize(unit), "Initialize microphone capture")

        if hardware.mSampleRate != Self.engineRate {
            var engine = Self.monoFloat(rate: Self.engineRate, channels: 1)
            var conv: AudioConverterRef?
            try check(AudioConverterNew(&client, &engine, &conv), "Create sample rate converter")
            converter = conv
            if let conv {
                var quality = kAudioConverterQuality_High
                AudioConverterSetProperty(conv, kAudioConverterSampleRateConverterQuality,
                                          UInt32(MemoryLayout<UInt32>.size), &quality)
            }
        }
    }

    private func configureOutput(_ unit: AudioUnit, channels: Int) throws {
        // AUHAL output converts from this client format to the sink format if they differ.
        try Self.setProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                             Self.monoFloat(rate: Self.engineRate, channels: UInt32(channels)))
        try Self.setProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(Self.maxSlice))
        var callback = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
            Unmanaged<AudioPipeline>.fromOpaque(refCon).takeUnretainedValue().render(frames, ioData)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Set render callback")
        try check(AudioUnitInitialize(unit), "Initialize sink output")
    }

    /// Float32, non-interleaved (one buffer per channel).
    private static func monoFloat(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                    mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    private static func setProperty<T: BitwiseCopyable>(_ unit: AudioUnit, _ id: AudioUnitPropertyID, _ scope: AudioUnitScope,
                                       _ element: AudioUnitElement, _ value: T) throws {
        var v = value
        try check(AudioUnitSetProperty(unit, id, scope, element, &v, UInt32(MemoryLayout<T>.size)), "Set AU property \(id)")
    }

    // MARK: Real-time: capture callback (input device IO thread)

    private func capture(_ actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                         _ timeStamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let inputUnit, Int(frames) <= Self.maxSlice else { return kAudioUnitErr_TooManyFramesToProcess }
        var list = AudioBufferList(mNumberBuffers: 1,
                                   mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4,
                                                         mData: UnsafeMutableRawPointer(captureBuffer)))
        let status = AudioUnitRender(inputUnit, actionFlags, timeStamp, bus, frames, &list)
        guard status == noErr else { return status }
        me_ring_write(inputRing, captureBuffer, frames) // on overrun the newest samples are dropped
        me_atomic_increment(flags + 1)
        wake.signal()
        return noErr
    }

    // MARK: Real-time: sink render callback (sink device IO thread)

    private func render(_ frames: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        me_atomic_increment(flags + 2)

        // Keep the queue between one and three DSP frames ahead of the device. When it runs dry,
        // play silence and let it refill instead of emitting fragments.
        let frameLen = UInt32(frameLength)
        let available = me_ring_available(outputRing)
        if available > frames + 3 * frameLen {
            me_ring_skip(outputRing, available - (frames + frameLen))
        }
        let got = available >= frames ? me_ring_read(outputRing, first, frames) : 0
        if got < frames { (first + Int(got)).update(repeating: 0, count: Int(frames - got)) }
        for buffer in buffers.dropFirst() {
            buffer.mData?.copyMemory(from: first, byteCount: Int(frames) * 4)
        }
        return noErr
    }

    // MARK: DSP thread

    private func startThread() {
        let thread = Thread { [self] in
            me_thread_set_realtime(10, 5, 10)
            processLoop()
            exited.signal()
        }
        thread.name = "dev.micenhancer.dsp"
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInteractive
        threadStarted = true
        thread.start()
    }

    private func processLoop() {
        var filled = 0
        while me_atomic_load(flags) != 0 {
            _ = wake.wait(timeout: .now() + .milliseconds(50))
            while true {
                filled += pull(into: frameIn + filled, count: frameLength - filled)
                guard filled == frameLength else { break }
                vc_process_frame(chain, frameIn, frameOut)
                me_ring_write(outputRing, frameOut, UInt32(frameLength))
                // Live meters and the mic test take: preallocated, lock-free.
                vc_get_frame_meters(chain, frameMeters)
                me_meter_history_push(meterHistory, frameMeters)
                me_take_recorder_write(takeRecorder, frameIn, frameOut, UInt32(frameLength))
                filled = 0
            }
        }
    }

    /// Produces up to `count` mono samples at 48 kHz from the input ring.
    private func pull(into dst: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard let converter else { return Int(me_ring_read(inputRing, dst, UInt32(count))) }
        var packets = UInt32(count)
        var list = AudioBufferList(mNumberBuffers: 1,
                                   mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * 4),
                                                         mData: UnsafeMutableRawPointer(dst)))
        let status = AudioConverterFillComplexBuffer(converter, { _, ioPackets, ioData, _, refCon in
            Unmanaged<AudioPipeline>.fromOpaque(refCon!).takeUnretainedValue().feedConverter(ioPackets, ioData)
        }, Unmanaged.passUnretained(self).toOpaque(), &packets, &list, nil)
        return status == noErr || status == Self.noData ? Int(packets) : 0
    }

    private func feedConverter(_ ioPackets: UnsafeMutablePointer<UInt32>,
                               _ ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let n = me_ring_read(inputRing, converterBuffer, min(ioPackets.pointee, UInt32(Self.maxSlice)))
        ioPackets.pointee = n
        // Returning an error (not noErr with zero packets) keeps the converter from treating
        // a momentarily empty ring as end of stream.
        guard n > 0 else { return Self.noData }
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers = AudioBuffer(mNumberChannels: 1, mDataByteSize: n * 4,
                                              mData: UnsafeMutableRawPointer(converterBuffer))
        return noErr
    }
}

private func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw PipelineError(what(), status) }
}
