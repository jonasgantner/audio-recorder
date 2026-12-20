import XCTest
@testable import CallRecorder

final class TranscriptReadingTests:XCTestCase {
    private func segment(_ start:Double,_ end:Double,_ text:String,_ source:String="Mic")->AudioTranscriptSegment {
        .init(start:start,end:end,text:text,source:source)
    }
    func testFragmentsBecomeOneTurnWithoutLosingTextOrderOrSeekTimes()throws {
        let original=[segment(44,47.8,"Ein Gespräch, mit dem ich einen"),segment(48,48.8,"Call hatte."),segment(49,52.5,"Der war korrekt."),segment(53,53.8,"Ja.","Audio")]
        let turns=TranscriptReading.turns(original)
        XCTAssertEqual(turns.count,2)
        XCTAssertEqual(turns[0].paragraphs.count,1)
        XCTAssertEqual(turns[0].paragraphs[0].spans.count,3)
        XCTAssertEqual(turns[0].start,44)
        let spans=turns.flatMap(\.paragraphs).flatMap(\.spans)
        XCTAssertEqual(spans.map(\.segment),original)
        XCTAssertEqual(spans.map(\.index),Array(original.indices))
        let index=try XCTUnwrap(TranscriptReading.segmentIndex(TranscriptReading.link(1),count:original.count))
        XCTAssertEqual(original[index].start,48,"Clicking the second fragment must keep its own time, rather than the turn's time.")
    }
    func testInterruptionsAndThreeSecondPausesSplitTurnsWhileOverlapsDoNot() {
        let segments=[segment(0,10,"Langer Satz."),segment(2,3,"Überlappung."),segment(11,12,"Fortsetzung."),segment(15,16,"Neue Pause."),segment(16,17,"Andere Seite.","Audio"),segment(17,18,"Antwort.")]
        let turns=TranscriptReading.turns(segments)
        XCTAssertEqual(turns.map{$0.paragraphs.flatMap(\.spans).count},[3,1,1,1])
        XCTAssertEqual(turns.map(\.source),["Mic","Mic","Audio","Mic"])
    }
    func testLongTurnBreaksAfterCompleteSentenceWithoutRepeatingSpeakerHeader() {
        let words=Array(repeating:"Wort",count:20).joined(separator:" ")
        let original=(0..<6).map { index in
            segment(Double(index),Double(index)+0.9,words+(index==4 ? ".":""))
        }
        let turns=TranscriptReading.turns(original)
        XCTAssertEqual(turns.count,1)
        XCTAssertEqual(turns[0].paragraphs.map{$0.spans.count},[5,1],"Keep the unfinished sentence together even after the paragraph word target.")
        XCTAssertEqual(turns.flatMap(\.paragraphs).flatMap(\.spans).map(\.segment),original)
    }
    func testQuotedSentenceBoundaryAndLinkValidation() {
        let sentence=Array(repeating:"Wort",count:80).joined(separator:" ")+"?“"
        let turns=TranscriptReading.turns([segment(0,1,sentence),segment(1,2,"Weiter.")])
        // German and English closing quotes should both allow a paragraph break.
        let english=TranscriptReading.turns([segment(0,1,sentence.dropLast()+"”"),segment(1,2,"Weiter.")])
        XCTAssertEqual(english[0].paragraphs.count,2)
        XCTAssertEqual(turns.count,1)
        XCTAssertEqual(turns[0].paragraphs.count,2)
        for raw in ["https://transcript/0","audio-recorder://other/0","audio-recorder://transcript/-1","audio-recorder://transcript/2","audio-recorder://transcript/a","audio-recorder://transcript/0?x=1"] {
            XCTAssertNil(TranscriptReading.segmentIndex(URL(string:raw)!,count:2))
        }
        XCTAssertEqual(TranscriptReading.sourceLabel("Audio"),"Call audio")
        XCTAssertEqual(TranscriptReading.sourceLabel("Left"),"Left")
        XCTAssertTrue(TranscriptReading.turns([]).isEmpty)
    }
    func testPlaybackHighlightUsesOriginalFragmentBoundaries() {
        let span=TranscriptSpan(index:1,segment:segment(48,49,"Call hatte."))
        XCTAssertFalse(span.contains(47.99))
        XCTAssertTrue(span.contains(48))
        XCTAssertTrue(span.contains(48.99))
        XCTAssertFalse(span.contains(49))
    }
    func testInputAndOutputFiltersKeepOriginalIndicesAndSeekTimes()throws {
        let original=[segment(0,0.8,"Andere Seite.","Audio"),segment(1,1.5,"Meine erste Aussage."),segment(1.6,1.9,"Kurze Antwort.","Audio"),segment(2,3,"Meine Fortsetzung.")]
        let input=TranscriptReading.spans(original,filter:.input)
        let output=TranscriptReading.spans(original,filter:.output)
        XCTAssertEqual(input.map(\.index),[1,3])
        XCTAssertEqual(output.map(\.index),[0,2])
        XCTAssertEqual(input.map{$0.segment.text},["Meine erste Aussage.","Meine Fortsetzung."])
        XCTAssertEqual(TranscriptReading.spans(original).map(\.segment),original)
        let turns=TranscriptReading.turns(original,filter:.input)
        XCTAssertEqual(turns.count,1,"A brief response on a hidden channel should not split the selected channel's paragraph.")
        XCTAssertEqual(turns.flatMap(\.paragraphs).flatMap(\.spans).map(\.index),[1,3])
        let index=try XCTUnwrap(TranscriptReading.segmentIndex(TranscriptReading.link(input[1].index),count:original.count))
        XCTAssertEqual(index,3)
        XCTAssertEqual(original[index].start,2,"Filtered text must seek in the original timeline, rather than using a renumbered index.")
    }
    func testMicrophoneOnlyAndImportedChannelFilters() {
        let mono=[segment(0,1,"Notiz.","Microphone")]
        XCTAssertEqual(TranscriptReading.spans(mono,filter:.input).count,1)
        XCTAssertTrue(TranscriptReading.spans(mono,filter:.output).isEmpty)
        let imported=[segment(0,1,"Links.","Left"),segment(0,1,"Rechts.","Right")]
        XCTAssertEqual(TranscriptReading.spans(imported,filter:.input).map(\.index),[0])
        XCTAssertEqual(TranscriptReading.spans(imported,filter:.output).map(\.index),[1])
        XCTAssertEqual(TranscriptSourceFilter.input.title(sources:["Left","Right"]),"Left")
        XCTAssertEqual(TranscriptSourceFilter.output.title(sources:["Left","Right"]),"Right")
        XCTAssertEqual(TranscriptSourceFilter.input.title(sources:["Mic","Audio"]),"Input · mic")
        XCTAssertEqual(TranscriptSourceFilter.output.title(sources:["Mic","Audio"]),"Output · app")
    }
    func testUnknownSourcesRemainVisibleInAllWithoutInventingChannelIdentity() {
        let original=[segment(0,1,"Unbekannte Quelle.","Speaker 1")]
        XCTAssertEqual(TranscriptReading.spans(original,filter:.all).map(\.segment),original)
        XCTAssertTrue(TranscriptReading.spans(original,filter:.input).isEmpty)
        XCTAssertTrue(TranscriptReading.spans(original,filter:.output).isEmpty)
    }
}
