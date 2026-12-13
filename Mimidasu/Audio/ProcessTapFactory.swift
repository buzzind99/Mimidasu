import CoreAudio
import Foundation

/// Static construction and teardown of the Core Audio objects behind
/// `SystemAudioCapture`: a global process tap — the whole system mix, minus
/// excluded processes — attached as the sole input of a private aggregate
/// device. Excluded from unit tests: every call talks to the audio HAL.
enum ProcessTapFactory {

    /// A created tap: its HAL object ID plus the UID needed to attach it to
    /// an aggregate device.
    struct Tap {
        let objectID: AudioObjectID
        let uid: String
    }

    /// Creates a stereo global tap with playback left unmuted — audio is
    /// captured by the tap and still reaches the speakers.
    static func createTap(
        excluding excludedProcesses: [NSNumber]
    ) throws(CaptureError) -> Tap {
        // `initStereoGlobalTapButExcludeProcesses:` is public API — declared in
        // CoreAudio's CATapDescription.h. The leading `__` is only the Clang
        // importer's raw form for an `NS_REFINED_FOR_SWIFT` initializer, not
        // private SPI. Creating the tap cannot be refused by TCC, so a
        // non-zero status here is a setup failure, not a permission denial.
        let description = CATapDescription(
            __stereoGlobalTapButExcludeProcesses: excludedProcesses
        )
        description.name = "Mimidasu system audio tap"
        description.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            throw CaptureError.setupFailed("AudioHardwareCreateProcessTap: \(status)")
        }
        do {
            let uid = try tapUID(of: tapID)
            return Tap(objectID: tapID, uid: uid)
        } catch {
            destroyTap(tapID)
            throw error
        }
    }

    static func destroyTap(_ id: AudioObjectID) {
        guard id != kAudioObjectUnknown else { return }
        AudioHardwareDestroyProcessTap(id)
    }

    /// Reads one global/main-scope HAL property into a fresh value and
    /// reports the raw status beside it. The non-throwing core: the pid
    /// qualifier case reads through it inside `withUnsafeMutableBytes`,
    /// where a throwing closure would have to cross a rethrows boundary.
    private static func fetchProperty<T>(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        qualifier: UnsafeMutableRawPointer? = nil,
        qualifierSize: UInt32 = 0,
        initialValue: T
    ) -> (status: OSStatus, value: T) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = initialValue
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { valuePtr in
            AudioObjectGetPropertyData(object, &address, qualifierSize, qualifier, &size, valuePtr)
        }
        return (status, value)
    }

    /// `fetchProperty` as a throwing read: fails when the HAL reports an
    /// error or `validate` rejects the value read.
    private static func getProperty<T>(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        failure: String,
        initialValue: T,
        validate: (T) -> Bool = { _ in true }
    ) throws(CaptureError) -> T {
        let fetched = fetchProperty(object: object, selector: selector, initialValue: initialValue)
        guard fetched.status == noErr, validate(fetched.value) else {
            throw CaptureError.setupFailed("\(failure): \(fetched.status)")
        }
        return fetched.value
    }

    /// Mimidasu's own HAL process object, for exclusion from the global tap.
    static func currentProcessObject() throws(CaptureError) -> AudioObjectID {
        var pid = getpid()
        let fetched: (status: OSStatus, value: AudioObjectID) = withUnsafeMutableBytes(of: &pid) { qualifier in
            fetchProperty(
                object: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                qualifier: qualifier.baseAddress,
                qualifierSize: UInt32(MemoryLayout<pid_t>.size),
                initialValue: AudioObjectID(kAudioObjectUnknown)
            )
        }
        guard fetched.status == noErr, fetched.value != kAudioObjectUnknown else {
            throw CaptureError.setupFailed("own process lookup: \(fetched.status)")
        }
        return fetched.value
    }

    /// The tap's `CFString` UID, needed to attach it to an aggregate device.
    private static func tapUID(of tapID: AudioObjectID) throws(CaptureError) -> String {
        let fetched = fetchProperty(
            object: tapID,
            selector: kAudioTapPropertyUID,
            initialValue: Unmanaged<CFString>?.none
        )
        guard fetched.status == noErr, let ref = fetched.value else {
            throw CaptureError.setupFailed("tap UID: \(fetched.status)")
        }
        // kAudioTapPropertyUID returns a CFString the caller owns (+1), so
        // `takeRetainedValue` is the balanced release.
        return ref.takeRetainedValue() as String
    }

    /// The tap's stream format — the system mix's native ASBD.
    static func tapFormat(of tapID: AudioObjectID) throws(CaptureError) -> AudioStreamBasicDescription {
        try getProperty(
            object: tapID,
            selector: kAudioTapPropertyFormat,
            failure: "tap format",
            initialValue: AudioStreamBasicDescription()
        )
    }

    /// Private aggregate device with the tap as its only input; IO never
    /// reaches other apps, and `tapautostart` runs IO whenever the tapped
    /// mix produces audio.
    static func createAggregateDevice(for tap: Tap) throws(CaptureError) -> AudioDeviceID {
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mimidasu System Audio Capture",
            kAudioAggregateDeviceUIDKey: "mimidasu.capture.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uid]]
        ]
        var deviceID = AudioDeviceID(0)
        let status = AudioHardwareCreateAggregateDevice(
            composition as CFDictionary, &deviceID
        )
        guard status == noErr, deviceID != 0 else {
            throw CaptureError.setupFailed("AudioHardwareCreateAggregateDevice: \(status)")
        }
        return deviceID
    }
}
