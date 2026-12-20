import AppKit
import SwiftUI

struct LibraryWaveform:View {
    let bins:[Float]
    let fraction:Double
    var body:some View {
        Canvas { context,size in
            guard !bins.isEmpty else { return }
            let step=size.width/Double(bins.count)
            for (index,peak) in bins.enumerated() {
                let height=max(2,min(size.height,Double(peak)*size.height*3))
                let rect=CGRect(x:Double(index)*step,y:(size.height-height)/2,width:max(1,step-1),height:height)
                context.fill(Path(roundedRect:rect,cornerRadius:1),with:.color(.cyan.opacity(Double(index)/Double(bins.count)<=fraction ? 1:0.35)))
            }
        }.frame(height:64).accessibilityLabel("Audio waveform")
    }
}

struct AudioLibraryView:View {
    @ObservedObject var model:AudioLibraryModel
    @ObservedObject var player:AudioLibraryPlayer
    @State private var scrubbing=false
    @State private var scrubPosition:Double=0
    @State private var resumeAfterScrub=false
    @FocusState private var titleFocused:Bool
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                TextField("Search recordings or transcripts",text:$model.search).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search recordings and transcripts")
                Button(action:model.importFiles){Label("Import",systemImage:"square.and.arrow.down")}
                Button(action:model.record){Label("Record",systemImage:"mic.fill")}.buttonStyle(.borderedProminent)
                Button(action:{model.refresh()}){Image(systemName:"arrow.clockwise")}.help("Refresh library").accessibilityLabel("Refresh library")
            }.padding(14)
            Divider()
            HSplitView {
                VStack(spacing:0) {
                    HStack {
                        Picker("Folder",selection:$model.folderFilter) {
                            Text("All recordings").tag("")
                            ForEach(model.folders,id:\.self){Text($0).tag($0)}
                        }.labelsHidden().accessibilityLabel("Filter recordings by folder")
                        Button(action:model.addFolder){Image(systemName:"folder.badge.plus")}.help("New folder").accessibilityLabel("New folder")
                    }.padding(12)
                    List(selection:$model.selectedID) {
                        ForEach(model.filtered) { item in
                            VStack(alignment:.leading,spacing:6) {
                                Text(item.title).font(.system(size:13,weight:.medium)).lineLimit(2)
                                HStack { Text(item.metadata.source);Spacer();Text(AudioTime.string(item.duration)).monospacedDigit() }.font(.system(size:11)).foregroundStyle(.secondary)
                                HStack {
                                    Text(item.metadata.createdAt,format:.dateTime.year().month().day())
                                    Spacer()
                                    Text(model.jobs[item.id] ?? (item.transcript == nil ? "Not transcribed":"Transcript ready"))
                                }.font(.system(size:10)).foregroundStyle(.secondary)
                            }.padding(.vertical,7).tag(item.id)
                        }
                    }.listStyle(.sidebar)
                    HStack {
                        Text("\(model.filtered.count) \(model.filtered.count==1 ? "recording":"recordings")").font(.system(size:11)).foregroundStyle(.secondary)
                        Spacer()
                        if model.loading { ProgressView().controlSize(.small) }
                        Menu {
                            Button("Library & recording folder…",action:model.chooseRoot).disabled(model.running)
                            Button("Local transcription Python…",action:model.chooseRuntime)
                            Button("Reveal in Finder",action:model.reveal)
                        } label:{Image(systemName:"ellipsis.circle")}.menuStyle(.borderlessButton).frame(width:25)
                    }.padding(12)
                }.frame(minWidth:255,idealWidth:290,maxWidth:360)
                if let item=model.selected {
                    detail(item).frame(minWidth:480,maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    ContentUnavailableView("Your audio library",systemImage:"waveform",description:Text("Record audio from the menu bar or import an audio file."))
                        .frame(minWidth:480,maxWidth:.infinity,maxHeight:.infinity)
                }
            }
        }.frame(minWidth:800,minHeight:570)
        .onChange(of:model.renaming) { _,active in titleFocused=active }
        .onExitCommand(perform:model.cancelRename)
        .alert(model.message.map{AudioNotice.failure($0,operation:.library).title} ?? "Audio Library",isPresented:Binding(get:{model.message != nil},set:{if !$0 {model.message=nil}}),presenting:model.message) { detail in
            Button("OK"){model.message=nil}
            Button("Details") {
                let notice=AudioNotice.failure(detail,operation:.library);model.message=nil
                DispatchQueue.main.async { AudioNoticeDetails.show(notice) }
            }
        } message:{detail in Text(AudioNotice.failure(detail,operation:.library).message ?? "")}
    }
    private func detail(_ item:AudioRecord)->some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                if model.renaming {
                    TextField("Recording title",text:$model.titleDraft).textFieldStyle(.roundedBorder).font(.system(size:21,weight:.semibold))
                        .accessibilityLabel("Recording title").focused($titleFocused)
                        .onSubmit(model.rename)
                    Button("Cancel",action:model.cancelRename).keyboardShortcut(.cancelAction)
                    Button("Save",action:model.rename).disabled(model.busy(item.id))
                } else {
                    Text(item.title).font(.system(size:21,weight:.semibold)).frame(maxWidth:.infinity,alignment:.leading)
                        .onTapGesture(count:2,perform:model.beginRename).help("Double-click to rename")
                    Button("Rename",action:model.beginRename).disabled(model.busy(item.id))
                }
            }
            HStack {
                Text("\(item.metadata.source) · \(Int(item.sampleRate/1000)) kHz · \(item.channels==1 ? "Mono":"Stereo")")
                Spacer()
                Button("Show file",action:model.reveal).buttonStyle(.link)
                Menu("Export") {
                    Button("Original audio…"){model.export(.audio)}
                    Divider()
                    Button("Markdown transcript…"){model.export(.markdown)}.disabled(item.transcript == nil)
                    Button("Plain text…"){model.export(.text)}.disabled(item.transcript == nil)
                    Button("Timestamped JSON…"){model.export(.json)}.disabled(item.transcript == nil)
                    Button("Raw Whisper results…"){model.export(.raw)}.disabled(item.transcript == nil)
                }
            }.font(.system(size:12)).foregroundStyle(.secondary)
            HStack {
                Picker("Folder",selection:Binding(get:{item.metadata.folder},set:model.move)) {
                    ForEach(model.folders,id:\.self){Text($0).tag($0)}
                }.frame(maxWidth:210)
                Spacer()
                Picker("Language",selection:$model.language) { Text("German").tag("de");Text("English").tag("en");Text("Auto").tag("auto") }.labelsHidden().frame(width:110).accessibilityLabel("Transcription language")
                Button(action:model.transcribe){Label(item.transcript == nil ? "Transcribe":"Transcribe again",systemImage:"text.bubble")}.disabled(model.busy(item.id))
            }.controlSize(.small)
            playback(item)
            if let error=player.error { AudioNoticeView(notice:.failure(error,operation:.playback)) }
            if let error=model.transcriptionFailures[item.id] {
                AudioNoticeView(notice:.failure(error,operation:.library),retry:model.transcribe)
            }
            if let id=model.activeJobID {
                VStack(alignment:.leading,spacing:6) {
                    HStack { Text(model.stage).font(.system(size:12));Spacer();Button("Cancel",action:model.cancelTranscription).controlSize(.small) }
                    ProgressView(value:model.progress)
                    if id != item.id { Text("Transcribing another recording in the queue").font(.system(size:11)).foregroundStyle(.secondary) }
                }
            }
            Divider()
            if let transcript=item.transcript {
                TranscriptView(transcript:transcript,player:player)
            } else {
                VStack(spacing:12) {
                    Image(systemName:"text.quote").font(.system(size:28)).foregroundStyle(.secondary)
                    Text("Create a transcript on this Mac").font(.headline)
                    Text("German is selected by default. Timestamped text is saved beside the original audio.").font(.system(size:12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            if let notice=AudioNotice.capture(item.notes,saved:true) { AudioNoticeView(notice:notice) }
        }.padding(22)
    }
    private func playback(_ item:AudioRecord)->some View {
        VStack(spacing:7) {
            LibraryWaveform(bins:model.waveform,fraction:item.duration>0 ? player.position/item.duration:0)
            Slider(value:Binding(get:{scrubbing ? scrubPosition:player.position},set:{scrubPosition=$0}),in:0...max(0.01,item.duration),onEditingChanged:{editing in
                if editing { scrubPosition=player.position;resumeAfterScrub=player.playing;player.pause();scrubbing=true }
                else { scrubbing=false;player.seek(scrubPosition);if resumeAfterScrub {player.play()} }
            }).disabled(player.preparing).accessibilityLabel("Playback position")
            HStack { Text(AudioTime.string(scrubbing ? scrubPosition:player.position));Spacer();Text(AudioTime.string(item.duration)) }.font(.system(size:10).monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing:12) {
                Button(action:player.toggle){Label(player.playing ? "Pause":"Play",systemImage:player.playing ? "pause.fill":"play.fill")}.disabled(player.preparing)
                if player.preparing { ProgressView().controlSize(.small) }
                Button {player.seek(player.position-10)} label:{Image(systemName:"gobackward.10")}.help("Back 10 seconds").accessibilityLabel("Back 10 seconds")
                Button {player.seek(player.position+10)} label:{Image(systemName:"goforward.10")}.help("Forward 10 seconds").accessibilityLabel("Forward 10 seconds")
                Spacer()
                Picker("Speed",selection:$player.rate) { ForEach([Float(0.75),1,1.25,1.5,2],id:\.self){Text(String(format:"%g×",$0)).tag($0)} }.frame(width:115)
                Picker("Listen",selection:Binding(get:{player.channel},set:model.changeChannel)) { ForEach(PlaybackChannel.allCases){Text($0.rawValue).tag($0)} }.labelsHidden().frame(width:145).disabled(item.channels<2).accessibilityLabel("Playback channel")
            }.controlSize(.small)
        }
    }
}

@MainActor final class AudioLibraryController:NSWindowController,NSWindowDelegate {
    let model:AudioLibraryModel
    init(root:@escaping()->URL,record:@escaping()->Void) {
        model=AudioLibraryModel(root:root,record:record)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:1030,height:700),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        window.title="Audio Recorder · Library";window.isReleasedWhenClosed=false;window.setFrameAutosaveName("AudioLibraryWindow")
        window.contentView=NSHostingView(rootView:AudioLibraryView(model:model,player:model.player))
        super.init(window:window);window.delegate=self;window.center()
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not supported")}
    func show(){model.refresh();showWindow(nil);window?.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
    func windowWillClose(_ notification:Notification){model.cancelRename();model.player.pause()}
}
