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

    static func current(on node: AVAudioIONode) throws -> Device {
        guard let unit = node.audioUnit else { throw ProbeError("Audio node has no hardware unit.") }
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, &size), "Read current audio device")
        return Device(id: id)
    }

    func selectInput(on node: AVAudioInputNode) throws {
        guard let unit = node.audioUnit else { throw ProbeError("Input node has no hardware unit.") }
        var deviceID = id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)), "Select input \(name)")
    }
}

private func property(_ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func check(_ status: OSStatus, _ action: String) throws {
    if status != noErr { throw ProbeError("\(action) failed (Core Audio \(status)).") }
}
