import XCTest
import AVFoundation
import CoreAudio
import RealtimeAudio
@testable import CallRecorder

final class NativeTests: XCTestCase {
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("CallRecorderTests-"+UUID().uuidString)
    let start:UInt64=1_000_000_000_000
    func host(_ seconds:Double)->UInt64 { start+UInt64(seconds/CRHostSeconds(1)) }
    func raw(_ name:String="Test") throws -> RawRecording {
        try RawRecording(session:.init(id:name,bundleID:"test",symbol:""),output:root.appendingPathComponent("out"),startHost:start,root:root.appendingPathComponent("pending"))
    }
    func signal(_ raw:RawRecording,channel:Int,nominal:Double,actual:Double?=nil,from:Double=0,duration:Double,body:(Double)->Float) throws {
        let rate=actual ?? nominal,frames=Int(duration*rate)
        for offset in stride(from:0,to:frames,by:480) {
            let count=min(480,frames-offset)
            let samples=(0..<count).map { body(Double(offset+$0)/rate+from) }
            let info=CRPacketInfo(hostTime:host(from+Double(offset)/rate),frames:UInt32(count),sampleRate:nominal)
            _ = try samples.withUnsafeBufferPointer { try raw.append(channel:channel,info:info,samples:$0.baseAddress!) }
        }
    }
    func decode(_ url:URL)throws->[[Float]] {
        let f=try AVAudioFile(forReading:url)
        XCTAssertEqual(f.fileFormat.sampleRate,48_000);XCTAssertEqual(f.fileFormat.channelCount,2)
        let b=AVAudioPCMBuffer(pcmFormat:f.processingFormat,frameCapacity:AVAudioFrameCount(f.length))!
        try f.read(into:b)
        return (0..<2).map { Array(UnsafeBufferPointer(start:b.floatChannelData![$0],count:Int(b.frameLength))) }
    }
    func power(_ x:[Float],hz:Double,from:Double=0.3,to:Double=2.8)->Double {
        let a=Int(from*48_000),b=min(x.count,Int(to*48_000));var re=0.0,im=0.0
        for i in a..<b { let t=Double(i)*2*Double.pi*hz/48_000;re += Double(x[i])*cos(t);im += Double(x[i])*sin(t) }
        return re*re+im*im
    }
    func testOverlapResamplingAndChannelIsolation()throws {
        let r=try raw()
        try signal(r,channel:0,nominal:24_000,from:0.12,duration:2.88){Float(0.4*sin(2*Double.pi*660*$0))}
        try signal(r,channel:1,nominal:48_000,from:0.07,duration:2.93){Float(0.4*sin(2*Double.pi*1100*$0))}
        try r.finishCapture(stopHost:host(3))
        let channels=try decode(RecordingRenderer.render(r,keepRaw:true))
        XCTAssertEqual(channels[0].count,144_000)
        XCTAssertLessThan(10*log10(max(1e-20,power(channels[0],hz:1100))/power(channels[0],hz:660)),-75)
        XCTAssertLessThan(10*log10(max(1e-20,power(channels[1],hz:660))/power(channels[1],hz:1100)),-75)
        XCTAssertTrue(channels[0][0..<5000].allSatisfy{$0==0})
        XCTAssertTrue(channels[1][0..<3000].allSatisfy{$0==0})
    }
    func testOppositeDeviceClockDrift()throws {
        let r=try raw("Drift")
        let pulse:(Double)->Float={ t in ((t>=1 && t<1.015)||(t>=29 && t<29.015)) ? 0.6:0 }
        try signal(r,channel:0,nominal:24_000,actual:24_000*1.0008,duration:30,body:pulse)
        try signal(r,channel:1,nominal:48_000,actual:48_000*0.9992,duration:30,body:pulse)
        try r.finishCapture(stopHost:host(30))
        let fits=try r.manifest.segments.map { try ClockFit.measure(segment:$0,manifest:r.manifest,directory:r.directory) }
        XCTAssertEqual(fits[0].ppm,800,accuracy:0.1);XCTAssertEqual(fits[1].ppm,-800,accuracy:0.1)
        let channels=try decode(RecordingRenderer.render(r,keepRaw:true))
        for second in [1,29] {
            let a=second*48_000-200,b=second*48_000+200
            let onsets=channels.map { ch in (a..<b).first(where:{ch[$0]>0.3})! }
            XCTAssertLessThan(abs(onsets[0]-onsets[1]),60)
            XCTAssertLessThan(abs(onsets[0]-second*48_000),60)
        }
    }
    func testFormatSwitchGapAndInterruptedRecovery()throws {
        let directory=try { () throws -> URL in
            let r=try raw("Recovery")
            try signal(r,channel:0,nominal:24_000,duration:1){_ in 0.25}
            try signal(r,channel:0,nominal:48_000,from:2,duration:1){_ in 0.5}
            try signal(r,channel:1,nominal:48_000,duration:3){_ in 0.125}
            try r.endSegment(channel:0);try r.endSegment(channel:1);try r.checkpoint()
            return r.directory
        }()
        // Simulate data newer than the manifest, plus a just-declared empty segment.
        let manifestURL=directory.appendingPathComponent("manifest.json")
        var metadata=try RawRecording.decoder.decode(RecordingManifest.self,from:Data(contentsOf:manifestURL))
        metadata.segments[1].firstHost=0
        metadata.segments.append(.init(channel:0,samplesFile:"empty.f32",indexFile:"empty.idx",sampleRate:48_000))
        FileManager.default.createFile(atPath:directory.appendingPathComponent("empty.f32").path,contents:Data())
        FileManager.default.createFile(atPath:directory.appendingPathComponent("empty.idx").path,contents:Data())
        var legacy=try XCTUnwrap(JSONSerialization.jsonObject(with:RawRecording.encoder.encode(metadata)) as? [String:Any])
        legacy.removeValue(forKey:"channels")
        try JSONSerialization.data(withJSONObject:legacy).write(to:manifestURL,options:.atomic)
        XCTAssertEqual(RawRecording.recoverableSessions(root:root.appendingPathComponent("pending")).count,1)
        let recovered=try RawRecording(recovering:directory)
        let channels=try decode(RecordingRenderer.render(recovered,keepRaw:true))
        XCTAssertEqual(channels[0].count,144_000,accuracy:1)
        XCTAssertTrue(channels[0][50_000..<94_000].allSatisfy{$0==0})
        XCTAssertEqual(channels[1][72_000],0.125,accuracy:0.0001)
        XCTAssertEqual(channels[0][120_000],0.5,accuracy:0.0001)
        XCTAssertTrue(RawRecording.recoverableSessions(root:root.appendingPathComponent("pending")).isEmpty)
    }
    func testMicrophoneOnlyRecoversAndExportsTrueMono()throws {
        let directory=try { () throws -> URL in
            let r=try RawRecording(session:.microphone,output:root.appendingPathComponent("out"),startHost:start,root:root.appendingPathComponent("pending"))
            try signal(r,channel:0,nominal:24_000,duration:2){Float(0.4*sin(2*Double.pi*660*$0))}
            try r.endSegment(channel:0);try r.checkpoint()
            return r.directory
        }()
        let recovered=try RawRecording(recovering:directory)
        XCTAssertEqual(recovered.manifest.channels,1)
        let url=try RecordingRenderer.render(recovered,keepRaw:true)
        let audio=try AVAudioFile(forReading:url)
        XCTAssertEqual(audio.fileFormat.channelCount,1)
        XCTAssertEqual(audio.fileFormat.sampleRate,48_000)
        XCTAssertEqual(audio.length,96_000,accuracy:1)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("Voice Memo "))
        let b=AVAudioPCMBuffer(pcmFormat:audio.processingFormat,frameCapacity:AVAudioFrameCount(audio.length))!
        try audio.read(into:b)
        let samples=UnsafeBufferPointer(start:b.floatChannelData![0],count:Int(b.frameLength))
        let rms=sqrt(samples.reduce(0.0){$0+Double($1*$1)}/Double(samples.count))
        XCTAssertEqual(rms,0.4/sqrt(2),accuracy:0.001)
        let report=try RawRecording.decoder.decode(RenderReport.self,from:Data(contentsOf:url.deletingPathExtension().appendingPathExtension("json")))
        XCTAssertEqual(report.channels,1);XCTAssertTrue(report.applicationClock.isEmpty)
    }
    func testActiveSessionCannotBeRecoveredByAnotherInstance()throws {
        let r=try raw("Active")
        try signal(r,channel:0,nominal:48_000,duration:0.1){_ in 0.1}
        try r.checkpoint()
        XCTAssertTrue(RawRecording.recoverableSessions(root:root.appendingPathComponent("pending")).isEmpty)
        XCTAssertThrowsError(try RawRecording(recovering:r.directory))
    }
    func testRingOverflowDoesNotOverwriteUnreadSamples()throws {
        let r=try XCTUnwrap(CRRingCreate(2,8));defer{CRRingDestroy(r)}
        var samples:[Float]=[1,2,3,4],out=Array(repeating:Float(0),count:8),info=CRPacketInfo()
        XCTAssertTrue(samples.withUnsafeBufferPointer{CRRingPushMono(r,$0.baseAddress!,4,123,24_000)})
        samples=[5,6,7,8]
        XCTAssertTrue(samples.withUnsafeBufferPointer{CRRingPushMono(r,$0.baseAddress!,4,456,24_000)})
        XCTAssertFalse(samples.withUnsafeBufferPointer{CRRingPushMono(r,$0.baseAddress!,4,789,24_000)})
        XCTAssertEqual(CRRingDroppedFrames(r),4)
        XCTAssertTrue(out.withUnsafeMutableBufferPointer{CRRingPop(r,$0.baseAddress!,8,&info)})
        XCTAssertEqual(Array(out.prefix(4)),[1,2,3,4]);XCTAssertEqual(info.hostTime,123)
        XCTAssertTrue(out.withUnsafeMutableBufferPointer{CRRingPop(r,$0.baseAddress!,8,&info)})
        XCTAssertEqual(Array(out.prefix(4)),[5,6,7,8]);XCTAssertEqual(info.hostTime,456)
    }
    func testCallbackKeepsMicFirstChannelAndDownmixesApp()throws {
        let format=AudioStreamBasicDescription(mSampleRate:48_000,mFormatID:kAudioFormatLinearPCM,mFormatFlags:kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked,mBytesPerPacket:8,mFramesPerPacket:1,mBytesPerFrame:8,mChannelsPerFrame:2,mBitsPerChannel:32,mReserved:0)
        try HAL.validatePCM(format)
        for first in [true,false] {
            let ring=CRRingCreate(4,16)!,context=CRCaptureContextCreate(ring,format,first)!
            defer{CRCaptureContextDestroy(context);CRRingDestroy(ring)}
            var samples:[Float]=[0.5,0.25,-0.5,-0.25]
            var time=AudioTimeStamp();time.mHostTime=42;time.mFlags = .hostTimeValid
            var output=AudioBufferList(mNumberBuffers:0,mBuffers:.init(mNumberChannels:0,mDataByteSize:0,mData:nil))
            samples.withUnsafeMutableBytes { bytes in
                var input=AudioBufferList(mNumberBuffers:1,mBuffers:.init(mNumberChannels:2,mDataByteSize:UInt32(bytes.count),mData:bytes.baseAddress))
                var now=time,stamp=time
                XCTAssertEqual(CRCaptureIOProc(0,&now,&input,&stamp,&output,&time,UnsafeMutableRawPointer(context)),noErr)
            }
            var out=Array(repeating:Float(0),count:16),info=CRPacketInfo()
            XCTAssertTrue(out.withUnsafeMutableBufferPointer{CRRingPop(ring,$0.baseAddress!,16,&info)})
            XCTAssertEqual(info.frames,2);XCTAssertEqual(info.hostTime,42)
            XCTAssertEqual(out[0],first ? 0.5:0.375);XCTAssertEqual(out[1],first ? -0.5:-0.375)
        }
    }
    func testRF64LargeFileAndQuantization()throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let frames:UInt64=1_100_000_000,url=root.appendingPathComponent("large.wav")
        XCTAssertTrue(FileManager.default.createFile(atPath:url.path,contents:WAV.header(frames:frames)))
        let handle=try FileHandle(forWritingTo:url);try handle.truncate(atOffset:80+frames*4);try handle.close()
        let audio=try AVAudioFile(forReading:url)
        XCTAssertEqual(audio.length,AVAudioFramePosition(frames));XCTAssertEqual(audio.fileFormat.channelCount,2)
        XCTAssertEqual(WAV.quantize(.nan),0);XCTAssertEqual(WAV.quantize(.infinity),0)
        XCTAssertEqual(WAV.quantize(2),32767);XCTAssertEqual(WAV.quantize(-2),-32768)
        XCTAssertEqual(WAV.header(frames:1).count,80)
    }
}
