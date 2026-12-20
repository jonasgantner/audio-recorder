import AppKit
import AVFoundation
import Combine
import CoreAudio

@MainActor final class RecorderModel: ObservableObject {
    @Published var selected=CallSession.all[0]
    @Published var busy=false
    @Published var recording=false
    @Published var paused=false
    @Published var message: String?
    private enum NoticeSource { case failure(AudioNotice.Operation),liveCapture,savedCapture }
    private var noticeSource:NoticeSource = .failure(.general)
    private var liveWarnings:[String]=[]
    private var captureDiagnostics:[String]=[]
    private var savedDiagnostics:[String]=[]
    var notice:AudioNotice? {
        guard let message else { return nil }
        switch noticeSource {
        case .failure(let operation):return .failure(message,operation:operation)
        case .liveCapture:return .capture(liveWarnings,saved:false)
        case .savedCapture:return .capture(savedDiagnostics,saved:true)
        }
    }
    func showError(_ detail:String,operation:AudioNotice.Operation = .general) {
        noticeSource = .failure(operation);message=detail
    }
    var canRetryRecording:Bool {
        guard !busy,!recording else { return false }
        if case .failure(.start)=noticeSource { return true }
        return false
    }
    func dismissNotice() { guard !recording,!busy else { return };message=nil;onStatusChange?() }
    private func clearNotice() {
        liveWarnings=[];captureDiagnostics=[];savedDiagnostics=[];message=nil
    }
    @Published var elapsed=0.0
    @Published var bytes: UInt64=0
    @Published var micHistory=Array(repeating:-96.0,count:160)
    @Published var callHistory=Array(repeating:-96.0,count:160)
    @Published var micPeak = -96.0
    @Published var callPeak = -96.0
    @Published var lastFile: URL?
    @Published var panelVisible=false
    @Published var pinned=true
    @Published var hotkeyAvailable=true
    @Published var runningApps: Set<String>=[]
    @Published private(set) var appIcons: [String:NSImage]=[:]
    @Published var phase="Ready"
    @Published var inputName="System default"
    @Published var recoverableCount=0
    @Published var inputs:[RecordingInput]=[]
    @Published private(set) var bluetoothMicrophoneSelected=false
    @Published private(set) var automaticInputName="Available microphone"
    @Published var microphonePreference=UserDefaults.standard.string(forKey:"microphonePreference") ?? "" {
        didSet { UserDefaults.standard.set(microphonePreference,forKey:"microphonePreference");refreshDefaultInput() }
    }
    let engine=CaptureEngine()
    var onStatusChange: (() -> Void)?
    var onOpenLibrary: (() -> Void)?
    var onRecordingSaved: ((URL)->Void)?
    private var observers: [NSObjectProtocol]=[]
    private var lastMicSpeech=Date()
    private var lastCallSpeech=Date()
    private var previousIconSecond = -1
    private var inputObserver: DefaultMicrophoneObserver?
    var folder: URL {
        if let path=UserDefaults.standard.string(forKey:"recordingFolder") { return URL(fileURLWithPath:path,isDirectory:true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("code/infra/recordings/data/inbox/native",isDirectory:true)
    }
    init() {
        if let name=UserDefaults.standard.string(forKey:"selectedCallApp"),let session=CallSession.all.first(where:{$0.id==name}) { selected=session }
        if let path=UserDefaults.standard.string(forKey:"lastRecording"),FileManager.default.fileExists(atPath:path) { lastFile=URL(fileURLWithPath:path) }
        engine.onEvent={ [weak self] event in Task { @MainActor in self?.handle(event) } }
        updateRunningApps();refreshRecovery();refreshDefaultInput()
        inputObserver=DefaultMicrophoneObserver { [weak self] in
            Task { @MainActor in self?.refreshDefaultInput() }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification,NSWorkspace.didTerminateApplicationNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName:name,object:nil,queue:.main){ [weak self] _ in Task { @MainActor in self?.updateRunningApps() } })
        }
    }
    var timeText: String {
        let s=max(0,Int(elapsed))
        return s>=3600 ? String(format:"%d:%02d:%02d",s/3600,s/60%60,s%60) : String(format:"%02d:%02d",s/60,s%60)
    }
    var canRun: Bool { !busy }
    var quietNotice: String? {
        guard recording,!paused,elapsed>30 else { return nil }
        if selected.isMicrophoneOnly { return Date().timeIntervalSince(lastMicSpeech)>30 ? "Waiting for microphone sound." : nil }
        if Date().timeIntervalSince(lastMicSpeech)>30 && Date().timeIntervalSince(lastCallSpeech)>30 { return "Waiting for sound." }
        if Date().timeIntervalSince(lastCallSpeech)>30 { return "Waiting for app sound." }
        if Date().timeIntervalSince(lastMicSpeech)>30 { return "Waiting for microphone sound." }
        return nil
    }
    func opened() { panelVisible=true;updateRunningApps();refreshRecovery();refreshDefaultInput() }
    func closed() { panelVisible=false }
    func updateRunningApps() {
        runningApps=Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var icons:[String:NSImage]=[:]
        for session in CallSession.all {
            if let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:session.bundleID) {
                icons[session.bundleID]=NSWorkspace.shared.icon(forFile:url.path)
            }
        }
        appIcons=icons
    }
    private func refreshDefaultInput() {
        inputs=HAL.inputs()
        automaticInputName=(try? HAL.recordingInput().name) ?? "Available microphone"
        bluetoothMicrophoneSelected=(try? HAL.recordingInput(preference:microphonePreference).bluetooth) ?? false
        guard !recording else { return }
        inputName=(try? HAL.recordingInput(preference:microphonePreference).name) ?? "Microphone disconnected"
    }
    func appIsRunning(_ session:CallSession)->Bool { session.isMicrophoneOnly || runningApps.contains(session.bundleID) }
    func select(_ session:CallSession) {
        guard !busy,!recording else { return }
        selected=session;UserDefaults.standard.set(session.id,forKey:"selectedCallApp")
        clearNotice();phase="Ready"
        micHistory=Array(repeating:-96,count:160);callHistory=micHistory;micPeak = -96;callPeak = -96
        onStatusChange?()
    }
    func openCallApp(_ session:CallSession) {
        guard let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:session.bundleID) else { showError("\(session.id) is not installed.",operation:.start);return }
        NSWorkspace.shared.openApplication(at:url,configuration:.init()){ _,_ in }
    }
    func run(_ session:CallSession) {
        guard !busy else { return }
        if recording { if selected==session { Task { try? await stop() } };return }
        guard appIsRunning(session) else { openCallApp(session);return }
        select(session);busy=true;message=nil;phase="Preparing audio…";onStatusChange?()
        Task {
            do {
                let allowed:Bool
                switch AVCaptureDevice.authorizationStatus(for:.audio) {
                case .authorized:allowed=true
                case .notDetermined:allowed=await AVCaptureDevice.requestAccess(for:.audio)
                default:allowed=false
                }
                guard allowed else { throw RecorderError.message("Allow Audio Recorder’s Microphone permission in System Settings → Privacy & Security, then retry.") }
                try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in
                    engine.start(session:session,output:folder,microphonePreference:microphonePreference){ continuation.resume(with:$0) }
                }
                busy=false;onStatusChange?()
            } catch { busy=false;recording=false;paused=false;phase="Ready";showError(error.localizedDescription,operation:.start);refreshRecovery();onStatusChange?() }
        }
    }
    func shortcut() { run(selected) }
    func retry() { run(selected) }
    func togglePause() {
        guard recording,!busy else { return }
        busy=true;let next = !paused;onStatusChange?()
        Task {
            do {
                try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in engine.setPaused(next){continuation.resume(with:$0)} }
                paused=next;phase=next ? "Paused":"Recording";busy=false;onStatusChange?()
            } catch { busy=false;showError(error.localizedDescription,operation:next ? .pause:.resume);onStatusChange?() }
        }
    }
    private func stop() async throws {
        guard recording,!busy else { return }
        busy=true;phase="Saving…";onStatusChange?()
        do {
            let _:URL=try await withCheckedThrowingContinuation { continuation in engine.stop { continuation.resume(with:$0) } }
            busy=false;refreshRecovery();onStatusChange?()
        } catch { busy=false;recording=false;paused=false;showError(error.localizedDescription,operation:.save);refreshRecovery();onStatusChange?();throw error }
    }
    func stopForQuit() async throws { try await stop() }
    func handle(_ event:CaptureEvent) {
        switch event {
        case .started(let input):
            clearNotice()
            recording=true;paused=false;inputName=input;phase="Recording";elapsed=0;bytes=0
            lastMicSpeech=Date();lastCallSpeech=Date();previousIconSecond = -1;onStatusChange?()
        case .meters(let mic,let call,let duration,let bytes,let input):
            elapsed=duration;self.bytes=bytes;inputName=input;micPeak=mic.peakDB;callPeak=call.peakDB
            micHistory.removeFirst();micHistory.append(mic.peakDB);callHistory.removeFirst();callHistory.append(call.peakDB)
            if mic.peakDB > -50 { lastMicSpeech=Date() };if call.peakDB > -50 { lastCallSpeech=Date() }
            if Int(duration) != previousIconSecond { previousIconSecond=Int(duration);onStatusChange?() }
        case .paused(let paused,let elapsed):
            self.paused=paused;self.elapsed=elapsed;phase=paused ? "Paused":"Recording"
            if !paused { lastMicSpeech=Date();lastCallSpeech=Date() };onStatusChange?()
        case .saving:recording=false;paused=false;phase="Saving…";onStatusChange?()
        case .saved(let file,let warnings):
            savedDiagnostics=AudioNotice.unique(warnings+captureDiagnostics);noticeSource = .savedCapture
            recording=false;lastFile=file;phase="Saved";message=savedDiagnostics.isEmpty ? nil:savedDiagnostics.joined(separator:"\n")
            refreshDefaultInput()
            UserDefaults.standard.set(file.path,forKey:"lastRecording");onStatusChange?()
            onRecordingSaved?(file)
        case .warning(let text):
            captureDiagnostics=AudioNotice.unique(captureDiagnostics+[text])
            if text.hasPrefix("Microphone changed to ") {
                liveWarnings.removeAll { $0.hasPrefix("Microphone unavailable.") || $0.hasPrefix("Microphone disconnected.") }
            } else if text.hasPrefix("Audio output changed.") {
                liveWarnings.removeAll { $0.hasPrefix("Incoming capture is unavailable.") }
            }
            liveWarnings=AudioNotice.unique(liveWarnings+[text]);noticeSource = .liveCapture;message=text;onStatusChange?()
        case .failed(let text):
            let operation:AudioNotice.Operation=phase.hasPrefix("Saving") ? .save:(recording ? .recording:.start)
            recording=false;paused=false;busy=false;phase="Ready";showError(text,operation:operation);refreshRecovery();refreshDefaultInput();onStatusChange?()
        }
    }
    func refreshRecovery() { recoverableCount=RawRecording.recoverableSessions().count }
    func recover() {
        guard !recording,!busy else { return };busy=true;message=nil;phase="Recovering…";onStatusChange?()
        engine.recover { [weak self] result in Task { @MainActor in
            guard let self else { return };self.busy=false
            switch result {
            case .success(let files):self.lastFile=files.last;self.phase="Saved";self.message=nil
            case .failure(let error):self.phase="Ready";self.showError(error.localizedDescription,operation:.recovery)
            }
            self.refreshRecovery();self.onStatusChange?()
        } }
    }
    func chooseFolder() {
        guard !recording,!busy else { return }
        let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.canCreateDirectories=true;panel.prompt="Save recordings here"
        panel.directoryURL=folder
        if panel.runModal() == .OK,let url=panel.url { UserDefaults.standard.set(url.path,forKey:"recordingFolder") }
    }
    func showAudioPrivacy(_ permission:AudioNotice.Permission = .systemAudio) {
        let section=permission == .microphone ? "Privacy_Microphone":"Privacy_AudioCapture"
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?\(section)") { NSWorkspace.shared.open(url) }
    }
    func revealRecordings() {
        onOpenLibrary?()
    }
}
