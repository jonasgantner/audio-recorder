import Foundation
import AVFoundation

struct AudioTranscriptSegment: Codable, Identifiable, Equatable {
    var start: Double
    var end: Double
    var text: String
    var source: String
    var id: String { "\(source)-\(start)-\(end)-\(text)" }
}
struct AudioTranscript: Codable, Equatable {
    var language: String
    var model: String
    var segments: [AudioTranscriptSegment]
    var text: String { segments.map(\.text).joined(separator:" ") }
    func markdown(title:String) -> String {
        "# \(title)\n\nLanguage: \(language) · Model: \(model)\n\n" + segments.map { "**[\(AudioTime.string($0.start))] \($0.source)**  \n\($0.text)" }.joined(separator:"\n\n") + "\n"
    }
}
enum AudioTime {
    static func string(_ value: Double) -> String {
        let s=value.isFinite ? max(0,Int(value)):0
        return s>=3600 ? String(format:"%d:%02d:%02d",s/3600,s/60%60,s%60) : String(format:"%02d:%02d",s/60,s%60)
    }
}
struct AudioRecordMetadata: Codable, Equatable {
    var id=UUID()
    var title:String
    var folder="Inbox"
    var source:String
    var createdAt:Date
}
struct AudioRecord: Identifiable, Equatable {
    var url:URL
    var metadata:AudioRecordMetadata
    var duration:Double
    var channels:Int
    var sampleRate:Double
    var bytes:Int
    var transcript:AudioTranscript?
    var notes:[String]
    var id:UUID { metadata.id }
    var title:String { metadata.title }
    var searchable:String { "\(title) \(metadata.source) \(metadata.folder) \(transcript?.text ?? "")" }
}

enum AudioLibraryStore {
    static let supported:Set<String>=["wav","wave","m4a","mp3","flac","aiff","aif","caf"]
    static func sidecar(_ audio:URL,_ suffix:String) -> URL { audio.deletingPathExtension().appendingPathExtension(suffix) }
    static var encoder:JSONEncoder { let e=JSONEncoder();e.dateEncodingStrategy = .iso8601;e.outputFormatting=[.prettyPrinted,.sortedKeys];return e }
    static var decoder:JSONDecoder { let d=JSONDecoder();d.dateDecodingStrategy = .iso8601;return d }
    static func write<T:Encodable>(_ value:T,to url:URL) throws {
        try encoder.encode(value).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    static func read(_ url:URL) throws -> AudioRecord {
        let values=try url.resourceValues(forKeys:[.creationDateKey,.fileSizeKey])
        let file=try AVAudioFile(forReading:url)
        let report=(try? Data(contentsOf:sidecar(url,"json"))).flatMap { try? JSONSerialization.jsonObject(with:$0) as? [String:Any] }
        let existing=(try? Data(contentsOf:sidecar(url,"recording.json"))).flatMap { try? decoder.decode(AudioRecordMetadata.self,from:$0) }
        let source=(report?["application"] as? String) ?? (url.lastPathComponent.hasPrefix("Voice Memo") ? "Microphone":"Imported")
        let metadata=existing ?? AudioRecordMetadata(title:url.deletingPathExtension().lastPathComponent,source:source,createdAt:values.creationDate ?? Date())
        if existing == nil { try write(metadata,to:sidecar(url,"recording.json")) }
        let transcript=(try? Data(contentsOf:sidecar(url,"transcript.json"))).flatMap { try? decoder.decode(AudioTranscript.self,from:$0) }
        return .init(url:url,metadata:metadata,duration:Double(file.length)/file.fileFormat.sampleRate,channels:Int(file.fileFormat.channelCount),sampleRate:file.fileFormat.sampleRate,bytes:values.fileSize ?? 0,transcript:transcript,notes:report?["warnings"] as? [String] ?? [])
    }
    static func scan(_ root:URL) throws -> [AudioRecord] {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        guard let files=FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles,.skipsPackageDescendants]) else { return [] }
        var result:[AudioRecord]=[],ids=Set<UUID>()
        for case let url as URL in files {
            guard supported.contains(url.pathExtension.lowercased()),
                  let values=try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),values.isRegularFile==true,values.isSymbolicLink != true,
                  var record=try? read(url) else { continue }
            if ids.contains(record.id) { record.metadata.id=UUID();try write(record.metadata,to:sidecar(url,"recording.json")) }
            ids.insert(record.id);result.append(record)
        }
        return result.sorted { $0.metadata.createdAt>$1.metadata.createdAt }
    }
    static func validName(_ text:String) throws -> String {
        let name=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty,name != ".",name != "..",!name.contains("/"),!name.contains(":"),!name.contains("\\"),
              !name.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}),name.utf8.count<=200 else {
            throw RecorderError.message("Use a name of 1–200 bytes without slashes, colons or line breaks.")
        }
        return name
    }
    static func rename(_ item:AudioRecord,to text:String) throws -> AudioRecord {
        let name=try validName(text)
        let target=item.url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(item.url.pathExtension)
        if target==item.url { var copy=item;copy.metadata.title=name;try write(copy.metadata,to:sidecar(target,"recording.json"));return copy }
        let suffixes=["json","recording.json","transcript.json","transcript.md","transcript.txt","whisper_raw.json"]
        let oldReport=try? Data(contentsOf:sidecar(item.url,"json"))
        var pairs=[(item.url,target)]
        for suffix in suffixes {
            let old=sidecar(item.url,suffix)
            if FileManager.default.fileExists(atPath:old.path) { pairs.append((old,sidecar(target,suffix))) }
        }
        for (_,new) in pairs where FileManager.default.fileExists(atPath:new.path) {
            throw RecorderError.message("A recording or companion file with that name already exists. Choose another name.")
        }
        var moved:[(URL,URL)]=[]
        do {
            for (old,new) in pairs { try FileManager.default.moveItem(at:old,to:new);moved.append((old,new)) }
            var copy=item;copy.url=target;copy.metadata.title=name
            try write(copy.metadata,to:sidecar(target,"recording.json"))
            if let oldReport,var report=try? JSONSerialization.jsonObject(with:oldReport) as? [String:Any],report["output"] as? String == item.url.path {
                report["output"]=target.path
                try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:sidecar(target,"json"),options:.atomic)
            }
            if let transcript=copy.transcript { try saveTranscript(transcript,for:copy) }
            return copy
        } catch {
            for (old,new) in moved.reversed() { try? FileManager.default.moveItem(at:new,to:old) }
            try? write(item.metadata,to:sidecar(item.url,"recording.json"))
            if let oldReport { try? oldReport.write(to:sidecar(item.url,"json"),options:.atomic) }
            throw error
        }
    }
    static func move(_ item:AudioRecord,to folder:String) throws -> AudioRecord {
        var copy=item;copy.metadata.folder=try validName(folder)
        try write(copy.metadata,to:sidecar(copy.url,"recording.json"));return copy
    }
    static func saveTranscript(_ transcript:AudioTranscript,for item:AudioRecord) throws {
        try write(transcript,to:sidecar(item.url,"transcript.json"))
        try transcript.markdown(title:item.title).write(to:sidecar(item.url,"transcript.md"),atomically:true,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:sidecar(item.url,"transcript.md").path)
    }
    static func importAudio(_ source:URL,into root:URL) throws -> URL {
        guard supported.contains(source.pathExtension.lowercased()) else { throw RecorderError.message("Choose a supported audio file.") }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        if source.deletingLastPathComponent().standardizedFileURL==root.standardizedFileURL { return source }
        var target=root.appendingPathComponent(source.lastPathComponent),number=2
        while FileManager.default.fileExists(atPath:target.path) {
            target=root.appendingPathComponent(source.deletingPathExtension().lastPathComponent+" \(number)").appendingPathExtension(source.pathExtension);number += 1
        }
        try FileManager.default.copyItem(at:source,to:target)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:target.path)
        return target
    }
}

enum PlaybackChannel:String,CaseIterable,Identifiable {
    case both="Both channels",microphone="Mic · left",audio="Audio · right"
    var id:String { rawValue }
}
enum AudioChannelFile {
    /// Writes only an app-owned temporary file. The original audio is read-only.
    static func make(source:URL,channel:Int,destination:URL) throws {
        let input=try AVAudioFile(forReading:source)
        guard channel>=0,channel<Int(input.processingFormat.channelCount),
              let buffer=AVAudioPCMBuffer(pcmFormat:input.processingFormat,frameCapacity:16_384),
              let mono=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:input.processingFormat.sampleRate,channels:1,interleaved:false),
              let outputBuffer=AVAudioPCMBuffer(pcmFormat:mono,frameCapacity:16_384) else { throw RecorderError.message("Could not prepare the selected audio channel.") }
        let settings:[String:Any]=[AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:mono.sampleRate,AVNumberOfChannelsKey:1,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false]
        let output=try AVAudioFile(forWriting:destination,settings:settings,commonFormat:.pcmFormatFloat32,interleaved:false)
        while input.framePosition<input.length {
            try input.read(into:buffer)
            guard buffer.frameLength>0 else { break }
            outputBuffer.frameLength=buffer.frameLength
            memcpy(outputBuffer.floatChannelData![0],buffer.floatChannelData![channel],Int(buffer.frameLength)*4)
            try output.write(from:outputBuffer)
        }
    }
    static func waveform(_ url:URL,bins:Int=220) -> [Float] {
        guard let file=try? AVAudioFile(forReading:url),file.length>0,
              let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:512) else { return [] }
        var result:[Float]=[]
        for bin in 0..<bins {
            file.framePosition=min(file.length-1,AVAudioFramePosition(Double(file.length)*Double(bin)/Double(bins)))
            do { try file.read(into:buffer,frameCount:512) } catch { break }
            var peak:Float=0
            for channel in 0..<Int(buffer.format.channelCount) { for frame in 0..<Int(buffer.frameLength) { peak=max(peak,abs(buffer.floatChannelData![channel][frame])) } }
            result.append(peak)
        }
        return result
    }
}
