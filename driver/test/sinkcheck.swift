// Test helper for the Mic Enhancer driver.
//
//   sinkcheck info                         print both devices and their visibility
//   sinkcheck tone [seconds] [hz] [dbfs]   play a sine into the hidden sink
//
// The sink is hidden, so it is not in kAudioHardwarePropertyDevices and tools
// like ffmpeg cannot select it; this helper opens it by UID instead.

import CoreAudio
import Foundation

let sinkUID = "dev.micenhancer.sink"
let micUID = "dev.micenhancer.mic"

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func device(uid: String) -> AudioDeviceID? {
    var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
    var cfUID = uid as CFString
    var id = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafePointer(to: &cfUID) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                   UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
    }
    return status == noErr && id != kAudioObjectUnknown ? id : nil
}

func allDevices() -> [AudioDeviceID] {
    var addr = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

func u32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
    var addr = address(selector, scope)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
    return value
}

func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return "?" }
    return v.takeRetainedValue() as String
}

func streamCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var addr = address(kAudioDevicePropertyStreams, scope)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
    return Int(size) / MemoryLayout<AudioStreamID>.size
}

func format(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription {
    var addr = address(kAudioDevicePropertyStreamFormat, scope)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &asbd)
    return asbd
}

func info() -> Int32 {
    let listed = Set(allDevices())
    var ok = true
    for uid in [micUID, sinkUID] {
        guard let id = device(uid: uid) else {
            print("\(uid): NOT FOUND")
            ok = false
            continue
        }
        let scope = streamCount(id, kAudioObjectPropertyScopeInput) > 0
            ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        let f = format(id, scope)
        let isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
        print("""
        \(uid): id=\(id) name="\(string(id, kAudioObjectPropertyName))" \
        manufacturer="\(string(id, kAudioObjectPropertyManufacturer))" \
        hidden=\(u32(id, kAudioDevicePropertyIsHidden)) listed=\(listed.contains(id)) \
        inStreams=\(streamCount(id, kAudioObjectPropertyScopeInput)) \
        outStreams=\(streamCount(id, kAudioObjectPropertyScopeOutput)) \
        canBeDefault=\(u32(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope)) \
        canBeSystemDefault=\(u32(id, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, scope)) \
        format=\(Int(f.mSampleRate))Hz/\(f.mChannelsPerFrame)ch/\(f.mBitsPerChannel)bit\(isFloat ? "-float" : "")
        """)
    }
    return ok ? 0 : 1
}

func tone(seconds: Double, hz: Double, dbfs: Double) -> Int32 {
    guard let id = device(uid: sinkUID) else {
        print("sink not found")
        return 1
    }
    let rate = format(id, kAudioObjectPropertyScopeOutput).mSampleRate
    let amp = Float(pow(10, dbfs / 20))
    let step = 2 * Double.pi * hz / rate
    var phase = 0.0
    var procID: AudioDeviceIOProcID?
    let status = AudioDeviceCreateIOProcIDWithBlock(&procID, id, nil) { _, _, _, outData, _ in
        let buffers = UnsafeMutableAudioBufferListPointer(outData)
        let channels = Int(buffers[0].mNumberChannels)
        let frames = Int(buffers[0].mDataByteSize) / (channels * MemoryLayout<Float>.size)
        let start = phase
        for buffer in buffers {
            guard let p = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let ch = Int(buffer.mNumberChannels)
            var ph = start
            for i in 0..<frames {
                let s = amp * Float(sin(ph))
                for c in 0..<ch { p[i * ch + c] = s }
                ph += step
            }
            phase = ph.truncatingRemainder(dividingBy: 2 * Double.pi)
        }
    }
    guard status == noErr, let proc = procID else {
        print("AudioDeviceCreateIOProcIDWithBlock failed: \(status)")
        return 1
    }
    AudioDeviceStart(id, proc)
    print("playing \(hz) Hz at \(dbfs) dBFS into \(sinkUID) for \(seconds) s")
    Thread.sleep(forTimeInterval: seconds)
    AudioDeviceStop(id, proc)
    AudioDeviceDestroyIOProcID(id, proc)
    return 0
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "info":
    exit(info())
case "tone":
    let seconds = args.count > 2 ? Double(args[2]) ?? 5 : 5
    let hz = args.count > 3 ? Double(args[3]) ?? 1000 : 1000
    let dbfs = args.count > 4 ? Double(args[4]) ?? -6 : -6
    exit(tone(seconds: seconds, hz: hz, dbfs: dbfs))
default:
    print("usage: sinkcheck info | sinkcheck tone [seconds] [hz] [dbfs]")
    exit(2)
}
