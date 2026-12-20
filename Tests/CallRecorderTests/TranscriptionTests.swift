import XCTest
@testable import CallRecorder

final class TranscriptionTests:XCTestCase {
    func testInvalidResultRetainsDecoderDiagnosticsEvenWhenWorkerExitsSuccessfully()throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptionInvalidResult-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let script=root.appendingPathComponent("invalid.sh"),jobs=root.appendingPathComponent("jobs")
        try "printf '%s' '{\"language\":\"de\",\"model\":\"test\",\"segments\":[],\"raw_chunks\":[{\"avg_logprob\":NaN}]}' > \"$3\"\n".write(to:script,atomically:true,encoding:.utf8)
        let item=AudioRecord(url:root.appendingPathComponent("test.wav"),metadata:.init(title:"Test",source:"Microphone",createdAt:Date()),duration:1,channels:1,sampleRate:16000,bytes:0,notes:[])
        let runner=LocalTranscription(python:URL(fileURLWithPath:"/bin/sh"),worker:script,jobs:jobs)
        XCTAssertThrowsError(try runner.run(item:item,language:"de")) { error in
            XCTAssertTrue(error.localizedDescription.contains("Invalid worker result"))
            XCTAssertTrue(error.localizedDescription.contains("exit code 0"))
            XCTAssertTrue(error.localizedDescription.contains("last-failure.log"))
        }
        let log=try String(contentsOf:jobs.appendingPathComponent("last-failure.log"),encoding:.utf8)
        XCTAssertTrue(log.contains("DecodingError"))
        XCTAssertTrue(log.contains("not valid JSON"))
    }

    func testWorkerFailureKeepsCompleteDiagnosticsAfterScratchCleanup()throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptionFailure-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let script=root.appendingPathComponent("fail.sh"),jobs=root.appendingPathComponent("jobs")
        // Exceeds typical pipe capacity, with the useful error at the very end.
        try "head -c 200000 /dev/zero >&2\nprintf '\\nFINAL WORKER ERROR\\n' >&2\nexit 23\n".write(to:script,atomically:true,encoding:.utf8)
        let item=AudioRecord(url:root.appendingPathComponent("test.wav"),metadata:.init(title:"Test",source:"Microphone",createdAt:Date()),duration:1,channels:1,sampleRate:16000,bytes:0,notes:[])
        let runner=LocalTranscription(python:URL(fileURLWithPath:"/bin/sh"),worker:script,jobs:jobs)
        XCTAssertThrowsError(try runner.run(item:item,language:"de")) { error in
            XCTAssertTrue(error.localizedDescription.contains("exit code 23"))
            XCTAssertTrue(error.localizedDescription.contains("FINAL WORKER ERROR"))
            XCTAssertTrue(error.localizedDescription.contains("last-failure.log"))
        }
        let log=jobs.appendingPathComponent("last-failure.log")
        let diagnostic=try String(contentsOf:log,encoding:.utf8)
        XCTAssertGreaterThan(diagnostic.utf8.count,200000)
        XCTAssertTrue(diagnostic.hasSuffix("FINAL WORKER ERROR\n"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:jobs.path),["last-failure.log"])
        let attributes=try FileManager.default.attributesOfItem(atPath:log.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue,0o600)
    }

    /// Opt in with a local fixture; exercises the same launcher used by the Library.
    func testLocalRuntimeEndToEnd()throws {
        guard let path=ProcessInfo.processInfo.environment["AUDIO_TRANSCRIPTION_FIXTURE"] else {
            throw XCTSkip("Set AUDIO_TRANSCRIPTION_FIXTURE to exercise the local Whisper runtime.")
        }
        let item=try AudioLibraryStore.read(URL(fileURLWithPath:path))
        let transcript=try LocalTranscription().run(item:item,language:"de")
        XCTAssertEqual(transcript.language,"de")
        XCTAssertEqual(transcript.model,"mlx-community/whisper-large-v3-mlx")
        XCTAssertTrue(transcript.segments.allSatisfy {$0.start>=0 && $0.end<item.duration+2})
        if ProcessInfo.processInfo.environment["AUDIO_TRANSCRIPTION_EXPECT_SPEECH"]=="1" {
            XCTAssertFalse(transcript.segments.isEmpty)
        }
    }
}
