import Foundation
import CoreAudio
import Darwin
import RealtimeAudio

enum CaptureEvent {
    case started(inputName: String)
    case meters(mic: AudioMeter, call: AudioMeter, elapsed: Double, bytes: UInt64, inputName: String)
    case saving
    case paused(Bool, elapsed: Double)
    case saved(URL, [String])
    case warning(String)
    case failed(String)
}

/// Control, draining and disk I/O share a serial worker; HAL callbacks only fill C rings.
final class CaptureEngine: @unchecked Sendable {
    var onEvent: ((CaptureEvent)->Void)?
    private let queue=DispatchQueue(label:"ai.exique.call-recorder.capture",qos:.userInitiated)
    private var microphone: NativeCapture?
    private var application: NativeCapture?
    private var raw: RawRecording?
    private var session: CallSession?
    private var timer: DispatchSourceTimer?
    private var scratch=Array(repeating:Float(0),count:Int(NativeCapture.maximumFrames))
    private var lastCheckpoint=Date.distantPast
    private var lastHealthCheck=Date.distantPast
    private var outputDevice: AudioObjectID=0
    private var inputName="System default"
    private var processedFrames: UInt64=0
    private var totalDropped: UInt64=0
    private var testProcessIDs: [AudioObjectID]=[]
    private var stopping=false
    private var inputPreference=""
    private var clock: CaptureClock?

    private func prepare(session: CallSession) throws -> (NativeCapture,NativeCapture?) {
        var audio: NativeCapture? = session.isMicrophoneOnly ? nil : try NativeCapture.application(testProcessIDs.isEmpty ? HAL.matchingBundleIDs(session.bundleID) : [],processIDs:testProcessIDs)
        var mic=try NativeCapture.microphone(preference:inputPreference)
        try mic.start()
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval:0.1)
            guard mic.formatChanged() else { break }
            mic.stop();mic=try NativeCapture.microphone(preference:inputPreference);try mic.start()
        }
        guard !mic.formatChanged() else { throw RecorderError.message("The microphone format is still changing. Wait a moment and retry.") }
        if audio?.formatChanged() == true { audio=try NativeCapture.application(testProcessIDs.isEmpty ? HAL.matchingBundleIDs(session.bundleID) : [],processIDs:testProcessIDs) }
        try audio?.start()
        return (mic,audio)
    }
    private func discardChangedFormat(_ capture: NativeCapture?, channel: Int) throws {
        guard let capture, capture.formatChanged() else { return }
        capture.stop()
        var info=CRPacketInfo(),discarded:UInt64=0
        while scratch.withUnsafeMutableBufferPointer({ CRRingPop(capture.ring,$0.baseAddress!,NativeCapture.maximumFrames,&info) }) { discarded += UInt64(info.frames) }
        totalDropped += discarded
        raw?.manifest.droppedFrames=totalDropped
        if discarded>0 { warn("A device changed its PCM format; \(discarded) uncertain frames were discarded and the gap was preserved.") }
        else { raw?.addWarning("An audio device format changed; capture resumed.") }
        try retire(capture,channel:channel)
        if channel == 0 { microphone=nil } else { application=nil }
    }

    func start(session: CallSession, output: URL, microphonePreference: String = "", processIDs: [AudioObjectID] = [], completion: @escaping (Result<Void,Error>)->Void) {
        queue.async { [self] in
            guard self.raw == nil, self.timer == nil else { completion(.failure(RecorderError.message("A recording is already running."))); return }
            do {
                self.stopping=false;self.session=session;self.testProcessIDs=processIDs
                self.inputPreference=microphonePreference
                self.processedFrames=0;self.totalDropped=0
                let (mic,audio)=try self.prepare(session:session)
                let start=mach_absolute_time()
                self.clock=CaptureClock(start:start)
                self.raw=try RawRecording(session:session,output:output,startHost:start)
                self.microphone=mic;self.application=audio
                self.outputDevice=session.isMicrophoneOnly ? 0 : (try? HAL.defaultOutput()) ?? 0
                self.inputName=(try? HAL.string(mic.device,kAudioObjectPropertyName)) ?? "System default"
                self.lastCheckpoint=Date();self.lastHealthCheck=Date()
                let timer=DispatchSource.makeTimerSource(queue:self.queue)
                timer.schedule(deadline:.now(),repeating:.milliseconds(50),leeway:.milliseconds(5))
                timer.setEventHandler { [weak self = self] in self?.tick() }
                self.timer=timer;timer.resume()
                self.onEvent?(.started(inputName:self.inputName));completion(.success(()))
            } catch {
                self.microphone?.stop();self.application?.stop()
                self.microphone=nil;self.application=nil
                self.raw?.stopAfterFailure(error.localizedDescription,stopHost:mach_absolute_time());self.raw=nil
                completion(.failure(error))
            }
        }
    }

    private func drain(_ capture: NativeCapture?, channel: Int, until: UInt64? = nil) throws -> AudioMeter {
        guard let capture, let raw, let clock else { return .init() }
        var result=AudioMeter(),info=CRPacketInfo()
        while scratch.withUnsafeMutableBufferPointer({ CRRingPop(capture.ring,$0.baseAddress!,NativeCapture.maximumFrames,&info) }) {
            guard let slice=clock.slice(host:info.hostTime,frames:info.frames,rate:info.sampleRate,until:until) else { continue }
            info.hostTime=slice.host;info.frames=slice.frames
            let meter=try scratch.withUnsafeBufferPointer { try raw.append(channel:channel,info:info,samples:$0.baseAddress!+slice.skip) }
            result.peakDB=max(result.peakDB,meter.peakDB);result.rmsDB=max(result.rmsDB,meter.rmsDB)
            processedFrames += UInt64(info.frames)
        }
        return result
    }
    private func retire(_ capture: NativeCapture?, channel: Int, until: UInt64? = nil) throws {
        guard let capture else { return }
        capture.stop();_ = try drain(capture,channel:channel,until:until)
        let dropped=CRRingDroppedFrames(capture.ring)
        totalDropped += dropped
        raw?.manifest.droppedFrames=totalDropped
        if dropped>0 { raw?.addWarning("The \(channel == 0 ? "microphone" : "incoming") buffer dropped \(dropped) frames; the sources were retained.") }
        if CRRingTimestampFallbacks(capture.ring)>0 { raw?.addWarning("The \(channel == 0 ? "microphone" : "incoming") device used fallback timestamps for some buffers.") }
        try raw?.endSegment(channel:channel)
    }
    private func tick() {
        guard let raw, let session, let clock, clock.pausedAt == nil, !stopping else { return }
        do {
            // Never interpret queued PCM using a device's previous format after a switch.
            try discardChangedFormat(microphone,channel:0)
            try discardChangedFormat(application,channel:1)
            if microphone == nil || (!session.isMicrophoneOnly && application == nil) { try checkDevices() }
            let mic=try drain(microphone,channel:0),call=try drain(application,channel:1)
            let elapsed=clock.elapsed(at:mach_absolute_time())
            onEvent?(.meters(mic:mic,call:call,elapsed:elapsed,bytes:processedFrames*4,inputName:inputName))
            if Date().timeIntervalSince(lastCheckpoint)>=2 { try raw.checkpoint();lastCheckpoint=Date() }
            if Date().timeIntervalSince(lastHealthCheck)>=1 { try checkDevices();lastHealthCheck=Date() }
        } catch { fail(error) }
    }

    private func checkDevices() throws {
        guard let session else { return }
        let defaultMic=(try? HAL.recordingInput(preference:inputPreference).device) ?? 0
        if microphone == nil || microphone?.device != defaultMic || microphone?.formatChanged() == true {
            try retire(microphone,channel:0);microphone=nil
            if defaultMic != 0 {
                do {
                    let mic=try NativeCapture.microphone(preference:inputPreference);try mic.start();microphone=mic
                    inputName=(try? HAL.string(mic.device,kAudioObjectPropertyName)) ?? "System default"
                    raw?.addWarning("The microphone device or format changed; its new audio was placed on the same timeline.")
                    warn("Microphone changed to \(inputName). Recording continues.")
                } catch { warn(session.isMicrophoneOnly ? "Microphone unavailable. Reconnect a microphone to resume capture." : "Microphone unavailable. Incoming audio is still recording; reconnect a mic.") }
            } else { warn(session.isMicrophoneOnly ? "Microphone disconnected. Reconnect a microphone to resume capture." : "Microphone disconnected. Incoming audio is still recording.") }
        }
        if let microphone, CRRingDroppedFrames(microphone.ring)>0 { warn("The microphone writer fell behind. Captured audio is being kept for recovery.") }
        guard !session.isMicrophoneOnly else { return }
        let output=(try? HAL.defaultOutput()) ?? 0
        if application == nil || output != outputDevice || application?.formatChanged() == true {
            try retire(application,channel:1);application=nil
            do {
                let call=try NativeCapture.application(testProcessIDs.isEmpty ? HAL.matchingBundleIDs(session.bundleID) : [],processIDs:testProcessIDs)
                try call.start();application=call;outputDevice=output
                raw?.addWarning("The output device or capture format changed; incoming audio resumed on the same timeline.")
                warn("Audio output changed. Incoming capture resumed.")
            } catch { warn("Incoming capture is unavailable. Your microphone is still recording; check audio permissions or reconnect the output device.") }
        } else if testProcessIDs.isEmpty {
            try application?.updateBundleIDs(HAL.matchingBundleIDs(session.bundleID))
        }
        if let application, CRRingDroppedFrames(application.ring)>0 { warn("The call-audio writer fell behind. Captured audio is being kept for recovery.") }
    }

    private func warn(_ detail:String) {
        raw?.addWarning(detail)
        onEvent?(.warning(detail))
    }

    func setPaused(_ paused: Bool, completion: @escaping (Result<Void,Error>)->Void) {
        let requestedAt=mach_absolute_time()
        queue.async {
            guard let raw=self.raw, let session=self.session, var clock=self.clock, !self.stopping else { completion(.failure(RecorderError.message("No recording is running.")));return }
            do {
                if paused, clock.pausedAt == nil {
                    // Stop both sources and trim packets at the pause boundary.
                    try self.retire(self.microphone,channel:0,until:requestedAt)
                    try self.retire(self.application,channel:1,until:requestedAt)
                    self.microphone=nil;self.application=nil
                    clock.pause(at:requestedAt);self.clock=clock
                    try raw.checkpoint()
                } else if !paused, clock.pausedAt != nil {
                    let (mic,audio)=try self.prepare(session:session)
                    clock.resume(at:mach_absolute_time());self.clock=clock
                    self.microphone=mic;self.application=audio
                    self.outputDevice=session.isMicrophoneOnly ? 0 : (try? HAL.defaultOutput()) ?? 0
                    self.inputName=(try? HAL.string(mic.device,kAudioObjectPropertyName)) ?? "Microphone"
                }
                self.onEvent?(.paused(clock.pausedAt != nil,elapsed:clock.elapsed(at:mach_absolute_time())))
                completion(.success(()))
            } catch { if paused { self.fail(error) };completion(.failure(error)) }
        }
    }

    func stop(completion: @escaping (Result<URL,Error>)->Void) {
        let stopHost=mach_absolute_time()
        queue.async {
            guard let raw=self.raw, !self.stopping else { completion(.failure(RecorderError.message("No recording is running.")));return }
            self.stopping=true;self.timer?.cancel();self.timer=nil
            do {
                let cutoff=self.clock?.pausedAt ?? stopHost
                try self.retire(self.microphone,channel:0,until:cutoff);try self.retire(self.application,channel:1,until:cutoff)
                self.microphone=nil;self.application=nil
                try raw.finishCapture(stopHost:self.clock?.end(at:stopHost) ?? stopHost)
                self.onEvent?(.saving)
                let result=try RecordingRenderer.render(raw)
                let warnings=raw.manifest.warnings
                self.raw=nil;self.session=nil;self.clock=nil;self.stopping=false
                self.onEvent?(.saved(result,warnings));completion(.success(result))
            } catch {
                self.microphone?.stop();self.application?.stop();self.microphone=nil;self.application=nil
                raw.stopAfterFailure(error.localizedDescription,stopHost:self.clock?.end(at:stopHost) ?? stopHost)
                self.raw=nil;self.session=nil;self.stopping=false
                self.onEvent?(.failed(error.localizedDescription));completion(.failure(error))
            }
        }
    }
    private func fail(_ error: Error) {
        guard !stopping else { return }
        stopping=true;timer?.cancel();timer=nil
        microphone?.stop();application?.stop()
        try? retire(microphone,channel:0);try? retire(application,channel:1)
        microphone=nil;application=nil
        raw?.stopAfterFailure(error.localizedDescription,stopHost:clock?.end(at:mach_absolute_time()) ?? mach_absolute_time())
        raw=nil;session=nil;stopping=false
        onEvent?(.failed("\(error.localizedDescription) Captured buffers were kept; use Recover unsaved recordings."))
    }
    func recover(completion: @escaping (Result<[URL],Error>)->Void) {
        queue.async {
            guard self.raw == nil else { completion(.failure(RecorderError.message("Stop the current recording before recovering another one.")));return }
            do {
                let files=try RawRecording.recoverableSessions().map { try RecordingRenderer.render(RawRecording(recovering:$0)) }
                completion(.success(files))
            } catch { completion(.failure(error)) }
        }
    }
    func shutdown() {
        queue.sync {
            timer?.cancel();timer=nil
            microphone?.stop();application?.stop()
            try? retire(microphone,channel:0);try? retire(application,channel:1)
            microphone=nil;application=nil
            raw?.stopAfterFailure("The app closed before saving. Recording recovered from its private buffers.",stopHost:clock?.end(at:mach_absolute_time()) ?? mach_absolute_time())
            raw=nil
        }
    }
}
