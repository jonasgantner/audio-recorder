import AppKit
import SwiftUI

/// User-facing summaries are separate from the original capture/report diagnostics.
struct AudioNotice:Equatable {
    enum Severity { case information,warning,error }
    enum Operation { case start,recording,save,pause,resume,recovery,library,playback,general }
    enum Permission { case microphone,systemAudio }
    var title:String
    var message:String?=nil
    var severity:Severity = .warning
    var details:[String]
    var permission:Permission?=nil

    static func unique(_ details:[String])->[String] {
        var seen=Set<String>()
        return details.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    static func capture(_ diagnostics:[String],saved:Bool)->Self? {
        let details=unique(diagnostics)
        guard !details.isEmpty else { return nil }
        let text=details.joined(separator:"\n").lowercased()
        let missingMic=text.contains("microphone unavailable") || text.contains("microphone disconnected")
        let missingApp=text.contains("incoming capture is unavailable")
        let gaps=["dropped", "frames were discarded", "uncertain frames", "timestamp gap", "omitted during recovery", "no complete timestamp", "writer fell behind"].contains { text.contains($0) }
        if saved && (gaps || missingMic || missingApp) {
            return .init(title:"Saved with audio gaps",message:"Some sound may be missing.",details:details)
        }
        if !saved,missingMic || missingApp {
            if missingMic && missingApp { return .init(title:"No sound is being recorded",message:"Reconnect your mic and check the app’s audio.",details:details) }
            if missingMic { return .init(title:"Microphone isn’t recording",message:"Reconnect your microphone.",details:details) }
            return .init(title:"App audio isn’t recording",message:"Check the app’s sound and audio access.",details:details)
        }
        if gaps { return .init(title:"Audio gaps detected",message:"Some sound may be missing.",details:details) }
        if text.contains("fallback timestamps") { return .init(title:saved ? "Saved — check the recording":"Check the recording",message:"Audio timing may be affected.",details:details) }
        if text.contains("recovered after an interruption") { return .init(title:"Recording recovered",message:"The end may be missing.",details:details) }
        let routine=details.allSatisfy { item in
            let value=item.lowercased()
            return value.contains("microphone changed to ") || value.contains("audio output changed.") || value.contains("new audio was placed on the same timeline") || value.contains("incoming audio resumed on the same timeline") || value=="an audio device format changed; capture resumed."
        }
        if routine { return .init(title:saved ? "Recording saved":"Audio device changed",message:saved ? nil:"Recording continues.",severity:.information,details:details) }
        return .init(title:saved ? "Saved — check the recording":"Check the recording",message:"An audio problem was detected.",details:details)
    }
    static func failure(_ detail:String,operation:Operation)->Self {
        let text=detail.lowercased(),details=[detail]
        // A generic HAL error may suggest checking permissions. That is not proof
        // that permission was denied, so only offer Settings for explicit denials.
        if text.contains("allow audio recorder’s microphone permission") {
            return .init(title:"Microphone access is off",message:"Allow it in System Settings.",severity:.error,details:details,permission:.microphone)
        }
        if ["permission denied","not authorized","access denied"].contains(where:{text.contains($0)}),text.contains("microphone") || text.contains("system audio") || text.contains("tap") {
            let audio=text.contains("system audio") || text.contains("tap")
            return .init(title:audio ? "App audio access is off":"Access was denied",message:"Check access in System Settings.",severity:.error,details:details,permission:audio ? .systemAudio:(text.contains("microphone") ? .microphone:nil))
        }
        if text.contains("selected microphone is disconnected") || text.contains("connect a microphone to record") {
            return .init(title:"Microphone not connected",message:"Reconnect it or choose another mic.",severity:.error,details:details)
        }
        if text.contains("microphone format is still changing") {
            return .init(title:"Microphone isn’t ready",message:"Wait a moment and try again.",severity:.error,details:details)
        }
        if ["no space left","disk is full","not enough space"].contains(where:{text.contains($0)}) {
            return .init(title:"Not enough disk space",message:"Free up space before recording again.",severity:.error,details:details)
        }
        if text.contains("name already exists") || text.contains("with that name already exists") {
            return .init(title:"That name is already in use",message:"Choose a different name.",severity:.error,details:details)
        }
        if text.contains("1–200 bytes") { return .init(title:"That name isn’t valid",message:"Use a shorter name without slashes or colons.",severity:.error,details:details) }
        if text.contains("local whisper runtime is unavailable") { return .init(title:"Transcription isn’t set up",message:"Your original audio is unchanged.",severity:.error,details:details) }
        if text.contains("audio output changed. press play") { return .init(title:"Audio output changed",message:"Press Play to continue.",severity:.information,details:details) }
        if text.contains("transcription") { return .init(title:"Transcription couldn’t finish",message:"Your original audio is unchanged.",severity:.error,details:details) }
        if text.contains("wait for the current recording action") { return .init(title:"Please wait",message:"Finishing the recording.",severity:.information,details:details) }
        if text.contains(" is not installed.") { return .init(title:"App not installed",message:"Install the selected app to record it.",severity:.error,details:details) }
        let title:String
        switch operation {
        case .start:title="Couldn’t start recording"
        case .recording:title="Recording stopped unexpectedly"
        case .save:title="Couldn’t save the recording"
        case .pause:title="Couldn’t pause the recording"
        case .resume:title="Couldn’t resume recording"
        case .recovery:title="Couldn’t recover the recording"
        case .playback:title="Couldn’t play this recording"
        case .library,.general:title="Couldn’t complete that action"
        }
        let kept=text.contains("kept") || text.contains("preserved")
        return .init(title:title,message:kept ? "Your audio may still be recoverable.":"See Details for more information.",severity:.error,details:details)
    }
}

struct AudioNoticeView:View {
    let notice:AudioNotice
    var openPermissions:(AudioNotice.Permission)->Void = { _ in }
    var retry:(()->Void)?=nil
    var dismiss:(()->Void)?=nil
    private var color:Color { notice.severity == .information ? .secondary:.orange }
    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            Label { Text(notice.title).foregroundStyle(.primary) } icon: {
                Image(systemName:notice.severity == .information ? "checkmark.circle":"exclamationmark.triangle").foregroundStyle(color)
            }.font(.system(size:12,weight:.medium))
            if let message=notice.message { Text(message).font(.system(size:11)).foregroundStyle(.secondary) }
            HStack(spacing:12) {
                Button("Details") { AudioNoticeDetails.show(notice) }
                if let permission=notice.permission { Button("Open Settings") { openPermissions(permission) } }
                if let retry { Button("Try again",action:retry) }
                if let dismiss { Button("Dismiss",action:dismiss) }
            }.buttonStyle(.link).controlSize(.small).font(.system(size:11))
        }.fixedSize(horizontal:false,vertical:true)
    }
}

@MainActor enum AudioNoticeDetails {
    static func show(_ notice:AudioNotice) {
        let alert=NSAlert();alert.messageText=notice.title
        alert.informativeText="Technical details";alert.addButton(withTitle:"Done")
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:480,height:240))
        scroll.hasVerticalScroller=true;scroll.borderType = .bezelBorder
        let text=NSTextView(frame:scroll.bounds)
        text.isEditable=false;text.isSelectable=true;text.font = .monospacedSystemFont(ofSize:11,weight:.regular)
        text.textContainerInset=NSSize(width:8,height:8)
        text.isVerticallyResizable=true;text.isHorizontallyResizable=false;text.autoresizingMask=[.width]
        text.minSize=NSSize(width:0,height:scroll.bounds.height)
        text.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView=true
        text.string=notice.details.joined(separator:"\n\n");text.sizeToFit()
        scroll.documentView=text;alert.accessoryView=scroll;alert.runModal()
    }
}
