import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

@MainActor final class AudioLibraryModel: ObservableObject {
    @Published private(set) var items:[AudioRecord]=[]
    @Published var selectedID:UUID? { didSet { if oldValue != selectedID { loadSelection() } } }
    @Published var search=""
    @Published var folderFilter=""
    @Published var folders=["Inbox","Work","Personal"]
    @Published var titleDraft=""
    @Published var renaming=false
    @Published var waveform:[Float]=[]
    @Published var loading=false
    @Published var message:String?
    @Published var language="de"
    @Published private(set) var jobs:[UUID:String]=[:]
    @Published private(set) var transcriptionFailures:[UUID:String]=[:]
    @Published private(set) var activeJobID:UUID?
    @Published private(set) var progress:Double=0
    @Published private(set) var stage=""
    let player=AudioLibraryPlayer()
    let root:()->URL
    let record:()->Void
    private var refreshID=UUID()
    private var pending:[(AudioRecord,String)]=[]
    private var runner:LocalTranscription?
    private var shuttingDown=false
    init(root:@escaping()->URL,record:@escaping()->Void) { self.root=root;self.record=record }
    var selected:AudioRecord? { items.first{$0.id==selectedID} }
    var filtered:[AudioRecord] {
        items.filter { (folderFilter.isEmpty || $0.metadata.folder==folderFilter) && (search.isEmpty || $0.searchable.localizedCaseInsensitiveContains(search)) }
    }
    var running:Bool { activeJobID != nil || !pending.isEmpty }
    func busy(_ id:UUID)->Bool { activeJobID==id || pending.contains{$0.0.id==id} }
    func refresh(select url:URL? = nil) {
        refreshID=UUID();let token=refreshID,directory=root();loading=true
        Task {
            do {
                let result=try await Task.detached(priority:.userInitiated){try AudioLibraryStore.scan(directory)}.value
                guard token==refreshID else { return }
                items=result;loading=false
                let remembered=UserDefaults.standard.stringArray(forKey:"audioLibraryFolders") ?? []
                folders=Array(Set(["Inbox","Work","Personal"]+remembered+result.map{$0.metadata.folder})).sorted()
                if let url,let item=result.first(where:{$0.url==url}) { selectedID=item.id }
                else if selectedID == nil || !result.contains(where:{$0.id==selectedID}) { selectedID=result.first?.id }
            } catch { if token==refreshID { loading=false;message=error.localizedDescription } }
        }
    }
    private func loadSelection() {
        renaming=false
        guard let selected else { player.stop();titleDraft="";waveform=[];return }
        titleDraft=selected.title;waveform=[];player.load(selected)
        let id=selected.id,url=selected.url
        Task {
            let bins=await Task.detached(priority:.utility){AudioChannelFile.waveform(url)}.value
            if selectedID==id { waveform=bins }
        }
    }
    func beginRename() {
        guard let item=selected,!busy(item.id) else { return }
        titleDraft=item.title;renaming=true
    }
    func cancelRename() { titleDraft=selected?.title ?? "";renaming=false }
    func rename() {
        guard let item=selected,!busy(item.id) else { return }
        guard titleDraft != item.title else { cancelRename();return }
        do {
            player.pause()
            let renamed=try AudioLibraryStore.rename(item,to:titleDraft)
            replace(renamed);titleDraft=renamed.title;renaming=false;player.load(renamed,preservePosition:true)
        } catch { message=error.localizedDescription }
    }
    private func replace(_ item:AudioRecord) { if let index=items.firstIndex(where:{$0.id==item.id}) { items[index]=item } }
    func move(to folder:String) {
        guard let item=selected else { return }
        do { replace(try AudioLibraryStore.move(item,to:folder)) } catch { message=error.localizedDescription }
    }
    func addFolder() {
        let alert=NSAlert();alert.messageText="New library folder"
        alert.informativeText="Folders organize recordings inside this library. Audio files remain in your recording directory."
        let field=NSTextField(frame:NSRect(x:0,y:0,width:280,height:24));field.placeholderString="Folder name";alert.accessoryView=field
        alert.addButton(withTitle:"Create");alert.addButton(withTitle:"Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            do {
                let name=try AudioLibraryStore.validName(field.stringValue)
                folders=Array(Set(folders+[name])).sorted();UserDefaults.standard.set(folders,forKey:"audioLibraryFolders")
            } catch { message=error.localizedDescription }
        }
    }
    func importFiles() {
        let panel=NSOpenPanel();panel.canChooseDirectories=false;panel.allowsMultipleSelection=true
        panel.allowedContentTypes=[.audio];panel.prompt="Import audio"
        if panel.runModal() == .OK {
            let urls=panel.urls,directory=root()
            Task {
                do {
                    let imported=try await Task.detached(priority:.userInitiated){try urls.map { source -> URL in
                        _ = try AVAudioFile(forReading:source)
                        return try AudioLibraryStore.importAudio(source,into:directory)
                    }}.value
                    refresh(select:imported.last)
                } catch { message=error.localizedDescription }
            }
        }
    }
    func chooseRoot() {
        guard !running else { return }
        let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.canCreateDirectories=true
        panel.directoryURL=root();panel.prompt="Use for recordings and library"
        if panel.runModal() == .OK,let url=panel.url {
            UserDefaults.standard.set(url.path,forKey:"recordingFolder");selectedID=nil;refresh()
        }
    }
    func reveal() { if let selected { NSWorkspace.shared.activateFileViewerSelecting([selected.url]) } else { NSWorkspace.shared.open(root()) } }
    func changeChannel(_ channel:PlaybackChannel) { if let selected { player.load(selected,channel:channel,preservePosition:true) } }
    func transcribe() {
        guard let selected,!busy(selected.id) else { return }
        transcriptionFailures[selected.id]=nil
        jobs[selected.id]="Queued";pending.append((selected,language));startNext()
    }
    private func startNext() {
        guard !shuttingDown,activeJobID == nil,!pending.isEmpty else { return }
        let (item,language)=pending.removeFirst(),worker=LocalTranscription()
        runner=worker;activeJobID=item.id;jobs[item.id]="Transcribing";progress=0;stage="Starting local Whisper"
        worker.onProgress={ [weak self] update in Task { @MainActor in
            guard let self,self.activeJobID==item.id else { return };self.progress=update.fraction;self.stage=update.stage
        } }
        Task {
            do {
                let transcript=try await Task.detached(priority:.userInitiated){try worker.run(item:item,language:language)}.value
                var updated=items.first(where:{$0.id==item.id}) ?? item
                try AudioLibraryStore.saveTranscript(transcript,for:updated)
                updated.transcript=transcript;replace(updated);jobs[item.id]=transcript.segments.isEmpty ? "No speech found":"Transcript ready"
            } catch {
                jobs[item.id]=error.localizedDescription.contains("cancelled") ? "Cancelled":"Failed"
                if jobs[item.id]=="Failed" {
                    transcriptionFailures[item.id]=error.localizedDescription
                    if !shuttingDown { message=error.localizedDescription }
                }
            }
            activeJobID=nil;runner=nil;startNext()
        }
    }
    func cancelTranscription() { runner?.cancel() }
    func chooseRuntime() {
        let panel=NSOpenPanel();panel.canChooseDirectories=false;panel.canChooseFiles=true;panel.prompt="Choose Python executable"
        panel.directoryURL=LocalTranscription.python.deletingLastPathComponent()
        if panel.runModal() == .OK,let url=panel.url { UserDefaults.standard.set(url.path,forKey:"transcriptionPython") }
    }
    enum ExportKind { case audio,markdown,text,json,raw }
    func export(_ kind:ExportKind) {
        guard let selected else { return }
        if kind != .audio && selected.transcript == nil { return }
        let suffix:String
        switch kind { case .audio:suffix=selected.url.pathExtension;case .markdown:suffix="md";case .text:suffix="txt";case .json,.raw:suffix="json" }
        let panel=NSSavePanel();panel.nameFieldStringValue=selected.title+"."+suffix
        panel.allowedContentTypes=[UTType(filenameExtension:suffix) ?? .data]
        guard panel.runModal() == .OK,let url=panel.url else { return }
        do {
            switch kind {
            case .audio:
                if url.standardizedFileURL==selected.url.standardizedFileURL { return }
                try Data(contentsOf:selected.url,options:.mappedIfSafe).write(to:url,options:.atomic)
            case .markdown:try selected.transcript!.markdown(title:selected.title).write(to:url,atomically:true,encoding:.utf8)
            case .text:try selected.transcript!.text.write(to:url,atomically:true,encoding:.utf8)
            case .json:try AudioLibraryStore.write(selected.transcript!,to:url)
            case .raw:try Data(contentsOf:AudioLibraryStore.sidecar(selected.url,"whisper_raw.json"),options:.mappedIfSafe).write(to:url,options:.atomic)
            }
        } catch { message=error.localizedDescription }
    }
    func shutdown() { shuttingDown=true;pending=[];runner?.cancel();player.shutdown() }
}
