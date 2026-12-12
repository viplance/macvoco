import CoreAudio
import Foundation

struct MicrophoneDevice: Equatable, Identifiable, Hashable {
    var id: AudioDeviceID
    var uid: String
    var name: String
    var channels: Int
    var sampleRate: Double
    var isDefault: Bool
}

enum AudioDevices {
    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func uint32(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var property = address(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func float64(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Double? {
        var property = address(selector, scope: scope)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func inputChannelCount(_ device: AudioDeviceID) -> Int {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
    }

    static func availableMicrophones() -> [MicrophoneDevice] {
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        let status = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }
        let defaultID = defaultInputDeviceID()

        return ids.compactMap { id in
            guard uint32(id, kAudioDevicePropertyDeviceIsAlive) != 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else {
                return nil
            }
            let channels = inputChannelCount(id)
            guard channels > 0 else { return nil }
            let hog = uint32(id, kAudioDevicePropertyHogMode).map { Int32(bitPattern: $0) } ?? -1
            guard hog == -1 || hog == getpid() else { return nil }
            let sampleRate = float64(id, kAudioDevicePropertyNominalSampleRate, scope: kAudioDevicePropertyScopeInput)
                ?? float64(id, kAudioDevicePropertyNominalSampleRate)
                ?? 48000
            return MicrophoneDevice(
                id: id,
                uid: uid,
                name: name,
                channels: channels,
                sampleRate: sampleRate,
                isDefault: id == defaultID
            )
        }.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    static func resolveMicrophone(uid: String?, devices: [MicrophoneDevice]? = nil) -> MicrophoneDevice? {
        let list = devices ?? availableMicrophones()
        if let uid, let exact = list.first(where: { $0.uid == uid }) {
            return exact
        }
        if let defaultID = defaultInputDeviceID(), let def = list.first(where: { $0.id == defaultID }) {
            return def
        }
        return list.first
    }
}

final class AudioDeviceMonitor {
    private let queue = DispatchQueue(label: "enotix.MacVoco.audio-devices", qos: .utility)
    private var devicesBlock: AudioObjectPropertyListenerBlock?
    private var defaultBlock: AudioObjectPropertyListenerBlock?
    private var isStarted = false

    func start(onChange: @escaping () -> Void) {
        guard !isStarted else { return }
        isStarted = true

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let dBlock: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        devicesBlock = dBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, queue, dBlock)

        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        defaultBlock = defBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue, defBlock)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if let dBlock = devicesBlock {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, queue, dBlock)
            devicesBlock = nil
        }
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if let defBlock = defaultBlock {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue, defBlock)
            defaultBlock = nil
        }
    }

    deinit {
        stop()
    }
}
