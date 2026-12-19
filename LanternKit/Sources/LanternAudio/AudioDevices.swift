import AudioToolbox
import CoreAudio
import Foundation
import LanternCore

public struct AudioDevice: Sendable, Identifiable, Hashable {
    public var id: AudioDeviceID
    public var uid: String
    public var name: String
    public var inputChannels: Int
    public var outputChannels: Int
    public var sampleRate: Double

    /// Stereo pairs, labelled "1–2", "3–4", … for pickers.
    public func pairs(input: Bool) -> [(index: Int, label: String)] {
        let n = (input ? inputChannels : outputChannels) / 2
        return (0..<max(n, 0)).map { ($0, "\($0 * 2 + 1)–\($0 * 2 + 2)") }
    }
}

public enum AudioDeviceError: Error, LocalizedError, Equatable {
    case notFound(String)
    case notChosen(String)
    case osStatus(String, OSStatus)

    public var errorDescription: String? {
        switch self {
        case .notFound(let what): "\(what) isn't connected."
        case .notChosen(let what): "No \(what) chosen. Pick one in Settings › Audio."
        case .osStatus(let call, let s): "\(call) failed (\(s))."
        }
    }
}

/// Core Audio device lookup. Thin wrappers that check every status (plan §7.1).
public enum AudioDevices {
    public static func all() -> [AudioDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device(id:))
    }

    public static func inputs() -> [AudioDevice] { all().filter { $0.inputChannels > 0 } }
    public static func outputs() -> [AudioDevice] { all().filter { $0.outputChannels > 0 } }

    public static func device(uid: String) -> AudioDevice? {
        all().first { $0.uid == uid }
    }

    static func device(id: AudioDeviceID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
        return AudioDevice(id: id, uid: uid, name: name,
                           inputChannels: channels(id, scope: kAudioDevicePropertyScopeInput),
                           outputChannels: channels(id, scope: kAudioDevicePropertyScopeOutput),
                           sampleRate: sampleRate(id))
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func channels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func sampleRate(_ id: AudioObjectID) -> Double {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    /// Calls `handler` on a utility queue whenever devices come or go.
    /// Returns a token; pass it to `removeListener` to stop.
    public static func addDeviceListener(_ handler: @escaping @Sendable () -> Void) -> DeviceListenerToken {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let queue = DispatchQueue(label: "Lantern.AudioDevices", qos: .utility)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
        return DeviceListenerToken(block: status == noErr ? block : nil, queue: queue)
    }

    public static func removeListener(_ token: DeviceListenerToken) {
        guard let block = token.block else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, token.queue, block)
    }
}

public struct DeviceListenerToken: @unchecked Sendable {
    let block: AudioObjectPropertyListenerBlock?
    let queue: DispatchQueue
}

extension AudioUnit {
    /// Points an AUHAL (an engine's input or output node) at a device.
    func setDevice(_ id: AudioDeviceID) throws(AudioDeviceError) {
        var dev = id
        let s = AudioUnitSetProperty(self, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard s == noErr else { throw .osStatus("Selecting the audio device", s) }
    }

    /// Routes our stereo signal to channel pair `pair` of a multichannel
    /// output (e.g. X32 USB outputs 3–4).
    func setOutputChannelMap(pair: Int, deviceChannels: Int) throws(AudioDeviceError) {
        guard deviceChannels > 2 else { return }
        var map = [Int32](repeating: -1, count: deviceChannels)
        let l = pair * 2, r = pair * 2 + 1
        if l < deviceChannels { map[l] = 0 }
        if r < deviceChannels { map[r] = 1 }
        let s = AudioUnitSetProperty(self, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0,
                                     &map, UInt32(map.count * MemoryLayout<Int32>.size))
        guard s == noErr else { throw .osStatus("Setting the output channels", s) }
    }
}
