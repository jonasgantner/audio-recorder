import Foundation

enum TranscriptSourceFilter:String,CaseIterable,Identifiable {
    case all,input,output
    var id:String { rawValue }
    func includes(_ source:String)->Bool {
        switch self {
        case .all:return true
        case .input:return ["Mic","Microphone","Left"].contains(source)
        case .output:return ["Audio","Right"].contains(source)
        }
    }
    func title(sources:Set<String>)->String {
        switch self {
        case .all:return "All"
        case .input:return sources.contains("Left") && sources.isDisjoint(with:["Mic","Microphone"]) ? "Left":"Input · mic"
        case .output:return sources.contains("Right") && !sources.contains("Audio") ? "Right":"Output · app"
        }
    }
    func help(sources:Set<String>)->String {
        switch self {
        case .all:return "Show the complete transcript."
        case .input:return title(sources:sources)=="Left" ? "Show text from the left audio channel.":"Show only the microphone transcript."
        case .output:return title(sources:sources)=="Right" ? "Show text from the right audio channel.":"Show only the recorded app's transcript."
        }
    }
}

/// A reading layout references original segments, preserving their text and seek times.
struct TranscriptSpan:Identifiable,Equatable {
    let index:Int
    let segment:AudioTranscriptSegment
    var id:Int { index }
    func contains(_ position:Double)->Bool { segment.start<=position && position<segment.end }
}
struct TranscriptParagraph:Identifiable,Equatable {
    let spans:[TranscriptSpan]
    var id:Int { spans[0].id }
}
struct TranscriptTurn:Identifiable,Equatable {
    let source:String
    let paragraphs:[TranscriptParagraph]
    var id:Int { paragraphs[0].id }
    var start:Double { paragraphs[0].spans[0].segment.start }
}
enum TranscriptReading {
    static func spans(_ segments:[AudioTranscriptSegment],filter:TranscriptSourceFilter = .all)->[TranscriptSpan] {
        segments.enumerated().compactMap { index,segment in
            filter.includes(segment.source) ? TranscriptSpan(index:index,segment:segment):nil
        }
    }
    static func turns(_ segments:[AudioTranscriptSegment],filter:TranscriptSourceFilter = .all)->[TranscriptTurn] {
        var groups:[[TranscriptSpan]]=[],latestEnd:Double=0
        for span in spans(segments,filter:filter) {
            let segment=span.segment
            if let previous=groups.last?.last,previous.segment.source==segment.source,
               segment.start-latestEnd<3 {
                groups[groups.count-1].append(span)
                latestEnd=max(latestEnd,segment.end)
            } else {
                groups.append([span]);latestEnd=segment.end
            }
        }
        return groups.map { spans in
            var paragraphs:[TranscriptParagraph]=[],current:[TranscriptSpan]=[],words=0
            for span in spans {
                if words>=80,let previous=current.last,endsSentence(previous.segment.text) {
                    paragraphs.append(.init(spans:current));current=[];words=0
                }
                current.append(span)
                words += span.segment.text.split(whereSeparator:{$0.isWhitespace}).count
            }
            if !current.isEmpty { paragraphs.append(.init(spans:current)) }
            return .init(source:spans[0].segment.source,paragraphs:paragraphs)
        }
    }
    private static func endsSentence(_ text:String)->Bool {
        let trailing=CharacterSet.whitespacesAndNewlines.union(.init(charactersIn:"\"'“”’»)]}"))
        guard let last=text.trimmingCharacters(in:trailing).last else { return false }
        return ".?!…".contains(last)
    }
    static func sourceLabel(_ source:String)->String { source=="Audio" ? "Call audio":source }
    static func link(_ index:Int)->URL { URL(string:"audio-recorder://transcript/\(index)")! }
    static func segmentIndex(_ url:URL,count:Int)->Int? {
        guard url.scheme=="audio-recorder",url.host=="transcript",url.query==nil,url.fragment==nil,
              let index=Int(url.path.dropFirst()),(0..<count).contains(index) else { return nil }
        return index
    }
}
