import AudioToolbox

/// Address the speakers themselves, even when macOS is using a different output.
protocol TalkSpeakers {
    var uid: String { get }
    var isInternal: Bool { get }
    func observeSource(on queue: DispatchQueue, check: @escaping () -> Void) -> (() -> Void)?
    var volume: Float? { get }
    var muted: Bool? { get }
    func setVolume(_ value: Float) -> Bool
    func setMuted(_ value: Bool) -> Bool
}

struct BuiltInSpeakers: TalkSpeakers {
    private let device: AudioDeviceID
    let uid: String
    private let hasSource: Bool

    // A headphone jack can switch sources while keeping the device UID.
    // Once a source was available, an unreadable source is not safe either.
    var isInternal: Bool {
        guard Self.deviceUID(device) == uid else { return false }
        return Self.checkOutput(device, uid: uid) == hasSource
    }

    // nil means unavailable or not an internal speaker. The Boolean records
    // whether this output has a selectable source that must stay on "ispk".
    private static func checkOutput(_ device: AudioDeviceID, uid: String) -> Bool? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(device, &address) {
            guard values(device, address.mSelector, address.mScope).first == 0x6973706B else { return nil }
            return true
        }
        let streams = values(device, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
        guard !streams.isEmpty, uid == "BuiltInSpeakerDevice" || streams.contains(where: {
            values($0, kAudioStreamPropertyTerminalType).first == kAudioStreamTerminalTypeSpeaker
        }) else { return nil }
        return false
    }

    func observeSource(on queue: DispatchQueue, check: @escaping () -> Void) -> (() -> Void)? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in check() }
        guard hasSource, AudioObjectAddPropertyListenerBlock(device, &address, queue, listener) == noErr else {
            return nil
        }
        return { AudioObjectRemovePropertyListenerBlock(device, &address, queue, listener) }
    }

    static func find() -> BuiltInSpeakers? {
        for device in values(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            guard values(device, kAudioDevicePropertyTransportType).first == kAudioDeviceTransportTypeBuiltIn,
                  let uid = deviceUID(device) else { continue }
            guard let hasSource = checkOutput(device, uid: uid) else { continue }
            return BuiltInSpeakers(device: device, uid: uid, hasSource: hasSource)
        }
        return nil
    }

    var volume: Float? {
        Self.values(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                    kAudioDevicePropertyScopeOutput).first.map(Float.init(bitPattern:))
    }

    var muted: Bool? {
        Self.values(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput).first.map { $0 != 0 }
    }

    func setVolume(_ value: Float) -> Bool {
        write(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, value.bitPattern)
    }

    func setMuted(_ value: Bool) -> Bool {
        write(kAudioDevicePropertyMute, value ? 1 : 0)
    }

    private func write(_ key: AudioObjectPropertySelector, _ value: UInt32) -> Bool {
        guard isInternal else { return false }
        var address = AudioObjectPropertyAddress(mSelector: key, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var data = value
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: data)), &data) == noErr
    }

    private static func values(_ id: AudioObjectID, _ key: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: key, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: 4) else { return [] }
        var result = [UInt32](repeating: 0, count: Int(size / 4))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else { return [] }
        return Array(result.prefix(Int(size / 4)))
    }

    private static func deviceUID(_ id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
