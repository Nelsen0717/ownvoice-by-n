import AppKit
import CoreAudio

/// 口述時把其他聲音先靜音，說完再恢復。只動預設輸出裝置的靜音旗標；
/// 裝置不支援靜音時改用音量歸零，結束時放回原本的值。
@MainActor
final class OutputMute {
    private var device: AudioDeviceID?
    private var restoreMute: UInt32?
    private var restoreVolume: Float32?
    var engaged: Bool { device != nil }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != 0 else { return nil }
        return device
    }

    func engage() {
        guard device == nil, let target = Self.defaultOutputDevice() else { return }
        var mute = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var settable = DarwinBoolean(false)
        if AudioObjectHasProperty(target, &mute), AudioObjectIsPropertySettable(target, &mute, &settable) == noErr, settable.boolValue {
            var current = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(target, &mute, 0, nil, &size, &current) == noErr else { return }
            var on = UInt32(1)
            guard AudioObjectSetPropertyData(target, &mute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &on) == noErr else { return }
            device = target; restoreMute = current; restoreVolume = nil
            return
        }
        var volume = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(target, &volume), AudioObjectIsPropertySettable(target, &volume, &settable) == noErr, settable.boolValue {
            var current = Float32(0), size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(target, &volume, 0, nil, &size, &current) == noErr else { return }
            var zero = Float32(0)
            guard AudioObjectSetPropertyData(target, &volume, 0, nil, UInt32(MemoryLayout<Float32>.size), &zero) == noErr else { return }
            device = target; restoreVolume = current; restoreMute = nil
        }
    }

    func release() {
        guard let target = device else { return }
        if var value = restoreMute {
            var mute = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            AudioObjectSetPropertyData(target, &mute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        }
        if var value = restoreVolume {
            var volume = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            AudioObjectSetPropertyData(target, &volume, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        }
        device = nil; restoreMute = nil; restoreVolume = nil
    }
}

/// 很輕的提示音：開始、結束、已貼入。檔案隨 App 附帶，找不到就安靜。
@MainActor
final class VoiceSounds {
    enum Cue: String { case start, stop, done }
    private var players: [Cue: NSSound] = [:]
    var enabled = true
    init(resourceDirectory: URL? = Bundle.main.resourceURL) {
        for cue in [Cue.start, .stop, .done] {
            guard let url = resourceDirectory?.appendingPathComponent("\(cue.rawValue).wav"),
                  let sound = NSSound(contentsOf: url, byReference: true) else { continue }
            sound.volume = cue == .done ? 0.45 : 0.6
            players[cue] = sound
        }
    }
    var available: Bool { !players.isEmpty }
    func play(_ cue: Cue) {
        guard enabled, let sound = players[cue] else { return }
        if sound.isPlaying { sound.stop() }
        sound.play()
    }
}
