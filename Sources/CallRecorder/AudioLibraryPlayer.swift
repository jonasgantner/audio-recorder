import Foundation
import AVFoundation
import Combine

@MainActor final class AudioLibraryPlayer: ObservableObject {
    @Published private(set) var playing=false
    @Published private(set) var preparing=false
    @Published var position:Double=0
    @Published private(set) var duration:Double=0
    @Published var rate:Float=1 { didSet { pitch.rate=rate } }
    @Published var channel:PlaybackChannel = .both
    @Published var error:String?
    private let engine=AVAudioEngine()
    private let node=AVAudioPlayerNode()
    private let pitch=AVAudioUnitTimePitch()
    private var file:AVAudioFile?
    private var cached:URL?
    private var generation=UUID()
    private var playbackGeneration=UUID()
    private var scheduled=false
    private var base:Double=0
    private var ticker:Timer?
    private var observer:NSObjectProtocol?
    init() {
        engine.attach(node);engine.attach(pitch)
        observer=NotificationCenter.default.addObserver(forName:.AVAudioEngineConfigurationChange,object:engine,queue:.main){[weak self] _ in
            Task { @MainActor in
                guard let self else { return };self.pause();self.scheduled=false;self.engine.stop()
                self.error="Audio output changed. Press Play to continue."
            }
        }
        ticker=Timer.scheduledTimer(withTimeInterval:0.1,repeats:true){[weak self] _ in Task { @MainActor in self?.updatePosition() } }
    }
    func load(_ item:AudioRecord,channel:PlaybackChannel = .both,preservePosition:Bool=false) {
        let old=preservePosition ? position:0,wasPlaying=preservePosition && playing
        stop();generation=UUID();let token=generation
        preparing=true;error=nil;duration=item.duration;position=old;self.channel=channel
        let source=item.url,channelNumber=channel == .microphone ? 0:1
        let needsChannel=item.channels>1 && channel != .both
        Task {
            do {
                var prepared=source
                if needsChannel {
                    let cacheRoot=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("ai.exique.call-recorder/Playback",isDirectory:true)
                    try FileManager.default.createDirectory(at:cacheRoot,withIntermediateDirectories:true)
                    let output=cacheRoot.appendingPathComponent(UUID().uuidString+".caf")
                    prepared=try await Task.detached(priority:.userInitiated) { try AudioChannelFile.make(source:source,channel:channelNumber,destination:output);return output }.value
                    guard generation==token else { try? FileManager.default.removeItem(at:prepared);return }
                    cached=prepared
                }
                guard generation==token else { return }
                file=try AVAudioFile(forReading:prepared)
                configure();preparing=false
                if wasPlaying { play() }
            } catch { if generation==token { preparing=false;self.error=error.localizedDescription } }
        }
    }
    private func configure() {
        guard let file else { return }
        engine.stop();engine.disconnectNodeOutput(node);engine.disconnectNodeOutput(pitch)
        engine.connect(node,to:pitch,format:file.processingFormat)
        engine.connect(pitch,to:engine.mainMixerNode,format:file.processingFormat)
        pitch.rate=rate
    }
    func toggle() { if playing { pause() } else { play() } }
    func play() {
        guard !preparing,let file else { return }
        do {
            if position>=duration-0.02 { position=0;scheduled=false }
            if !engine.isRunning { configure();try engine.start() }
            if !scheduled {
                node.stop();playbackGeneration=UUID();let token=playbackGeneration
                let frame=min(max(0,AVAudioFramePosition(position*file.processingFormat.sampleRate)),max(0,file.length-1))
                let amount=AVAudioFrameCount(min(Int64(UInt32.max),file.length-frame))
                guard amount>0 else { return }
                base=Double(frame)/file.processingFormat.sampleRate
                node.scheduleSegment(file,startingFrame:frame,frameCount:amount,at:nil,completionCallbackType:.dataPlayedBack){[weak self] _ in
                    Task { @MainActor in
                        guard let self,self.playbackGeneration==token else { return }
                        self.playing=false;self.scheduled=false
                        self.position=min(self.duration,Double(frame+Int64(amount))/file.processingFormat.sampleRate)
                        if self.position<self.duration-0.02 { self.play() }
                    }
                }
                scheduled=true
            }
            node.play();playing=true;error=nil
        } catch { self.error=error.localizedDescription;playing=false;scheduled=false }
    }
    func pause() { updatePosition();node.pause();playing=false }
    func seek(_ seconds:Double) {
        let resume=playing
        playbackGeneration=UUID();node.stop();scheduled=false;playing=false
        position=max(0,min(duration,seconds))
        if resume { play() }
    }
    private func updatePosition() {
        guard playing,let file,let render=node.lastRenderTime,let time=node.playerTime(forNodeTime:render) else { return }
        position=min(duration,max(0,base+Double(time.sampleTime)/file.processingFormat.sampleRate))
    }
    func stop() {
        generation=UUID();playbackGeneration=UUID();node.stop();engine.stop();playing=false;scheduled=false;preparing=false
        file=nil;position=0;duration=0
        if let cached { try? FileManager.default.removeItem(at:cached);self.cached=nil }
    }
    func shutdown() {
        stop();ticker?.invalidate();ticker=nil
        if let observer { NotificationCenter.default.removeObserver(observer);self.observer=nil }
    }
}
