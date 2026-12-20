import XCTest
import AppKit
import SwiftUI
@testable import CallRecorder

final class NoticeTests:XCTestCase {
    @MainActor func testLongDiagnosticsDoNotExpandTheNoticeCard()throws {
        _ = NSApplication.shared
        let notice=try XCTUnwrap(AudioNotice.capture(screenshotWarnings,saved:true))
        let host=NSHostingView(rootView:AudioNoticeView(notice:notice,dismiss:{}).padding(12).frame(width:426,alignment:.leading)
            .background(Color.orange.opacity(0.1),in:RoundedRectangle(cornerRadius:8)).padding(12).background(Color.white).environment(\.colorScheme,.light))
        host.appearance=NSAppearance(named:.aqua)
        host.setFrameSize(NSSize(width:450,height:140));host.layoutSubtreeIfNeeded()
        let height=host.fittingSize.height
        XCTAssertLessThan(height,125,"Technical details must not grow the compact notice.")
        XCTAssertGreaterThan(height,40)
        if let output=ProcessInfo.processInfo.environment["AUDIO_NOTICE_PREVIEW"] {
            host.setFrameSize(NSSize(width:450,height:height));host.layoutSubtreeIfNeeded()
            let bitmap=try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
            host.cacheDisplay(in:host.bounds,to:bitmap)
            let png=try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
            try png.write(to:URL(fileURLWithPath:output))
        }
    }
    private let screenshotWarnings=[
        "Microphone restarted or had a timestamp gap; timing was preserved.",
        "Call audio restarted or had a timestamp gap; timing was preserved.",
        "The incoming buffer dropped 27648 frames; the sources were retained.",
        "The output device or capture format changed; incoming audio resumed on the same timeline.",
        "A device changed its PCM format; 65536 uncertain frames were discarded and the gap was preserved.",
        "The microphone buffer dropped 59392 frames; the sources were retained.",
        "The microphone device or format changed; its new audio was placed on the same timeline."
    ]
    func testScreenshotBecomesOneClearWarningWithoutLosingDiagnostics()throws {
        let notice=try XCTUnwrap(AudioNotice.capture(screenshotWarnings,saved:true))
        XCTAssertEqual(notice.title,"Saved with audio gaps")
        XCTAssertEqual(notice.message,"Some sound may be missing.")
        XCTAssertEqual(notice.severity,.warning)
        XCTAssertNil(notice.permission)
        XCTAssertEqual(notice.details,screenshotWarnings)
        XCTAssertFalse((notice.title+(notice.message ?? "")).contains("frames"))
    }
    func testRoutineChangesAreInformationalButNeverMaskLossOrUnknownWarnings()throws {
        let routine=[screenshotWarnings[3],screenshotWarnings[6],"An audio device format changed; capture resumed."]
        XCTAssertEqual(AudioNotice.capture(routine,saved:true)?.severity,.information)
        XCTAssertEqual(AudioNotice.capture(routine,saved:false)?.title,"Audio device changed")
        XCTAssertEqual(AudioNotice.capture(routine+[screenshotWarnings[2]],saved:true)?.severity,.warning)
        XCTAssertEqual(AudioNotice.capture(["Future unknown capture problem"],saved:true)?.severity,.warning)
        XCTAssertNil(AudioNotice.capture([],saved:true))
    }
    func testPermissionActionRequiresAnActualAudioAccessDenial() {
        XCTAssertEqual(AudioNotice.failure("Allow Audio Recorder’s Microphone permission in System Settings → Privacy & Security, then retry.",operation:.start).permission,.microphone)
        XCTAssertEqual(AudioNotice.failure("System audio permission denied",operation:.start).permission,.systemAudio)
        XCTAssertNil(AudioNotice.failure("Read audio device failed (-50). Check microphone and system audio permissions in Privacy & Security.",operation:.start).permission)
        XCTAssertNil(AudioNotice.failure("File access denied",operation:.save).permission)
        XCTAssertEqual(AudioNotice.failure("The selected microphone is disconnected. Reconnect it or choose another microphone.",operation:.start).title,"Microphone not connected")
    }
    func testTranscriptionTracebackStaysInDetails() {
        let detail="Local transcription failed. Traceback (most recent call last):\nRuntimeError: something failed\n"+String(repeating:"raw stack frame\n",count:50)
        let notice=AudioNotice.failure(detail,operation:.library)
        XCTAssertEqual(notice.title,"Transcription couldn’t finish")
        XCTAssertEqual(notice.message,"Your original audio is unchanged.")
        XCTAssertEqual(notice.details,[detail])
    }
    @MainActor func testCurrentInputFailureSurvivesUnrelatedRecoveryAndIsRememberedOnSave() {
        let model=RecorderModel();defer {model.engine.shutdown()}
        model.handle(.started(inputName:"Test microphone"))
        model.handle(.warning("Microphone disconnected. Incoming audio is still recording."))
        model.handle(.warning("Audio output changed. Incoming capture resumed."))
        XCTAssertEqual(model.notice?.title,"Microphone isn’t recording")
        model.handle(.warning("Microphone changed to Test microphone. Recording continues."))
        XCTAssertEqual(model.notice?.severity,.information)
        model.handle(.saved(FileManager.default.temporaryDirectory.appendingPathComponent("notice-test.wav"),[]))
        XCTAssertEqual(model.notice?.title,"Saved with audio gaps")
        model.dismissNotice();XCTAssertNil(model.notice)
    }
    @MainActor func testRepeatedDropWarningIsDeduplicatedAndNotHiddenByADeviceChange() {
        let model=RecorderModel();defer {model.engine.shutdown()}
        model.handle(.started(inputName:"Test microphone"))
        for _ in 0..<10 { model.handle(.warning("The microphone writer fell behind. Captured audio is being kept for recovery.")) }
        model.handle(.warning("Audio output changed. Incoming capture resumed."))
        XCTAssertEqual(model.notice?.title,"Audio gaps detected")
        XCTAssertEqual(model.notice?.details.count,2)
        model.handle(.saved(FileManager.default.temporaryDirectory.appendingPathComponent("notice-test.wav"),screenshotWarnings))
        XCTAssertEqual(model.notice?.title,"Saved with audio gaps")
    }
}
