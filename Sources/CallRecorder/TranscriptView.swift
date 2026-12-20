import AppKit
import SwiftUI

struct TranscriptView:View {
    let transcript:AudioTranscript
    @ObservedObject var player:AudioLibraryPlayer
    @AppStorage("transcriptDisplayMode") private var mode="reading"
    @AppStorage("transcriptSourceFilter") private var sourceFilter:TranscriptSourceFilter = .all
    @State private var turns:[TranscriptTurn]=[]
    @State private var spans:[TranscriptSpan]=[]
    private var sourceNames:Set<String> { Set(transcript.segments.map(\.source)) }

    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:12) {
                Text("Transcript").font(.headline)
                Picker("Transcript display",selection:$mode) {
                    Text("Reading").tag("reading")
                    Text("Detailed").tag("detailed")
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(width:174)
                    .accessibilityLabel("Transcript display")
                Spacer(minLength:4)
                Text("\(transcript.language.uppercased()) · Local Whisper").font(.system(size:11)).foregroundStyle(.secondary)
            }
            HStack {
                Picker("Transcript channel",selection:$sourceFilter) {
                    ForEach(TranscriptSourceFilter.allCases) { filter in
                        Text(filter.title(sources:sourceNames)).tag(filter)
                    }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(width:278)
                    .accessibilityLabel("Transcript channel")
                    .help(sourceFilter.help(sources:sourceNames))
                Spacer()
            }
            if transcript.segments.isEmpty {
                Text("No speech was detected in this recording.").foregroundStyle(.secondary)
                Spacer()
            } else if spans.isEmpty {
                Text("No transcript text for this channel.").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    if mode=="detailed" { detailed }
                    else { reading }
                }
            }
        }
        .onChange(of:transcript,initial:true) { _,_ in updateLayout() }
        .onChange(of:sourceFilter) { _,_ in updateLayout() }
        .environment(\.openURL,OpenURLAction { url in
            guard let index=TranscriptReading.segmentIndex(url,count:transcript.segments.count) else { return .discarded }
            play(transcript.segments[index].start)
            return .handled
        })
    }
    private func updateLayout() {
        spans=TranscriptReading.spans(transcript.segments,filter:sourceFilter)
        turns=TranscriptReading.turns(transcript.segments,filter:sourceFilter)
    }
    private func play(_ seconds:Double) { player.seek(seconds);player.play() }
    private func timestamp(_ start:Double)->some View {
        Button(AudioTime.string(start)){play(start)}
            .buttonStyle(.link).font(.system(size:11).monospacedDigit())
            .accessibilityLabel("Play from \(AudioTime.string(start))")
    }
    private var reading:some View {
        LazyVStack(alignment:.leading,spacing:20) {
            ForEach(turns) { turn in
                VStack(alignment:.leading,spacing:7) {
                    HStack(spacing:9) {
                        Text(TranscriptReading.sourceLabel(turn.source)).font(.system(size:11,weight:.semibold)).foregroundStyle(.secondary)
                        timestamp(turn.start)
                    }
                    VStack(alignment:.leading,spacing:12) {
                        ForEach(turn.paragraphs) { paragraph in
                            TranscriptParagraphText(paragraph:paragraph,position:player.position)
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(.vertical,5).padding(.trailing,8)
            .frame(maxWidth:840,alignment:.leading).frame(maxWidth:.infinity,alignment:.leading)
    }
    private var detailed:some View {
        LazyVStack(alignment:.leading,spacing:18) {
            ForEach(spans) { span in
                let segment=span.segment
                HStack(alignment:.top,spacing:12) {
                    timestamp(segment.start).frame(width:55,alignment:.leading)
                    VStack(alignment:.leading,spacing:4) {
                        Text(segment.source).font(.system(size:11,weight:.medium)).foregroundStyle(.secondary)
                        Text(segment.text).font(.system(size:13)).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .background(player.position>0 && span.contains(player.position) ? Color.accentColor.opacity(0.12):.clear)
                    }
                }
            }
        }.padding(.vertical,5).padding(.trailing,8)
    }
}

struct TranscriptParagraphText:View {
    let paragraph:TranscriptParagraph
    let position:Double
    private var text:AttributedString {
        var result=AttributedString()
        for (offset,span) in paragraph.spans.enumerated() {
            if offset>0 { result += AttributedString(" ") }
            var fragment=AttributedString(span.segment.text.trimmingCharacters(in:.whitespacesAndNewlines))
            fragment.link=TranscriptReading.link(span.index)
            fragment.foregroundColor = .primary
            if position>0 && span.contains(position) { fragment.backgroundColor = .accentColor.opacity(0.15) }
            result += fragment
        }
        return result
    }
    var body:some View {
        Text(text).font(.system(size:14)).lineSpacing(4).tint(.primary)
            .textSelection(.disabled).frame(maxWidth:.infinity,alignment:.leading)
            .help("Click text to play from its original timestamp.")
            .contextMenu {
                Button("Copy paragraph") {
                    let plain=paragraph.spans.map{$0.segment.text.trimmingCharacters(in:.whitespacesAndNewlines)}.joined(separator:" ")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(plain,forType:.string)
                }
            }
    }
}
