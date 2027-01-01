import AudioToolbox

/// Address the speakers themselves, even when macOS is using a different output.
protocol TalkSpeakers {
    var uid: String { get }
    var volume: Float? { get }
    var muted: Bool? { get }
    func setVolume(_ value: Float) -> Bool
    func setMuted(_ value: Bool) -> Bool
}

struct BuiltInSpeakers: TalkSpeakers {
    private let device: AudioDeviceID
    let uid: String

    static func find() -> BuiltInSpeakers? {
        for device in values(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            guard values(device, kAudioDevicePropertyTransportType).first == kAudioDeviceTransportTypeBuiltIn,
                  let uid = deviceUID(device) else { continue }
            let streams = values(device, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
            guard !streams.isEmpty else { continue }
            // A wired headphone jack can also report built-in transport. On Macs
            // with a shared output, require the internal speaker source ('ispk').
            if let source = values(device, kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput).first {
                guard source == 0x6973706B else { continue }
            } else {
                guard uid == "BuiltInSpeakerDevice" || streams.contains(where: {
                    values($0, kAudioStreamPropertyTerminalType).first == kAudioStreamTerminalTypeSpeaker
                }) else { continue }
            }
            return BuiltInSpeakers(device: device, uid: uid)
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
