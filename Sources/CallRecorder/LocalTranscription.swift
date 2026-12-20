import Foundation

struct TranscriptionProgress: Sendable {
    var stage:String
    var fraction:Double
}

/// One local child process per job. Audio is passed by path, never over a server.
final class LocalTranscription: @unchecked Sendable {
    private let lock=NSLock()
    private var process:Process?
    private var cancelled=false
    private let pythonURL:URL
    private let workerURL:URL?
    private let jobsURL:URL
    var onProgress:((TranscriptionProgress)->Void)?
    init(python:URL=LocalTranscription.python,worker:URL?=LocalTranscription.worker,jobs:URL?=nil) {
        pythonURL=python;workerURL=worker
        jobsURL=jobs ?? FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("ai.exique.call-recorder/Transcription",isDirectory:true)
    }
    static var python:URL {
        if let custom=UserDefaults.standard.string(forKey:"transcriptionPython") { return URL(fileURLWithPath:custom) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("code/infra/transcribe/.venv/bin/python")
    }
    static var worker:URL? {
        if let resource=Bundle.main.url(forResource:"transcribe_recording",withExtension:"py") { return resource }
        #if APP_BUNDLE
        return nil
        #else
        let project=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path=project.appendingPathComponent("Scripts/transcribe_recording.py")
        return FileManager.default.fileExists(atPath:path.path) ? path:nil
        #endif
    }
    func cancel() {
        lock.lock();cancelled=true;let running=process;lock.unlock()
        if let running,running.isRunning { running.terminate() }
    }
    func run(item:AudioRecord,language:String) throws -> AudioTranscript {
        guard FileManager.default.isExecutableFile(atPath:pythonURL.path),let worker=workerURL else {
            throw RecorderError.message("The local Whisper runtime is unavailable. Choose the existing transcription Python executable in Library settings.")
        }
        let directory=jobsURL.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:directory) }
        let result=directory.appendingPathComponent("result.json"),out=Pipe(),child=Process()
        let labels:[String]=item.channels==2 ? (item.metadata.source=="Imported" ? ["Left","Right"]:["Mic","Audio"]) : ["Microphone"]
        let labelString=String(data:try JSONEncoder().encode(labels),encoding:.utf8)!
        child.executableURL=pythonURL
        child.arguments=[worker.path,item.url.path,"--output",result.path,"--language",language,"--channels",String(item.channels),"--labels",labelString]
        var environment:[String:String]=[:]
        for key in ["HOME","USER","LOGNAME","TMPDIR","LANG","LC_ALL","HF_HOME","HF_HUB_CACHE","HF_HUB_OFFLINE"] {
            environment[key]=ProcessInfo.processInfo.environment[key]
        }
        environment["PATH"]="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["PYTHONUNBUFFERED"]="1"
        child.environment=environment;child.standardOutput=out;child.standardInput=FileHandle.nullDevice
        let errorURL=directory.appendingPathComponent("worker.log")
        FileManager.default.createFile(atPath:errorURL.path,contents:nil,attributes:[.posixPermissions:0o600])
        let errors=try FileHandle(forWritingTo:errorURL)
        // A file cannot fill a pipe, and contains all diagnostics when the child exits.
        child.standardError=errors
        defer { try? errors.close() }
        lock.lock()
        if cancelled { lock.unlock();throw RecorderError.message("Transcription cancelled.") }
        process=child
        do { try child.run();lock.unlock() } catch { process=nil;lock.unlock();throw error }
        var pending=Data()
        while true {
            let data=out.fileHandleForReading.availableData
            if data.isEmpty { break }
            pending.append(data)
            while let newline=pending.firstIndex(of:10) {
                let line=pending[..<newline];pending.removeSubrange(...newline)
                if let event=try? JSONSerialization.jsonObject(with:Data(line)) as? [String:Any],let stage=event["stage"] as? String {
                    onProgress?(.init(stage:stage,fraction:event["progress"] as? Double ?? 0))
                }
            }
        }
        child.waitUntilExit();lock.lock();process=nil;let wasCancelled=cancelled;lock.unlock()
        if wasCancelled { throw RecorderError.message("Transcription cancelled.") }
        func failure(_ detail:String)->RecorderError {
            try? errors.synchronize()
            let text=String(decoding:(try? Data(contentsOf:errorURL)) ?? Data(),as:UTF8.self)
            let status=child.terminationReason == .uncaughtSignal ? "signal \(child.terminationStatus)":"exit code \(child.terminationStatus)"
            let log=jobsURL.appendingPathComponent("last-failure.log")
            let diagnostic="\(Date().ISO8601Format())\n\(item.url.path)\nWorker finished with \(status).\n\(detail)\n\(text)"
            var saved=""
            do {
                try diagnostic.write(to:log,atomically:true,encoding:.utf8)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:log.path)
                saved="\nFull diagnostics: \(log.path)"
            } catch {}
            return RecorderError.message("Local transcription failed (\(status)). \(detail)\n\(text.suffix(1600))\(saved)")
        }
        guard child.terminationStatus==0 else { throw failure("The worker could not finish.") }
        let data:Data,transcript:AudioTranscript
        do {
            data=try Data(contentsOf:result)
            transcript=try AudioLibraryStore.decoder.decode(AudioTranscript.self,from:data)
        } catch {
            throw failure("Invalid worker result: \(String(reflecting:error))")
        }
        guard transcript.segments.allSatisfy({$0.start.isFinite && $0.end.isFinite && $0.start>=0 && $0.end>=$0.start && $0.end<=item.duration+2}) else {
            throw RecorderError.message("The transcription returned invalid timestamps. The original audio is unchanged.")
        }
        try data.write(to:AudioLibraryStore.sidecar(item.url,"whisper_raw.json"),options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:AudioLibraryStore.sidecar(item.url,"whisper_raw.json").path)
        return transcript
    }
}
