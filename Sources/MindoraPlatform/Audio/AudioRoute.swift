import CoreAudio
import Foundation

/// Where Mindora's sounds come out (B1 review): an earcon may play during a meeting's capture only
/// when you alone hear it, so the recording and the call never pick it up.
public enum AudioRoute {
    /// True for wired headphones on the Mac's own jack, and for Bluetooth that says it's headphones
    /// or a headset; false for the built-in speakers, Bluetooth speakers and car audio, displays,
    /// AirPlay, USB and anything that doesn't say (B4 review: a Bluetooth speaker is still a speaker).
    public static func isPrivateListening() -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        let transport = read(device, kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal) ?? 0
        if transport == kAudioDeviceTransportTypeBuiltIn {
            // 'hdpn': the headphone jack is in use.
            return read(device, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput) == 0x6864_706E
        }
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            guard let stream = firstOutputStream(of: device) else { return false }
            let terminal = read(stream, kAudioStreamPropertyTerminalType, scope: kAudioObjectPropertyScopeGlobal) ?? 0
            return terminal == kAudioStreamTerminalTypeHeadphones || terminal == kAudioStreamTerminalTypeHeadsetMicrophone
        }
        return false
    }

    private static func firstOutputStream(of device: AudioObjectID) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return nil
        }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams) == noErr else { return nil }
        return streams.first
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        let id: UInt32? = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        guard let id, id != kAudioObjectUnknown else { return nil }
        return id
    }

    private static func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
