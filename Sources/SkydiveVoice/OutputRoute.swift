import CoreAudio
import Foundation

/// Идентификатор живёт только в памяти наблюдателя текущего сеанса.
struct OutputRoute: Equatable {
    let uid: String
    let headphones: Bool

    func allows(_ next: Self) -> Bool {
        next.headphones || (next.uid == uid && !headphones)
    }

    static func current() -> Self? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let device = word(system, kAudioHardwarePropertyDefaultOutputDevice), device != 0 else { return nil }
        var key = property(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &uid) == noErr,
              let uid else { return nil }
        let value = uid.takeRetainedValue() as String
        guard !value.isEmpty else { return nil }
        return Self(uid: value, headphones: isHeadphones(device))
    }

    private static func isHeadphones(_ device: AudioObjectID) -> Bool {
        var key = property(kAudioDevicePropertyStreams)
        key.mScope = kAudioDevicePropertyScopeOutput
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioStreamID>.stride)
        guard AudioObjectGetPropertyDataSize(device, &key, 0, nil, &size) == noErr,
              size > 0, size <= 32 * stride, size % stride == 0 else { return false }
        var streams = [AudioStreamID](repeating: 0, count: Int(size / stride))
        let result = streams.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(device, &key, 0, nil, &size, $0.baseAddress!)
        }
        return result == noErr && streams.allSatisfy {
            word($0, kAudioStreamPropertyTerminalType) == kAudioStreamTerminalTypeHeadphones
        }
    }

    private static func word(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var key = property(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(object, &key, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
