import AudioToolbox
import AVFoundation

struct Device {
    let id: AudioDeviceID

    var name: String {
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var address = property(kAudioObjectPropertyName)
        let result = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        return result == noErr ? name as String : "Device \(id)"
    }

    func streamCount(scope: AudioObjectPropertyScope) -> Int {
        var address = property(kAudioDevicePropertyStreams, scope: scope)
        var size: UInt32 = 0
        let result = AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size)
        return result == noErr ? Int(size) / MemoryLayout<AudioStreamID>.size : 0
    }

    var stereoChannels: String {
        var address = property(kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput)
        var channels: [UInt32] = [0, 0]
        var size = UInt32(channels.count * MemoryLayout<UInt32>.size)
        let result = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &channels)
        return result == noErr ? "L=\(channels[0]), R=\(channels[1])" : "unavailable"
    }

    static func all() throws -> [Device] {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        try check(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size), "List audio devices")
        guard size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        try check(AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids), "Read audio devices")
        return ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size).map(Device.init)
    }

    static func defaultInput() throws -> Device {
        var address = property(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id),
                  "Read default input")
        guard id != kAudioObjectUnknown else { throw ProbeError("No default input is available.") }
        return Device(id: id)
    }

    static func builtIn(scope: AudioObjectPropertyScope) throws -> Device {
        for device in try all() where device.streamCount(scope: scope) > 0 {
            var address = property(kAudioDevicePropertyTransportType)
            var transport: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: transport))
            if AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, &transport) == noErr,
               transport == kAudioDeviceTransportTypeBuiltIn {
                return device
            }
        }
        let name = scope == kAudioObjectPropertyScopeInput ? "麥克風" : "揚聲器"
        throw ProbeError("找不到內建\(name)。")
    }

    static func current(on node: AVAudioIONode) throws -> Device {
        guard let unit = node.audioUnit else { throw ProbeError("Audio node has no hardware unit.") }
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, &size), "Read current audio device")
        return Device(id: id)
    }

    func select(on node: AVAudioIONode) throws {
        guard let unit = node.audioUnit else { throw ProbeError("Audio node has no hardware unit.") }
        var deviceID = id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)), "Select \(name)")
    }
}

struct SpeakerVolume {
    static let testLevel: Float32 = 0.20

    let device: Device
    private let previousLevel: Float32
    private let previousMute: UInt32

    init(device: Device) throws {
        self.device = device
        previousLevel = try Self.read(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, initial: Float32(0))
        previousMute = try Self.read(device, kAudioDevicePropertyMute, initial: UInt32(0))
    }

    func useTestLevel() throws {
        try write(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Self.testLevel)
        try write(kAudioDevicePropertyMute, UInt32(0))
        let actual = try SpeakerVolume(device: device)
        guard actual.previousLevel > 0, actual.previousMute == 0 else {
            throw ProbeError("無法開啟 Pro 揚聲器的測試音量。")
        }
    }

    func restore() throws {
        // Try both writes even if one fails; changing volume can also change mute.
        let volume = Result { try write(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, previousLevel) }
        try write(kAudioDevicePropertyMute, previousMute)
        try volume.get()
        let actual = try SpeakerVolume(device: device)
        guard actual.previousLevel == previousLevel, actual.previousMute == previousMute else {
            throw ProbeError("原本的音量或靜音狀態未成功恢復。")
        }
    }

    private static func read<T>(_ device: Device, _ selector: AudioObjectPropertySelector, initial: T) throws -> T {
        var address = property(selector, scope: kAudioObjectPropertyScopeOutput)
        var value = initial
        try withUnsafeMutableBytes(of: &value) { bytes in
            var size = UInt32(bytes.count)
            try check(AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, bytes.baseAddress!),
                      "讀取內建揚聲器的音量或靜音狀態")
        }
        return value
    }

    private func write<T>(_ selector: AudioObjectPropertySelector, _ value: T) throws {
        var address = property(selector, scope: kAudioObjectPropertyScopeOutput)
        try withUnsafeBytes(of: value) { bytes in
            try check(AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(bytes.count), bytes.baseAddress!),
                      "設定內建揚聲器的音量或靜音狀態")
        }
    }
}

private func property(_ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func check(_ status: OSStatus, _ action: String) throws {
    if status != noErr { throw ProbeError("\(action) failed (Core Audio \(status)).") }
}
