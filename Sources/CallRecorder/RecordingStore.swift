import Foundation
import AVFoundation
import RealtimeAudio
import Darwin

struct CaptureSegment: Codable {
    var channel: Int
    var samplesFile: String
    var indexFile: String
    var sampleRate: Double
    var frames: UInt64 = 0
    var firstHost: UInt64 = 0
    var lastHost: UInt64 = 0
    var lastPacketFrames: UInt32 = 0
}

struct RecordingManifest: Codable {
    var version = 1
    var id: UUID
    var application: String
    var bundleID: String
    var startedAt: Date
    var startHost: UInt64
    var stopHost: UInt64?
    var secondsPerTick: Double
    var outputFolder: String
    var channels: Int? = nil
    var state = "recording"
    var segments: [CaptureSegment] = []
    var warnings: [String] = []
    var droppedFrames: UInt64 = 0

    func relativeSeconds(_ host: UInt64) -> Double {
        host >= startHost ? Double(host - startHost) * secondsPerTick : -Double(startHost - host) * secondsPerTick
    }
}

/// Owns only private temporary capture files. All methods run on the capture worker queue.
final class RawRecording {
    static var pendingFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ai.exique.call-recorder/InProgress", isDirectory: true)
    }
    private final class Sink {
        let segmentIndex: Int
        let audio: FileHandle
        let index: FileHandle
        init(_ segmentIndex: Int, audio: FileHandle, index: FileHandle) { self.segmentIndex=segmentIndex; self.audio=audio; self.index=index }
        func close() throws { try audio.synchronize(); try index.synchronize(); try audio.close(); try index.close() }
    }
    let directory: URL
    var manifest: RecordingManifest
    private let sessionLock: FileHandle
    private var sinks: [Int: Sink] = [:]

    private static func lock(_ directory: URL) throws -> FileHandle {
        let path=directory.appendingPathComponent("capture.lock")
        if !FileManager.default.fileExists(atPath:path.path) {
            guard FileManager.default.createFile(atPath:path.path,contents:nil,attributes:[.posixPermissions:0o600]) else { throw RecorderError.message("Could not lock the capture session.") }
        }
        let handle=try FileHandle(forUpdating:path)
        guard flock(handle.fileDescriptor,LOCK_EX|LOCK_NB)==0 else {
            try? handle.close()
            throw RecorderError.message("This capture session is still in use by a recorder.")
        }
        return handle
    }

    init(session: CallSession, output: URL, startHost: UInt64, root: URL = RawRecording.pendingFolder) throws {
        let id = UUID()
        directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        sessionLock=try Self.lock(directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        manifest = .init(id: id, application: session.id, bundleID: session.bundleID, startedAt: Date(), startHost: startHost, secondsPerTick: CRHostSeconds(1), outputFolder: output.path)
        manifest.channels=session.isMicrophoneOnly ? 1 : 2
        try checkpoint()
    }
    init(recovering directory: URL) throws {
        self.directory = directory
        sessionLock=try Self.lock(directory)
        manifest = try Self.decoder.decode(RecordingManifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        // A crash may leave a newly declared empty segment, or PCM/index data newer
        // than its manifest checkpoint. The durable index owns segment start times.
        var recovered:[CaptureSegment]=[]
        for var segment in manifest.segments {
            let audio=directory.appendingPathComponent(segment.samplesFile)
            let index=directory.appendingPathComponent(segment.indexFile)
            let size=(try? audio.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
            guard size>=4, let handle=try? FileHandle(forReadingFrom:index) else {
                manifest.warnings.append("An empty or unavailable source segment was omitted during recovery.");continue
            }
            let entry=try handle.read(upToCount:16) ?? Data();try handle.close()
            guard entry.count==16 else { manifest.warnings.append("A source segment had no complete timestamp entry and was omitted.");continue }
            segment.firstHost=entry.withUnsafeBytes { UInt64(littleEndian:$0.loadUnaligned(fromByteOffset:8,as:UInt64.self)) }
            segment.frames=UInt64(size/4)
            recovered.append(segment)
        }
        manifest.segments=recovered
    }
    static var encoder: JSONEncoder { let e=JSONEncoder();e.dateEncodingStrategy = .iso8601;e.outputFormatting=[.prettyPrinted,.sortedKeys];return e }
    static var decoder: JSONDecoder { let d=JSONDecoder();d.dateDecodingStrategy = .iso8601;return d }

    private func newSink(channel: Int, rate: Double) throws -> Sink {
        let number = manifest.segments.count
        let stem = "\(channel == 0 ? "mic" : "call")-\(number)"
        let audioURL = directory.appendingPathComponent(stem + ".f32")
        let indexURL = directory.appendingPathComponent(stem + ".idx")
        guard FileManager.default.createFile(atPath: audioURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              FileManager.default.createFile(atPath: indexURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RecorderError.message("Could not create the private audio buffers. Check free disk space.")
        }
        manifest.segments.append(.init(channel: channel, samplesFile: audioURL.lastPathComponent, indexFile: indexURL.lastPathComponent, sampleRate: rate))
        try checkpoint()
        let sink = try Sink(number, audio: FileHandle(forWritingTo: audioURL), index: FileHandle(forWritingTo: indexURL))
        sinks[channel] = sink
        return sink
    }
    func endSegment(channel: Int) throws {
        if let sink = sinks.removeValue(forKey: channel) { try sink.close() }
    }
    func append(channel: Int, info: CRPacketInfo, samples: UnsafePointer<Float>) throws -> AudioMeter {
        if let sink = sinks[channel] {
            let segment = manifest.segments[sink.segmentIndex]
            let expected = segment.lastHost == 0 ? 0 : manifest.relativeSeconds(segment.lastHost) + Double(segment.lastPacketFrames)/segment.sampleRate
            let gap = segment.lastHost == 0 ? 0 : manifest.relativeSeconds(info.hostTime) - expected
            if segment.sampleRate != info.sampleRate || abs(gap) > 0.05 {
                try endSegment(channel: channel)
                if abs(gap) > 0.05 { addWarning("\(channel == 0 ? "Microphone" : "Call audio") restarted or had a timestamp gap; timing was preserved.") }
            }
        }
        let sink: Sink
        if let existing = sinks[channel] { sink = existing } else { sink = try newSink(channel: channel, rate: info.sampleRate) }
        var segment = manifest.segments[sink.segmentIndex]
        // Append PCM before its index. A partial final index entry is ignored on recovery.
        try sink.audio.write(contentsOf: Data(bytes: samples, count: Int(info.frames)*MemoryLayout<Float>.size))
        var entry = Data()
        var offset = segment.frames.littleEndian, host = info.hostTime.littleEndian
        withUnsafeBytes(of: &offset) { entry.append(contentsOf: $0) }
        withUnsafeBytes(of: &host) { entry.append(contentsOf: $0) }
        try sink.index.write(contentsOf: entry)
        if segment.frames == 0 { segment.firstHost = info.hostTime }
        segment.frames += UInt64(info.frames)
        segment.lastHost = info.hostTime; segment.lastPacketFrames = info.frames
        manifest.segments[sink.segmentIndex] = segment
        var peak = 0.0, sum = 0.0
        for i in 0..<Int(info.frames) { let sample=Double(samples[i]);peak=max(peak,abs(sample));sum += sample*sample }
        return .init(peakDB: AudioMeter.db(peak), rmsDB: AudioMeter.db(sqrt(sum/Double(max(1,info.frames)))))
    }
    func addWarning(_ warning: String) { if !manifest.warnings.contains(warning) { manifest.warnings.append(warning) } }
    func checkpoint() throws {
        for sink in sinks.values { try sink.audio.synchronize(); try sink.index.synchronize() }
        let data = try Self.encoder.encode(manifest)
        try data.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }
    func finishCapture(stopHost: UInt64) throws {
        for channel in Array(sinks.keys) { try endSegment(channel: channel) }
        manifest.stopHost = stopHost; manifest.state = "finalizing"
        try checkpoint()
    }
    func stopAfterFailure(_ reason: String, stopHost: UInt64) {
        addWarning(reason)
        try? finishCapture(stopHost: stopHost)
    }
    static func recoverableSessions(root: URL = pendingFolder) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return children.filter { directory in
            guard let raw=try? RawRecording(recovering: directory), raw.manifest.state != "saved" else { return false }
            return raw.manifest.segments.contains { segment in ((try? directory.appendingPathComponent(segment.samplesFile).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) >= 4 }
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    deinit {
        for sink in sinks.values { try? sink.close() }
        flock(sessionLock.fileDescriptor,LOCK_UN);try? sessionLock.close()
    }
}

struct ClockFit: Codable {
    var startSeconds: Double
    var effectiveRate: Double
    var ppm: Double
    var frames: UInt64
    var timestampPoints: Int
    var maxResidualMilliseconds: Double

    static func measure(segment: CaptureSegment, manifest: RecordingManifest, directory: URL) throws -> ClockFit {
        let size = try directory.appendingPathComponent(segment.samplesFile).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let frames = UInt64(size/4)
        let data = try Data(contentsOf: directory.appendingPathComponent(segment.indexFile), options: .mappedIfSafe)
        var points: [(Double,Double)] = []
        data.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: data.count - data.count%16, by: 16) {
                let frame=UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                let host=UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset+8, as: UInt64.self))
                if frame < frames { points.append((Double(frame),manifest.relativeSeconds(host))) }
            }
        }
        guard let first = points.first, frames > 0 else { throw RecorderError.message("A capture segment has no timestamped audio. Its raw buffers were kept for recovery.") }
        var meanX=0.0, meanY=0.0, variance=0.0, covariance=0.0
        for (i,p) in points.enumerated() {
            let count=Double(i+1), dx=p.0-meanX, dy=p.1-meanY
            meanX += dx/count; meanY += dy/count
            variance += dx*(p.0-meanX); covariance += dx*(p.1-meanY)
        }
        var slope = 1/segment.sampleRate
        // Use the shared host clock for drift, while short chunks retain their native rate.
        if Double(frames)/segment.sampleRate >= 2, variance > 0, covariance > 0 {
            let measured = covariance/variance
            if abs((1/measured/segment.sampleRate)-1) < 0.005 { slope = measured }
        }
        let start = points.count > 2 ? meanY-slope*meanX : first.1-first.0*slope
        let residual = points.map { abs($0.1-(start+$0.0*slope)) }.max() ?? 0
        return .init(startSeconds: start, effectiveRate: 1/slope, ppm: ((1/slope)/segment.sampleRate-1)*1_000_000, frames: frames, timestampPoints: points.count, maxResidualMilliseconds: residual*1000)
    }
}

/// Streaming, native high-quality rate conversion. Memory use is independent of call length.
final class SegmentReader {
    let fit: ClockFit
    let startFrame: Int64
    let endFrame: Int64
    private let input: FileHandle
    private let converter: AVAudioConverter
    private let inputBuffer: AVAudioPCMBuffer
    private let outputBuffer: AVAudioPCMBuffer
    private var remaining: UInt64
    private var eof = false
    private var pending: [Float] = []
    private var pendingOffset = 0
    private(set) var position: Int64 = 0

    init(segment: CaptureSegment, manifest: RecordingManifest, directory: URL) throws {
        fit = try ClockFit.measure(segment: segment, manifest: manifest, directory: directory)
        startFrame = Int64((fit.startSeconds*48_000).rounded())
        endFrame = startFrame + Int64((Double(fit.frames)*48_000/fit.effectiveRate).rounded(.up))
        input = try FileHandle(forReadingFrom: directory.appendingPathComponent(segment.samplesFile))
        remaining = fit.frames
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fit.effectiveRate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let inBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 16_384),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else { throw RecorderError.message("Could not prepare the native audio resampler.") }
        self.converter = converter; inputBuffer=inBuffer; outputBuffer=outBuffer
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
    }
    private func refill() throws -> Bool {
        if eof { return false }
        var readError: Error?, conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { requested, status in
            guard self.remaining > 0 else { status.pointee = .endOfStream; return nil }
            let count = min(Int(requested),Int(self.inputBuffer.frameCapacity),Int(self.remaining))
            do {
                let data=try self.input.read(upToCount: count*4) ?? Data()
                let readFrames=data.count/4
                guard readFrames > 0 else { self.remaining=0; status.pointee = .endOfStream; return nil }
                self.inputBuffer.frameLength=AVAudioFrameCount(readFrames)
                data.withUnsafeBytes { memcpy(self.inputBuffer.floatChannelData![0],$0.baseAddress!,readFrames*4) }
                self.remaining -= UInt64(readFrames)
                status.pointee = .haveData
                return self.inputBuffer
            } catch { readError=error; status.pointee = .endOfStream; return nil }
        }
        if let readError { throw readError }
        if let conversionError { throw conversionError }
        if status == .error { throw RecorderError.message("Native sample-rate conversion failed. Raw capture buffers were preserved.") }
        pending=Array(UnsafeBufferPointer(start: outputBuffer.floatChannelData![0],count:Int(outputBuffer.frameLength))); pendingOffset=0
        eof = status == .endOfStream
        return !pending.isEmpty
    }
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) throws -> Int {
        var total=0
        while total<count {
            if pendingOffset == pending.count, try !refill() { break }
            let amount=min(count-total,pending.count-pendingOffset)
            pending.withUnsafeBufferPointer { memcpy(destination+total,$0.baseAddress!+pendingOffset,amount*4) }
            pendingOffset += amount; total += amount; position += Int64(amount)
        }
        return total
    }
    func skip(to frame: Int64) throws {
        var scratch=Array(repeating:Float(0),count:8192)
        while position<frame {
            let amount=min(Int64(8192),frame-position)
            let read=try scratch.withUnsafeMutableBufferPointer { try self.read(into:$0.baseAddress!,count:Int(amount)) }
            if read == 0 { break }
        }
    }
    deinit { try? input.close() }
}

final class ChannelTimeline {
    private let segments: [CaptureSegment]
    private let manifest: RecordingManifest
    private let directory: URL
    private var index=0
    private var reader: SegmentReader?
    var measurements: [ClockFit] = []
    init(channel: Int, manifest: RecordingManifest, directory: URL) {
        self.manifest=manifest;self.directory=directory
        segments=manifest.segments.filter { $0.channel == channel }.sorted { $0.firstHost<$1.firstHost }
    }
    func render(from frame: Int64, count: Int) throws -> [Float] {
        var result=Array(repeating:Float(0),count:count)
        var cursor=frame
        while cursor<frame+Int64(count) {
            if reader == nil {
                guard index<segments.count else { break }
                let next=try SegmentReader(segment:segments[index],manifest:manifest,directory:directory)
                reader=next;measurements.append(next.fit);index += 1
            }
            guard let reader else { break }
            if reader.endFrame<=cursor { self.reader=nil; continue }
            if reader.startFrame>=frame+Int64(count) { break }
            cursor=max(cursor,reader.startFrame)
            try reader.skip(to:max(0,cursor-reader.startFrame))
            let amount=Int(min(frame+Int64(count),reader.endFrame)-cursor)
            let written=try result.withUnsafeMutableBufferPointer { try reader.read(into:$0.baseAddress!+Int(cursor-frame),count:amount) }
            cursor += Int64(written)
            if written<amount || cursor>=reader.endFrame { self.reader=nil }
            if written==0, self.reader != nil { break }
        }
        return result
    }
}

enum WAV {
    static let headerSize: UInt64 = 80
    static func header(frames: UInt64, channels: Int = 2) -> Data {
        let bytesPerFrame=UInt64(channels*2)
        let dataBytes=frames*bytesPerFrame, riffBytes=dataBytes+headerSize-8
        let large=dataBytes>UInt64(UInt32.max)-headerSize
        var result=Data()
        func text(_ s:String) { result.append(contentsOf:s.utf8) }
        func u16(_ n:UInt16) { var x=n.littleEndian;withUnsafeBytes(of:&x){result.append(contentsOf:$0)} }
        func u32(_ n:UInt32) { var x=n.littleEndian;withUnsafeBytes(of:&x){result.append(contentsOf:$0)} }
        func u64(_ n:UInt64) { var x=n.littleEndian;withUnsafeBytes(of:&x){result.append(contentsOf:$0)} }
        text(large ? "RF64":"RIFF");u32(large ? .max:UInt32(riffBytes));text("WAVE")
        text(large ? "ds64":"JUNK");u32(28)
        if large { u64(riffBytes);u64(dataBytes);u64(frames);u32(0) } else { result.append(Data(repeating:0,count:28)) }
        text("fmt ");u32(16);u16(1);u16(UInt16(channels));u32(48_000);u32(UInt32(48_000*bytesPerFrame));u16(UInt16(bytesPerFrame));u16(16)
        text("data");u32(large ? .max:UInt32(dataBytes))
        return result
    }
    static func quantize(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(clamping:Int((Double(max(-1,min(1,value)))*32768).rounded()))
    }
}

struct RenderReport: Codable {
    var application: String
    var output: String
    var frames: UInt64
    var sampleRate = 48_000
    var channels = 2
    var bitsPerSample = 16
    var microphoneClock: [ClockFit]
    var applicationClock: [ClockFit]
    var warnings: [String]
    var droppedFrames: UInt64
}

enum RecordingRenderer {
    static func render(_ raw: RawRecording, progress: ((Double)->Void)? = nil, keepRaw: Bool = false) throws -> URL {
        var manifest=raw.manifest
        let channels=manifest.channels ?? 2
        guard channels == 1 || channels == 2 else { throw RecorderError.message("Unsupported recording channel count. Raw buffers were preserved.") }
        if manifest.stopHost == nil {
            let ends=try manifest.segments.map { segment -> Double in
                let fit=try ClockFit.measure(segment:segment,manifest:manifest,directory:raw.directory)
                return fit.startSeconds+Double(fit.frames)/fit.effectiveRate
            }
            let duration=max(0,ends.max() ?? 0)
            guard duration>0 else { throw RecorderError.message("No recoverable audio was found.") }
            manifest.stopHost=manifest.startHost+UInt64(duration/manifest.secondsPerTick)
            manifest.warnings.append("Recovered after an interruption; the file ends at the last captured audio.")
        }
        guard let stop=manifest.stopHost else { throw RecorderError.message("The recording has no end time.") }
        let duration=manifest.relativeSeconds(stop)
        guard duration>0, duration<7*24*3600 else { throw RecorderError.message("The recording timestamps are invalid. Raw buffers were preserved.") }
        let frames=UInt64((duration*48_000).rounded(.up))
        let formatter=DateFormatter();formatter.dateFormat="yyyy-MM-dd HH-mm-ss";formatter.locale=Locale(identifier:"en_US_POSIX")
        let prefix=channels == 1 ? "Voice Memo" : "\(manifest.application) Audio"
        let base="\(prefix) \(formatter.string(from:manifest.startedAt))"
        let folder=URL(fileURLWithPath:manifest.outputFolder,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        var output=folder.appendingPathComponent(base+".wav")
        if FileManager.default.fileExists(atPath:output.path) { output=folder.appendingPathComponent(base+" "+manifest.id.uuidString.prefix(6)+".wav") }
        let temporary=raw.directory.appendingPathComponent("final.wav.partial")
        // Only this session's own unfinished render may be replaced after an interrupted save.
        if !FileManager.default.fileExists(atPath:temporary.path) { FileManager.default.createFile(atPath:temporary.path,contents:nil,attributes:[.posixPermissions:0o600]) }
        let file=try FileHandle(forWritingTo:temporary)
        defer { try? file.close() }
        try file.truncate(atOffset:0)
        try file.write(contentsOf:WAV.header(frames:frames,channels:channels))
        let left=ChannelTimeline(channel:0,manifest:manifest,directory:raw.directory)
        let right=channels == 2 ? ChannelTimeline(channel:1,manifest:manifest,directory:raw.directory) : nil
        var offset: UInt64=0
        while offset<frames {
            let count=Int(min(8192,frames-offset))
            let l=try left.render(from:Int64(offset),count:count),r=try right?.render(from:Int64(offset),count:count)
            var samples=Array(repeating:Int16(0),count:count*channels)
            for i in 0..<count {
                samples[i*channels]=WAV.quantize(l[i]).littleEndian
                if let r { samples[i*channels+1]=WAV.quantize(r[i]).littleEndian }
            }
            try samples.withUnsafeBytes { try file.write(contentsOf:Data($0)) }
            offset += UInt64(count);progress?(Double(offset)/Double(frames))
        }
        try file.synchronize();try file.close()
        let actual=try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard UInt64(actual)==WAV.headerSize+frames*UInt64(channels*2) else { throw RecorderError.message("The saved file size did not match its audio. Raw capture buffers were preserved.") }
        let check=try AVAudioFile(forReading:temporary)
        guard check.fileFormat.sampleRate==48_000, check.fileFormat.channelCount==AVAudioChannelCount(channels), check.length==AVAudioFramePosition(frames) else { throw RecorderError.message("The saved audio did not pass verification. Raw capture buffers were preserved.") }
        try FileManager.default.moveItem(at:temporary,to:output)
        let report=RenderReport(application:manifest.application,output:output.path,frames:frames,channels:channels,microphoneClock:left.measurements,applicationClock:right?.measurements ?? [],warnings:manifest.warnings,droppedFrames:manifest.droppedFrames)
        try RawRecording.encoder.encode(report).write(to:output.deletingPathExtension().appendingPathExtension("json"),options:.atomic)
        raw.manifest=manifest;raw.manifest.state="saved";try raw.checkpoint()
        // These are private scratch files generated by this capture, never user-supplied audio.
        // Keep incomplete/failed sessions, and keep sources when any capture loss was detected.
        if !keepRaw && manifest.droppedFrames==0 && manifest.warnings.isEmpty { try? FileManager.default.removeItem(at:raw.directory) }
        return output
    }
}
