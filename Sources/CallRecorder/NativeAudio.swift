import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import RealtimeAudio

enum RecorderError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Device metadata only: this observer never opens a microphone stream.
final class DefaultMicrophoneObserver {
    private let listener: AudioObjectPropertyListenerBlock
    private var address=HAL.address(kAudioHardwarePropertyDefaultInputDevice)
    private let queue=DispatchQueue.main
    private var installed=false
    init(onChange: @escaping () -> Void) {
        listener={ _,_ in onChange() }
        installed=AudioObjectAddPropertyListenerBlock(HAL.system,&address,queue,listener)==noErr
    }
    deinit {
        if installed { AudioObjectRemovePropertyListenerBlock(HAL.system,&address,queue,listener) }
    }
}

struct CallSession: Identifiable, Equatable, Codable {
    let id: String
    let bundleID: String
    let symbol: String
    var microphoneOnly: Bool? = nil
    var isMicrophoneOnly: Bool { microphoneOnly == true }
    static let microphone = Self(id: "Microphone only", bundleID: "com.apple.VoiceMemos", symbol: "waveform", microphoneOnly: true)
    static let all = [
        Self(id: "Discord", bundleID: "com.hnc.Discord", symbol: "bubble.left.and.bubble.right.fill"),
        Self(id: "Phone", bundleID: "com.apple.mobilephone", symbol: "phone.fill"),
        Self(id: "WhatsApp", bundleID: "net.whatsapp.WhatsApp", symbol: "message.fill"),
        microphone
    ]
}

struct RecordingInput: Identifiable, Equatable {
    let device: AudioObjectID
    let id: String
    let name: String
    let transport: UInt32
    var bluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    var builtIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw RecorderError.message("\(operation) failed (\(status)). Check microphone and system audio permissions in Privacy & Security.") }
    }
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
        var result = initial, property = address(selector, scope), size = UInt32(MemoryLayout<T>.size)
        try withUnsafeMutablePointer(to: &result) { try check(AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0), "Read audio device") }
        return result
    }
    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        var result: Unmanaged<CFString>?, property = address(selector), size = UInt32(MemoryLayout<CFString>.size)
        try check(AudioObjectGetPropertyData(object, &property, 0, nil, &size, &result), "Read audio device name")
        guard let result else { throw RecorderError.message("The audio device did not provide a name.") }
        return result.takeRetainedValue() as String
    }
    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
        var property = address(selector, scope), size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size), "Read audio device list")
        if size == 0 { return [] }
        var result = Array(repeating: AudioObjectID(0), count: Int(size)/MemoryLayout<AudioObjectID>.size)
        try result.withUnsafeMutableBytes { try check(AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!), "Read audio devices") }
        return result
    }
    static func defaultInput() throws -> AudioObjectID { try value(system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioObjectID(0)) }
    static func defaultOutput() throws -> AudioObjectID { try value(system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0)) }
    static func inputs() -> [RecordingInput] {
        ((try? objects(system,kAudioHardwarePropertyDevices)) ?? []).compactMap { device in
            guard let streams=try? objects(device,kAudioDevicePropertyStreams,scope:kAudioObjectPropertyScopeInput), !streams.isEmpty,
                  let uid=try? string(device,kAudioDevicePropertyDeviceUID),let name=try? string(device,kAudioObjectPropertyName),
                  !name.hasPrefix("Audio Recorder private"),!name.hasPrefix("Call Recorder private") else { return nil }
            let transport=(try? value(device,kAudioDevicePropertyTransportType,initial:UInt32(0))) ?? 0
            return RecordingInput(device:device,id:uid,name:name,transport:transport)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    /// App-local input choice: never changes the Mac's default input or output.
    static func recordingInput(preference: String = "") throws -> RecordingInput {
        try selectRecordingInput(devices:inputs(),systemInput:(try? defaultInput()) ?? 0,preference:preference)
    }
    static func selectRecordingInput(devices:[RecordingInput],systemInput:AudioObjectID,preference:String = "") throws -> RecordingInput {
        if preference == "system" {
            if let input=devices.first(where:{$0.device==systemInput}) { return input }
        } else if !preference.isEmpty {
            if let input=devices.first(where:{$0.id==preference}) { return input }
            throw RecorderError.message("The selected microphone is disconnected. Reconnect it or choose another microphone.")
        } else {
            if let input=devices.first(where:{$0.device==systemInput && !$0.bluetooth && $0.transport != kAudioDeviceTransportTypeAggregate}) { return input }
            if let input=devices.first(where:{$0.builtIn}) ?? devices.first(where:{!$0.bluetooth && $0.transport != kAudioDeviceTransportTypeAggregate}) { return input }
        }
        if let input=devices.first(where:{$0.device==systemInput}) { return input }
        throw RecorderError.message("Connect a microphone to record audio.")
    }
    static func inputFormat(_ device: AudioObjectID) throws -> AudioStreamBasicDescription {
        try value(device, kAudioDevicePropertyStreamFormat, initial: AudioStreamBasicDescription(), scope: kAudioObjectPropertyScopeInput)
    }
    static func outputFormat(_ device: AudioObjectID) throws -> AudioStreamBasicDescription {
        try value(device, kAudioDevicePropertyStreamFormat, initial: AudioStreamBasicDescription(), scope: kAudioObjectPropertyScopeOutput)
    }
    static func processObject(pid: pid_t) throws -> AudioObjectID {
        var process = AudioObjectID(0), pid = pid, property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process), "Find audio process")
        return process
    }
    static func matchingBundleIDs(_ bundle: String) -> [String] {
        let objects = (try? objects(system, kAudioHardwarePropertyProcessObjectList)) ?? []
        let found = objects.compactMap { try? string($0, kAudioProcessPropertyBundleID) }
        return Array(Set([bundle] + found.filter { $0 == bundle || $0.hasPrefix(bundle + ".") })).sorted()
    }
    static func sameFormat(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate && a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags && a.mChannelsPerFrame == b.mChannelsPerFrame && a.mBitsPerChannel == b.mBitsPerChannel && a.mBytesPerFrame == b.mBytesPerFrame
    }
    static func validatePCM(_ format: AudioStreamBasicDescription) throws {
        let floating = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let signed = format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let storage = planar ? format.mBytesPerFrame : format.mBytesPerFrame / max(1, format.mChannelsPerFrame)
        let supported = floating ? ([32,64].contains(format.mBitsPerChannel) && storage*8 == format.mBitsPerChannel) :
            (signed && [16,24,32].contains(format.mBitsPerChannel) && [2,3,4].contains(storage) && storage*8 >= format.mBitsPerChannel)
        guard format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate >= 8_000, format.mSampleRate <= 192_000,
              format.mChannelsPerFrame > 0, format.mBytesPerFrame > 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              supported, planar || storage*format.mChannelsPerFrame == format.mBytesPerFrame else {
            throw RecorderError.message("The audio device returned an unsupported PCM format.")
        }
    }
}

/// Owns a single HAL device IOProc. Its complete real-time callback is implemented in C:
/// no Swift/Objective-C calls, locks, allocations, file I/O or UI work occur there.
final class NativeCapture {
    static let maximumFrames: UInt32 = 16_384
    let device: AudioObjectID
    let format: AudioStreamBasicDescription
    let ring: OpaquePointer
    private let context: OpaquePointer
    private var ioProc: AudioDeviceIOProcID?
    private(set) var started = false
    private var tap = AudioObjectID(0)
    private var aggregate = AudioObjectID(0)
    private var description: CATapDescription?
    private(set) var capturedBundleIDs: [String] = []

    private init(device: AudioObjectID, format: AudioStreamBasicDescription, firstChannelOnly: Bool) throws {
        try HAL.validatePCM(format)
        self.device = device; self.format = format
        guard let ring = CRRingCreate(128, Self.maximumFrames) else { throw RecorderError.message("Could not allocate audio capture buffers.") }
        guard let context = CRCaptureContextCreate(ring, format, firstChannelOnly) else { CRRingDestroy(ring); throw RecorderError.message("Could not allocate audio capture state.") }
        self.ring = ring; self.context = context
        do { try HAL.check(AudioDeviceCreateIOProcID(device, CRCaptureIOProc, UnsafeMutableRawPointer(context), &ioProc), "Prepare audio capture") }
        catch { CRCaptureContextDestroy(context); CRRingDestroy(ring); throw error }
    }

    static func microphone(preference: String = "") throws -> NativeCapture {
        let device = try HAL.recordingInput(preference:preference).device
        return try Self(device: device, format: HAL.inputFormat(device), firstChannelOnly: true)
    }

    static func application(_ bundleIDs: [String], processIDs: [AudioObjectID] = []) throws -> NativeCapture {
        // Inclusive selection only. An empty app is never replaced by a system-wide tap.
        guard !bundleIDs.isEmpty || !processIDs.isEmpty else { throw RecorderError.message("Choose an application to capture.") }
        let description = CATapDescription(monoMixdownOfProcesses: processIDs)
        description.uuid = UUID(); description.name = "Audio Recorder incoming audio"
        description.isPrivate = true; description.isExclusive = false
        description.isProcessRestoreEnabled = true
        description.bundleIDs = bundleIDs
        description.muteBehavior = .unmuted
        var tap: AudioObjectID = 0, aggregate: AudioObjectID = 0
        try HAL.check(AudioHardwareCreateProcessTap(description, &tap), "Create application audio tap")
        do {
            let format = try HAL.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
            // No physical input sub-device belongs to this aggregate. This prevents a
            // duplex headset microphone from leaking into the incoming-call channel.
            let definition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Audio Recorder private input",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]
            ]
            try HAL.check(AudioHardwareCreateAggregateDevice(definition as CFDictionary, &aggregate), "Create private audio device")
            let streamIDs = try HAL.objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            guard streamIDs.count == 1 else { throw RecorderError.message("The application tap returned unexpected input streams; capture was stopped to preserve channel separation.") }
            let capture = try Self(device: aggregate, format: format, firstChannelOnly: false)
            capture.tap = tap; capture.aggregate = aggregate; capture.description = description
            capture.capturedBundleIDs = bundleIDs
            return capture
        } catch {
            if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
    }

    func updateBundleIDs(_ bundleIDs: [String]) throws {
        guard let description, tap != 0, bundleIDs != capturedBundleIDs else { return }
        description.bundleIDs = bundleIDs
        var value: UnsafeMutableRawPointer? = Unmanaged.passUnretained(description).toOpaque()
        var address = HAL.address(kAudioTapPropertyDescription)
        try HAL.check(AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size), &value), "Refresh application audio selection")
        capturedBundleIDs = bundleIDs
    }

    func start() throws {
        guard let ioProc else { throw RecorderError.message("Audio capture is not prepared.") }
        try HAL.check(AudioDeviceStart(device, ioProc), "Start audio capture")
        started = true
    }
    func stop() {
        if started, let ioProc { AudioDeviceStop(device, ioProc); started = false }
        if let ioProc { AudioDeviceDestroyIOProcID(device, ioProc); self.ioProc = nil }
    }
    func formatChanged() -> Bool {
        let current = tap == 0 ? try? HAL.inputFormat(device) : try? HAL.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        return current.map { !HAL.sameFormat($0, format) } ?? true
    }
    deinit {
        stop()
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        CRCaptureContextDestroy(context); CRRingDestroy(ring)
    }
}

struct AudioMeter {
    var peakDB: Double = -96
    var rmsDB: Double = -96
    static func db(_ level: Double) -> Double { level > 0 && level.isFinite ? max(-96, 20 * log10(level)) : -96 }
    static func height(db: Double) -> Double { max(0.035, min(1, (db + 60) / 60)) }
}
