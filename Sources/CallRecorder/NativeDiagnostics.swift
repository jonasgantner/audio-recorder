import AppKit
import AVFoundation
import RealtimeAudio

/// Opt-in local hardware verification. Normal launches never create test audio.
enum NativeDiagnostics {
    static var engine:CaptureEngine?
    static var fixture:AVAudioEngine?
    static var player:AVAudioPlayerNode?
    static var lastProgress = -1
    @MainActor static func reportUI(button:NSStatusBarButton,model:RecorderModel,panel:NSPanel) {
        guard let path=option("--ui-report") ?? UserDefaults.standard.string(forKey:"diagnosticsReport") else { return }
        var report:[String:Any]=["title":button.attributedTitle.string,"recording":model.recording,"paused":model.paused,"elapsed":model.timeText,"microphone":model.inputName,"panelVisible":panel.isVisible,"panelHeight":panel.frame.height,"iconTemplate":button.image?.isTemplate ?? true]
        if button.attributedTitle.length>0,let color=button.attributedTitle.attribute(.foregroundColor,at:0,effectiveRange:nil) as? NSColor,let rgb=color.usingColorSpace(.deviceRGB) { report["titleRGB"]=[rgb.redComponent,rgb.greenComponent,rgb.blueComponent] }
        if let output=try? HAL.defaultOutput() { report["outputName"]=try? HAL.string(output,kAudioObjectPropertyName);report["outputSampleRate"]=try? HAL.outputFormat(output).mSampleRate }
        if let data=try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]) { DispatchQueue.global(qos:.utility).async { try? data.write(to:URL(fileURLWithPath:path),options:.atomic) } }
    }
    static func option(_ key:String)->String? {
        guard let i=CommandLine.arguments.firstIndex(of:key),i+1<CommandLine.arguments.count else{return nil}
        return CommandLine.arguments[i+1]
    }
    static func log(_ text:String){print(text);fflush(stdout)}
    @MainActor static func runIfRequested()->Bool {
        if CommandLine.arguments.contains("--list-audio") {
            do {
                let input=try HAL.defaultInput(),output=try HAL.defaultOutput()
                log("Input: \(try HAL.string(input,kAudioObjectPropertyName)) \(try HAL.inputFormat(input))")
                log("Output: \(try HAL.string(output,kAudioObjectPropertyName)) \(try HAL.outputFormat(output))")
                let preferred=try HAL.recordingInput();log("Auto recording input: \(preferred.name)")
                for input in HAL.inputs() { log("Microphone: \(input.name) Bluetooth=\(input.bluetooth) UID=\(input.id)") }
                for id in try HAL.objects(HAL.system,kAudioHardwarePropertyProcessObjectList) {
                    log("Process \(id): \((try? HAL.string(id,kAudioProcessPropertyBundleID)) ?? "unknown")")
                }
            }catch{log(error.localizedDescription);exit(1)}
            return true
        }
        if CommandLine.arguments.contains("--audio-fixture") {
            do {
                let frequency=Double(option("--frequency") ?? "660") ?? 660
                let seconds=Double(option("--seconds") ?? "60") ?? 60
                let audio=AVAudioEngine(),node=AVAudioPlayerNode()
                let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48_000,channels:1,interleaved:false)!
                let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48_000)!
                buffer.frameLength=48_000
                for i in 0..<48_000 { buffer.floatChannelData![0][i]=Float(0.005*sin(2*Double.pi*frequency*Double(i)/48_000)) }
                audio.attach(node);audio.connect(node,to:audio.mainMixerNode,format:format)
                if #available(macOS 27.0, *) {
                    node.scheduleBuffer(AVReadOnlyAudioPCMBuffer(copying:buffer),options:.loops)
                } else {
                    throw RecorderError.message("The optional test-tone helper requires macOS 27 with this toolchain.")
                }
                try audio.start();node.play()
                fixture=audio;player=node;log("FIXTURE \(frequency) Hz playing, pid \(getpid())")
                DispatchQueue.main.asyncAfter(deadline:.now()+seconds){node.stop();audio.stop();exit(0)}
                NSApplication.shared.run()
            }catch{log(error.localizedDescription);exit(1)}
            return true
        }
        guard CommandLine.arguments.contains("--native-probe") else{return false}
        let bundle=option("--bundle-id") ?? "ai.exique.call-recorder.fixture"
        let seconds=max(1,Double(option("--seconds") ?? "15") ?? 15)
        let folder=URL(fileURLWithPath:option("--output") ?? FileManager.default.temporaryDirectory.appendingPathComponent("CallRecorderProbe").path,isDirectory:true)
        let capture=CaptureEngine();engine=capture
        let microphoneOnly=CommandLine.arguments.contains("--microphone-only")
        let pauseAfter=Double(option("--pause-after") ?? ""),pauseFor=max(0,Double(option("--pause-for") ?? "3") ?? 3)
        capture.onEvent={event in
            switch event {
            case .started(let input):log("STARTED mic=\(input) app=\(bundle)")
            case .warning(let text):log("WARNING \(text)")
            case .failed(let text):log("FAILED \(text)");exit(1)
            case .meters(let mic,let call,let elapsed,_,_):
                let bucket=Int(elapsed)/10
                if bucket != lastProgress {lastProgress=bucket;log(String(format:"PROGRESS %.1fs mic=%.1fdB app=%.1fdB",elapsed,mic.peakDB,call.peakDB))}
            case .saving:log("SAVING")
            case .paused(let value,let elapsed):log("PAUSED \(value) elapsed=\(elapsed)")
            case .saved(let url,let warnings):log("SAVED \(url.path) warnings=\(warnings.count)")
            }
        }
        let begin:()->Void={
            capture.start(session:microphoneOnly ? .microphone:.init(id:"Native Test",bundleID:bundle,symbol:""),output:folder,microphonePreference:option("--microphone-id") ?? ""){result in
                switch result {
                case .failure(let error):log("FAILED \(error.localizedDescription)");exit(1)
                case .success:
                    if let pauseAfter,pauseAfter>0,pauseAfter<seconds {
                        DispatchQueue.global().asyncAfter(deadline:.now()+pauseAfter) { capture.setPaused(true){result in
                            if case .failure(let error)=result { log("FAILED pause \(error.localizedDescription)");exit(1) }
                            DispatchQueue.global().asyncAfter(deadline:.now()+pauseFor) { capture.setPaused(false){result in
                                if case .failure(let error)=result { log("FAILED resume \(error.localizedDescription)");exit(1) }
                            } }
                        } }
                    }
                    DispatchQueue.global().asyncAfter(deadline:.now()+seconds+(pauseAfter == nil ? 0:pauseFor)){capture.stop{result in
                        switch result {case .success:exit(0);case .failure(let error):log("FAILED \(error.localizedDescription)");exit(1)}
                    }}
                }
            }
        }
        switch AVCaptureDevice.authorizationStatus(for:.audio) {
        case .authorized:begin()
        case .notDetermined:AVCaptureDevice.requestAccess(for:.audio){allowed in DispatchQueue.main.async{if allowed{begin()}else{log("Microphone permission denied");exit(1)}}}
        default:log("Microphone permission denied");exit(1)
        }
        NSApplication.shared.run()
        return true
    }
}
