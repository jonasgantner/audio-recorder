import XCTest
import AVFoundation
import CoreAudio
import RealtimeAudio
@testable import CallRecorder

final class LibraryTests:XCTestCase {
    @MainActor func testRenameCancelAndCommitEndEditingWithoutLosingAudio()async throws {
        let original=try fixture(),bytes=try Data(contentsOf:original)
        let model=AudioLibraryModel(root:{self.root},record:{})
        defer { model.shutdown() }
        model.refresh()
        for _ in 0..<100 {
            if !model.loading { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertNotNil(model.selected)
        model.beginRename();model.titleDraft="Discarded draft";model.cancelRename()
        XCTAssertFalse(model.renaming)
        XCTAssertEqual(model.titleDraft,"Original")
        XCTAssertEqual(try Data(contentsOf:original),bytes)
        model.beginRename();model.titleDraft="Saved title";model.rename()
        XCTAssertFalse(model.renaming)
        XCTAssertEqual(model.selected?.title,"Saved title")
        XCTAssertEqual(try Data(contentsOf:XCTUnwrap(model.selected?.url)),bytes)
        model.beginRename();model.rename()
        XCTAssertFalse(model.renaming,"Return with an unchanged name must also exit editing.")
        model.beginRename();model.titleDraft="Unsaved at close"
        let controller=AudioLibraryController(root:{self.root},record:{})
        controller.model.renaming=true;controller.model.titleDraft="Unsaved at close"
        controller.window?.close()
        XCTAssertFalse(controller.model.renaming,"Closing the Library must cancel its editor.")
        controller.model.shutdown()
    }
    func testAutomaticMicrophoneAvoidsBluetoothButRespectsExplicitChoice()throws {
        let bluetooth=RecordingInput(device:1,id:"headset",name:"Headset",transport:kAudioDeviceTransportTypeBluetooth)
        let builtIn=RecordingInput(device:2,id:"builtin",name:"Built-in",transport:kAudioDeviceTransportTypeBuiltIn)
        let usb=RecordingInput(device:3,id:"usb",name:"USB",transport:kAudioDeviceTransportTypeUSB)
        let devices=[bluetooth,builtIn,usb]
        XCTAssertEqual(try HAL.selectRecordingInput(devices:devices,systemInput:1),builtIn)
        XCTAssertEqual(try HAL.selectRecordingInput(devices:[bluetooth,usb],systemInput:1),usb)
        XCTAssertEqual(try HAL.selectRecordingInput(devices:devices,systemInput:3),usb)
        XCTAssertEqual(try HAL.selectRecordingInput(devices:devices,systemInput:1,preference:"system"),bluetooth)
        XCTAssertEqual(try HAL.selectRecordingInput(devices:devices,systemInput:3,preference:"headset"),bluetooth)
        XCTAssertThrowsError(try HAL.selectRecordingInput(devices:devices,systemInput:3,preference:"missing"))
    }
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("AudioLibraryTests-"+UUID().uuidString)
    func fixture(_ name:String="Original",seconds:Double=2)throws->URL {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let url=root.appendingPathComponent(name+".wav"),frames=Int(seconds*48_000)
        var data=WAV.header(frames:UInt64(frames))
        for i in 0..<frames {
            var left=WAV.quantize(Float(0.25*sin(2*Double.pi*600*Double(i)/48_000))).littleEndian
            var right=WAV.quantize(Float(0.5*sin(2*Double.pi*1000*Double(i)/48_000))).littleEndian
            withUnsafeBytes(of:&left){data.append(contentsOf:$0)};withUnsafeBytes(of:&right){data.append(contentsOf:$0)}
        }
        try data.write(to:url)
        return url
    }
    func testRenamePreservesAudioIdentityTranscriptAndCaptureReport()throws {
        let original=try fixture(),audio=try Data(contentsOf:original)
        try JSONSerialization.data(withJSONObject:["application":"Discord","output":original.path]).write(to:AudioLibraryStore.sidecar(original,"json"))
        let record=try AudioLibraryStore.read(original)
        let transcript=AudioTranscript(language:"de",model:"test",segments:[.init(start:0.2,end:1.2,text:"Die Aufnahme bleibt erhalten.",source:"Mic")])
        try AudioLibraryStore.saveTranscript(transcript,for:record)
        var loaded=try AudioLibraryStore.read(original);loaded=try AudioLibraryStore.move(loaded,to:"Work")
        let renamed=try AudioLibraryStore.rename(loaded,to:"Neue Planung")
        XCTAssertEqual(renamed.id,record.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath:original.path))
        XCTAssertEqual(try Data(contentsOf:renamed.url),audio)
        let reloaded=try AudioLibraryStore.read(renamed.url)
        XCTAssertEqual(reloaded.metadata.folder,"Work");XCTAssertEqual(reloaded.transcript,transcript)
        XCTAssertTrue(try String(contentsOf:AudioLibraryStore.sidecar(renamed.url,"transcript.md"),encoding:.utf8).contains("# Neue Planung"))
        let report=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:AudioLibraryStore.sidecar(renamed.url,"json"))) as? [String:Any])
        XCTAssertEqual(report["output"] as? String,renamed.url.path)
        XCTAssertEqual(try AudioLibraryStore.scan(root).count,1)
    }
    func testRenameCollisionAndInvalidNamesDoNotDamageOriginals()throws {
        let first=try fixture("First"),second=try fixture("Second")
        let record=try AudioLibraryStore.read(first),before=try Data(contentsOf:second)
        XCTAssertThrowsError(try AudioLibraryStore.rename(record,to:"Second"))
        XCTAssertThrowsError(try AudioLibraryStore.rename(record,to:"../outside"))
        XCTAssertTrue(FileManager.default.fileExists(atPath:first.path))
        XCTAssertEqual(try Data(contentsOf:second),before)
    }
    func testChannelListeningActuallySelectsTheRequestedSignal()throws {
        let source=try fixture(),right=root.appendingPathComponent("right.caf")
        try AudioChannelFile.make(source:source,channel:1,destination:right)
        let file=try AVAudioFile(forReading:right)
        XCTAssertEqual(file.fileFormat.channelCount,1);XCTAssertEqual(file.length,96_000)
        let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
        try file.read(into:buffer)
        var real=[Double](repeating:0,count:2),imaginary=real
        let tones=[600.0,1000.0]
        for i in 0..<Int(buffer.frameLength) {
            let x=Double(buffer.floatChannelData![0][i])
            for j in 0..<2 { let phase=2*Double.pi*tones[j]*Double(i)/48_000;real[j] += x*cos(phase);imaginary[j] += x*sin(phase) }
        }
        let wrong=real[0]*real[0]+imaginary[0]*imaginary[0],correct=real[1]*real[1]+imaginary[1]*imaginary[1]
        XCTAssertLessThan(10*log10(max(1e-20,wrong)/correct),-80)
    }
    func testPauseClockExcludesPausedTimeAndWarmupSamples()throws {
        let unit=CRHostSeconds(1)
        func host(_ s:Double)->UInt64 { UInt64(1_000_000_000_000)+UInt64((s/unit).rounded()) }
        var clock=CaptureClock(start:host(0))
        clock.pause(at:host(2));XCTAssertEqual(clock.elapsed(at:host(7)),2,accuracy:1e-6)
        clock.resume(at:host(7));XCTAssertEqual(clock.elapsed(at:host(9)),4,accuracy:1e-6)
        let slice=try XCTUnwrap(clock.slice(host:host(6.99),frames:960,rate:48_000))
        XCTAssertEqual(slice.skip,480,accuracy:1);XCTAssertEqual(Int(slice.frames),480,accuracy:1)
        XCTAssertEqual(CRHostSeconds(slice.host-host(0)),2,accuracy:1.0/48_000)
        let end=try XCTUnwrap(clock.slice(host:host(8),frames:960,rate:48_000,until:host(8.01)))
        XCTAssertEqual(Int(end.frames),480,accuracy:1)
        XCTAssertNil(clock.slice(host:host(8.02),frames:960,rate:48_000,until:host(8.01)))
        clock.pause(at:host(9));XCTAssertEqual(CRHostSeconds(clock.end(at:host(20))-host(0)),4,accuracy:1e-6)
    }
}
