// Mute microphone (1.1.4.1, companion build 8): Sparehost's toolbar button and `sparehost set NAME mute on|off`.
// Apple's sound device is fixed when a virtual Mac starts (Sparehost can't remove or silence it while it runs), so the
// mute happens in here: the virtual Mac's microphone (its default input) is muted, and its input volume set to 0 where
// it has one, so every app inside hears silence at once. While muted it looks every second and mutes again if an app or
// macOS turned it back up (meeting apps set the microphone level by themselves) or picked another input.
//
// Sparehost starts every virtual Mac with its microphone on. So after the virtual Mac restarts, the companion turns it
// back on as it was; when only the companion restarts (it updated itself), the mute stays.
import CoreAudio
import Darwin
import Foundation
import TerminalMacCore

@MainActor
enum MicMute {
    /// The boot (kern.boottime) during which Sparehost muted it; absent while the microphone is on.
    private static let bootKey = "micMutedInBoot"
    /// The input volume before the mute, to put back.
    private static let volumeKey = "micVolumeBeforeMute"
    private static var watch: Timer?

    static var isMuted: Bool { UserDefaults.standard.object(forKey: bootKey) != nil }

    static func set(_ mute: Bool) throws {
        if mute {
            guard silence() else { throw Failure("This virtual Mac has no microphone to mute (no sound input in it).") }
            UserDefaults.standard.set(bootTime(), forKey: bootKey)
            startWatching()
        } else {
            watch?.invalidate(); watch = nil
            restore()
            UserDefaults.standard.removeObject(forKey: bootKey)
        }
    }

    /// At launch: mute again if Sparehost muted it during this boot, or put it back after a restart.
    static func resume() {
        guard let boot = UserDefaults.standard.object(forKey: bootKey) as? Int else { return }
        if boot == bootTime() {
            _ = silence(); startWatching()
            say("microphone: still muted (Sparehost muted it before the companion restarted)")
        } else {
            restore()
            UserDefaults.standard.removeObject(forKey: bootKey)
            say("microphone: on again after a restart (Sparehost starts every virtual Mac with it on)")
        }
    }

    private static func startWatching() {
        guard watch == nil else { return }
        watch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { _ = silence() }
        }
    }

    /// Mutes the default input and turns its volume to 0. false when there is no input that can be silenced.
    private static func silence() -> Bool {
        guard let device = defaultInput() else { return false }
        var done = false
        let mute = address(kAudioDevicePropertyMute)
        if settable(device, mute) {
            if read(device, mute, UInt32(0)) != 1 { _ = write(device, mute, UInt32(1)) }
            done = true
        }
        for element in volumeElements(device) {
            let volume = address(kAudioDevicePropertyVolumeScalar, element: element)
            if let level = read(device, volume, Float32(0)), level > 0 {
                if UserDefaults.standard.object(forKey: volumeKey) == nil { UserDefaults.standard.set(level, forKey: volumeKey) }
                _ = write(device, volume, Float32(0))
            }
            done = true
        }
        return done
    }

    /// Unmutes the default input and puts its volume back.
    private static func restore() {
        defer { UserDefaults.standard.removeObject(forKey: volumeKey) }
        guard let device = defaultInput() else { return }
        let mute = address(kAudioDevicePropertyMute)
        if settable(device, mute) { _ = write(device, mute, UInt32(0)) }
        let before = UserDefaults.standard.object(forKey: volumeKey) as? Float ?? 1
        for element in volumeElements(device) {
            let volume = address(kAudioDevicePropertyVolumeScalar, element: element)
            if read(device, volume, Float32(0)) == 0 { _ = write(device, volume, Float32(before)) }
        }
    }

    // MARK: Core Audio

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeInput,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func defaultInput() -> AudioDeviceID? {
        var where_ = address(kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &where_, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func settable(_ device: AudioDeviceID, _ property: AudioObjectPropertyAddress) -> Bool {
        var property = property
        guard AudioObjectHasProperty(device, &property) else { return false }
        var can: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &property, &can) == noErr && can.boolValue
    }

    /// The volume controls of the input: the whole device's, or each channel's when it has none.
    private static func volumeElements(_ device: AudioDeviceID) -> [AudioObjectPropertyElement] {
        if settable(device, address(kAudioDevicePropertyVolumeScalar)) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { settable(device, address(kAudioDevicePropertyVolumeScalar, element: $0)) }
    }

    private static func read<T>(_ device: AudioDeviceID, _ property: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var property = property
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func write<T>(_ device: AudioDeviceID, _ property: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var property = property
        var value = value
        return AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }

    private static func bootTime() -> Int {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        var name = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&name, 2, &boot, &size, nil, 0) == 0 else { return 0 }
        return Int(boot.tv_sec)
    }
}
