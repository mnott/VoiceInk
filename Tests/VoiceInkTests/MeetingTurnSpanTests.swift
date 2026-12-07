import Foundation
import SwiftData
import Testing

@testable import VoiceInk

/// `TurnSpan` + `MeetingSpeakerTranscriptRenderer.renderWithSpans`: the data that makes a
/// meeting note tappable in the History detail view. The spans are built in the same pass as the
/// rendered text, so text and indices can never drift; notes written before spans existed
/// (`meetingTurnSpansData == nil`) keep rendering exactly as before.
struct MeetingTurnSpanTests {
    private func turn(isMe: Bool = false, slot: Int? = 0, speakerID: String? = nil, start: Int, text: String) -> MeetingTurnRecord {
        MeetingTurnRecord(isMe: isMe, diarizedSlot: slot, speakerID: speakerID, start: start, end: start + 16_000, text: text)
    }

    private func substring(_ text: String, _ span: TurnSpan) -> String {
        String(text[
            text.index(text.startIndex, offsetBy: span.startIndex)..<text.index(text.startIndex, offsetBy: span.endIndex)
        ])
    }

    @Test func turnSpanCodableRoundTrip() throws {
        let span = TurnSpan(startIndex: 8, endIndex: 13, startSeconds: 1.5, endSeconds: 2.5, speakerLabel: "Anna")!
        let data = try JSONEncoder().encode([span])
        let decoded = try JSONDecoder().decode([TurnSpan].self, from: data)
        #expect(decoded == [span])
    }

    @Test func degenerateSpansAreRejectedAtConstruction() {
        #expect(TurnSpan(startIndex: 0, endIndex: 0, startSeconds: 0, endSeconds: 1, speakerLabel: "Me") == nil, "empty range")
        #expect(TurnSpan(startIndex: 5, endIndex: 2, startSeconds: 0, endSeconds: 1, speakerLabel: "Me") == nil, "inverted range")
        #expect(TurnSpan(startIndex: -1, endIndex: 2, startSeconds: 0, endSeconds: 1, speakerLabel: "Me") == nil, "negative start")
        #expect(TurnSpan(startIndex: 0, endIndex: 2, startSeconds: 3, endSeconds: 1, speakerLabel: "Me") == nil, "inverted seconds")
        #expect(TurnSpan(startIndex: 0, endIndex: 2, startSeconds: 0, endSeconds: 1, speakerLabel: "Me") != nil)
    }

    @Test func spansMatchTheRenderedTextExactly() {
        let turns = [
            turn(isMe: true, slot: nil, start: 0, text: "hello there"),
            turn(slot: 0, speakerID: "spk-abcd", start: 32_000, text: "hi back"),
            turn(slot: 0, speakerID: "spk-abcd", start: 64_000, text: "and more"),
        ]
        let rendered = MeetingSpeakerTranscriptRenderer.renderWithSpans(turns, nameForSpeakerID: { _ in nil })

        #expect(rendered.text == "[Me:] hello there\n\n[spk-abcd:] hi back and more")
        #expect(rendered.spans.count == 3, "one span per rendered turn, merged paragraphs included")
        for (span, turn) in zip(rendered.spans, turns) {
            #expect(span.endIndex <= rendered.text.count, "a span must never point past the note")
            #expect(substring(rendered.text, span) == turn.text)
            #expect(span.startSeconds == Double(turn.start) / 16_000.0)
        }
        #expect(rendered.spans.map(\.speakerLabel) == ["Me", "spk-abcd", "spk-abcd"])
        #expect(rendered.spans[1].startIndex > rendered.spans[0].endIndex, "spans are disjoint and in order")
    }

    @Test func emptyAndWhitespaceOnlyTurnsGetNoSpan() {
        let turns = [turn(start: 0, text: "  "), turn(start: 16_000, text: "real")]
        let rendered = MeetingSpeakerTranscriptRenderer.renderWithSpans(turns, nameForSpeakerID: { _ in nil })

        #expect(rendered.text == "[Others:] real")
        #expect(rendered.spans.count == 1)
        #expect(substring(rendered.text, rendered.spans[0]) == "real")
    }

    @Test func noTurnsYieldsNoSpans() {
        let rendered = MeetingSpeakerTranscriptRenderer.renderWithSpans([], nameForSpeakerID: { _ in nil })
        #expect(rendered.text.isEmpty)
        #expect(rendered.spans.isEmpty)
    }

    // MARK: - Span channel (which stereo channel the turn's audio lives in)

    @Test func legacySpanJSONWithoutAChannelKeyDecodesAsNil() throws {
        let legacyJSON = """
            [{"startIndex": 0, "endIndex": 5, "startSeconds": 0, "endSeconds": 1, "speakerLabel": "Me"}]
            """
        let decoded = try JSONDecoder().decode([TurnSpan].self, from: Data(legacyJSON.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].channel == nil, "a span persisted before the channel field decodes as system channel")
    }

    @Test func channelRoundTripsThroughCodable() throws {
        let span = TurnSpan(startIndex: 0, endIndex: 5, startSeconds: 0, endSeconds: 1, speakerLabel: "Me", channel: "mic")!
        let decoded = try JSONDecoder().decode([TurnSpan].self, from: JSONEncoder().encode([span]))
        #expect(decoded == [span])
        #expect(decoded[0].channel == "mic")
    }

    @Test func renderWithSpansTagsTheChannelEachTurnLivesIn() {
        let turns = [
            turn(slot: 0, speakerID: "spk-aaaa", start: 0, text: "remote"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 1, speakerID: "spk-bbbb", start: 16_000, end: 32_000, text: "room", isMicChannel: true),
        ]
        let rendered = MeetingSpeakerTranscriptRenderer.renderWithSpans(turns, nameForSpeakerID: { _ in nil })

        #expect(rendered.spans.map(\.channel) == [nil, "mic"], "system-channel turns stay nil, mic turns say mic")
    }

    // MARK: - Per-turn relabel (the move-this-turn correction's rendering effect)

    @Test func relabelingOneTurnRebuildsConsistentSpans() {
        let turns = [
            turn(slot: 0, speakerID: "spk-aaaa", start: 0, text: "first"),
            turn(slot: 0, speakerID: "spk-aaaa", start: 16_000, text: "second"),
            turn(slot: 1, speakerID: "spk-bbbb", start: 32_000, text: "third"),
        ]
        var relabeled = turns
        relabeled[1].speakerID = "spk-cccc"
        let rendered = MeetingSpeakerTranscriptRenderer.renderWithSpans(relabeled, nameForSpeakerID: { _ in nil })

        #expect(rendered.spans.map(\.speakerLabel) == ["spk-aaaa", "spk-cccc", "spk-bbbb"], "exactly the edited turn changes label")
        for (span, turn) in zip(rendered.spans, relabeled) {
            #expect(substring(rendered.text, span) == turn.text, "indices stay consistent with the rebuilt text")
        }
    }

    // MARK: - TurnSpanLocator (follow-along highlight)

    private func span(start: Double, end: Double) -> TurnSpan {
        TurnSpan(startIndex: Int(start * 10), endIndex: Int(start * 10) + 5, startSeconds: start, endSeconds: end, speakerLabel: "Me")!
    }

    @Test func spanIndexClampsBeforeFirstAndAfterLast() {
        let spans = [span(start: 2, end: 4), span(start: 6, end: 8)]
        #expect(TurnSpanLocator.spanIndex(at: 0, in: spans) == 0, "before the first turn clamps to the first")
        #expect(TurnSpanLocator.spanIndex(at: 99, in: spans) == 1, "past the last turn clamps to the last")
    }

    @Test func spanIndexSnapsGapBackToTheTurnThatJustPlayed() {
        let spans = [span(start: 2, end: 4), span(start: 6, end: 8)]
        #expect(TurnSpanLocator.spanIndex(at: 5, in: spans) == 0, "a gap between turns belongs to the earlier turn")
        #expect(TurnSpanLocator.spanIndex(at: 4, in: spans) == 0, "the end boundary still belongs to its own turn")
        #expect(TurnSpanLocator.spanIndex(at: 6, in: spans) == 1, "a turn start switches the highlight to it")
        #expect(TurnSpanLocator.spanIndex(at: 3, in: spans) == 0)
    }

    @Test func spanIndexHandlesEmptyAndSingleSpanLists() {
        #expect(TurnSpanLocator.spanIndex(at: 1, in: []) == nil)
        let spans = [span(start: 5, end: 7)]
        #expect(TurnSpanLocator.spanIndex(at: 0, in: spans) == 0)
        #expect(TurnSpanLocator.spanIndex(at: 6, in: spans) == 0)
    }

    // MARK: - Transcription storage

    @Test func aRecordCreatedBeforeThisFieldHasNoSpans() {
        // Mirrors the `meetingTurnsData` convention: a new stored `Optional` needs no migration,
        // every pre-existing record simply has it `nil` - and renders as today.
        let transcription = Transcription(text: "hello", duration: 1)
        #expect(transcription.meetingTurnSpansData == nil)
        #expect(transcription.meetingTurnSpans == nil)
    }

    @Test func setMeetingTurnsKeepsTextAndSpansInSync() {
        let transcription = Transcription(text: "", duration: 1, isMeetingRecording: true)
        let turns = [
            turn(isMe: true, slot: nil, start: 0, text: "hello"),
            turn(slot: 0, speakerID: "spk-abcd", start: 32_000, text: "hi back"),
        ]
        transcription.setMeetingTurns(turns) { $0 == "spk-abcd" ? "Anna" : nil }

        #expect(transcription.text == MeetingSpeakerTranscriptRenderer.render(turns) { $0 == "spk-abcd" ? "Anna" : nil })
        #expect(transcription.meetingTurns == turns)
        let spans = transcription.meetingTurnSpans ?? []
        #expect(spans.count == 2)
        #expect(spans.map(\.speakerLabel) == ["Me", "Anna"])
        #expect(transcription.meetingTurnSpansData != nil, "spans persist through the JSON-backed property")
    }

    // MARK: - The me voice's name renders in place of "[Me:]"

    @Test func meTurnsRenderTheNamedMeVoice() {
        let turns = [
            turn(isMe: true, slot: nil, start: 0, text: "hello"),
            turn(slot: 0, speakerID: "spk-abcd", start: 16_000, text: "hi"),
        ]
        let named = MeetingSpeakerTranscriptRenderer.render(turns, nameForSpeakerID: { _ in nil }, meName: "Alex")
        #expect(named == "[Alex:] hello\n\n[spk-abcd:] hi", "a named me voice renders its name, not the generic label")
        #expect(
            MeetingSpeakerTranscriptRenderer.renderWithSpans(turns, nameForSpeakerID: { _ in nil }, meName: "Alex").spans
                .map(\.speakerLabel) == ["Alex", "spk-abcd"])

        // Unnamed me voice (or a caller without the library): exactly the old rendering.
        #expect(MeetingSpeakerTranscriptRenderer.render(turns, nameForSpeakerID: { _ in nil }) == "[Me:] hello\n\n[spk-abcd:] hi")
    }

    @Test func setMeetingTurnsWritesTheMeNameIntoTextAndSpans() {
        let transcription = Transcription(text: "", duration: 1, isMeetingRecording: true)
        transcription.setMeetingTurns(
            [turn(isMe: true, slot: nil, start: 0, text: "hello")], nameForSpeakerID: { _ in nil }, meName: "Alex")
        #expect(transcription.text == "[Alex:] hello")
        #expect((transcription.meetingTurnSpans ?? []).map(\.speakerLabel) == ["Alex"])
    }

    @Test func storedMeLabelStaysAndTheNameMapsAtDisplay() throws {
        // A note persisted before the me voice was named keeps "Me" as its stored span label -
        // it still decodes, and the name is a display-time concern only.
        let legacyJSON = """
            [{"startIndex": 0, "endIndex": 5, "startSeconds": 0, "endSeconds": 1, "speakerLabel": "Me"}]
            """
        let decoded = try JSONDecoder().decode([TurnSpan].self, from: Data(legacyJSON.utf8))
        #expect(decoded[0].speakerLabel == "Me", "stored labels stay exactly as persisted")
        #expect(MeetingSpeakerTranscriptRenderer.displayLabel(for: decoded[0].speakerLabel, meName: "Alex") == "Alex")
        #expect(MeetingSpeakerTranscriptRenderer.displayLabel(for: decoded[0].speakerLabel, meName: nil) == "Me")
        #expect(MeetingSpeakerTranscriptRenderer.displayLabel(for: "spk-abcd", meName: "Alex") == "spk-abcd", "non-me labels never map")
    }

    // MARK: - Jump to the next unnamed speaker

    @Test func unnamedSpeakerLabelsAreRawSpkIDs() {
        #expect(TurnSpanLocator.isUnnamedSpeakerID("spk-0e4e"))
        #expect(TurnSpanLocator.isUnnamedSpeakerID("spk-0e4e1"), "generateID's 5-6 char escape hatch is still an id")
        #expect(TurnSpanLocator.isUnnamedSpeakerID("spk-0E4E"), "the live tracker's uuid-derived ids can be uppercase")
        #expect(!TurnSpanLocator.isUnnamedSpeakerID("Alex"))
        #expect(!TurnSpanLocator.isUnnamedSpeakerID("Others"))
        #expect(!TurnSpanLocator.isUnnamedSpeakerID("spk-xyz!"))
    }

    @Test func nextUnnamedParagraphCyclesAndHidesWhenAllNamed() {
        let labels = ["Alex", "spk-aaaa", "Others", "spk-bbbb", "spk-aaaa"]
        #expect(TurnSpanLocator.nextUnnamedParagraphIndex(after: nil, labels: labels) == 1, "no cursor yet: the first unnamed paragraph")
        #expect(TurnSpanLocator.nextUnnamedParagraphIndex(after: 1, labels: labels) == 3)
        #expect(TurnSpanLocator.nextUnnamedParagraphIndex(after: 3, labels: labels) == 4, "the same unnamed speaker's next paragraph still counts")
        #expect(TurnSpanLocator.nextUnnamedParagraphIndex(after: 4, labels: labels) == 1, "past the last one wraps to the first")
        #expect(TurnSpanLocator.nextUnnamedParagraphIndex(after: nil, labels: ["Alex", "Others"]) == nil, "every speaker named: nothing to jump to")
    }
}
