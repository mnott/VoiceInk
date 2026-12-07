import Foundation

/// One persisted turn of a meeting History record's structured transcript - the source of truth
/// `text` is rendered from (see `MeetingSpeakerTranscriptRenderer`), never hand-edited for names.
/// `start`/`end` are meeting-global sample offsets (16 kHz) into the record's stored stereo audio
/// - the mic channel for `isMe` and `isMicChannel` turns, the system channel otherwise - so a
/// later pass (Identify Speakers, embedding extraction) can slice the exact clip straight out of
/// `audioFileURL` without re-running VAD/turn-building.
struct MeetingTurnRecord: Codable, Equatable {
    /// Groups one diarized speaker across a whole meeting: the system and mic channels run two
    /// separate diarizers (see `MeetingAudioCapture`), each numbering its own slots from 0, so the
    /// pair - never the slot index alone - identifies one speaker. A hybrid session (remote
    /// speakers on the system channel AND room speakers on the mic, see
    /// `MeetingCaptureModeDetector`) can otherwise silently merge system slot 0 and mic slot 0
    /// into one person.
    struct DiarizedKey: Hashable {
        let isMicChannel: Bool
        let slot: Int
    }

    var isMe: Bool
    /// Arrival-ordered diarization cluster index from the session that produced this turn, or
    /// `nil` when diarization did not run (or hadn't committed yet) for this stretch of audio -
    /// the pre-diarization/fallback "Others" case. Not shown to the user; used only to group a
    /// meeting's turns back into one clip-set per voice for embedding extraction/matching.
    /// Channel-scoped: pair with `isMicChannel` via ``diarizedKey``.
    var diarizedSlot: Int?
    /// Whether this turn's audio (and `diarizedSlot`) lives in the *mic* channel - a
    /// mic-diarized room speaker from an in-person/hybrid session (see
    /// `MeetingTurnBuilder.Speaker.otherMic`). Kept on the record so the note path can group and
    /// enrol each channel's slots separately and render a mic speaker matched to the "this is me"
    /// voice as "Me" (see `MeetingMicSpeakerMapper`). `false` (the system channel) for every
    /// record written before hybrid capture existed.
    var isMicChannel: Bool
    /// Persistent speaker-library id (`spk-XXXX`), assigned once a voice has been identified
    /// (matched or newly registered) - see `MeetingSpeakerIdentifier`. `nil` until then, which
    /// renders as the generic "Others" label regardless of `diarizedSlot`.
    var speakerID: String?
    var start: Int
    var end: Int
    var text: String

    init(
        isMe: Bool, diarizedSlot: Int?, speakerID: String?, start: Int, end: Int, text: String,
        isMicChannel: Bool = false
    ) {
        self.isMe = isMe
        self.diarizedSlot = diarizedSlot
        self.isMicChannel = isMicChannel
        self.speakerID = speakerID
        self.start = start
        self.end = end
        self.text = text
    }

    var diarizedKey: DiarizedKey? {
        diarizedSlot.map { DiarizedKey(isMicChannel: isMicChannel, slot: $0) }
    }

    /// Records written before hybrid capture existed have no `isMicChannel` key - they were all
    /// system-channel (or undiarized mic) turns, so `false` is the faithful default.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isMe = try container.decode(Bool.self, forKey: .isMe)
        diarizedSlot = try container.decodeIfPresent(Int.self, forKey: .diarizedSlot)
        isMicChannel = try container.decodeIfPresent(Bool.self, forKey: .isMicChannel) ?? false
        speakerID = try container.decodeIfPresent(String.self, forKey: .speakerID)
        start = try container.decode(Int.self, forKey: .start)
        end = try container.decode(Int.self, forKey: .end)
        text = try container.decode(String.self, forKey: .text)
    }

    /// Converts one session-local transcribed turn (see `MeetingTurnTranscriber`) into its
    /// persisted form, offsetting `start`/`end` from "samples since this transcription pass
    /// started" to "samples since the meeting started" - see
    /// `MeetingRecordingTranscriber.transcribe`, the only caller that needs the offset (a
    /// single, whole-meeting pass; the live per-chunk path never persists turns at all).
    init(_ turn: MeetingTurnTranscriptRenderer.TranscribedTurn, globalOffset: Int = 0) {
        switch turn.speaker {
        case .me:
            self.init(isMe: true, diarizedSlot: nil, speakerID: nil, start: turn.start + globalOffset, end: turn.end + globalOffset, text: turn.text)
        case .other(let slot):
            self.init(
                isMe: false, diarizedSlot: slot, speakerID: nil, start: turn.start + globalOffset, end: turn.end + globalOffset,
                text: turn.text)
        case .otherMic(let slot):
            // A hybrid/in-person session's mic-diarized room speaker: kept as a non-me turn with
            // `isMicChannel` set, so `MeetingSpeakerIdentifier` groups/matches it in the mic
            // channel's own slot space and renders "[Me:]" if it matches the "this is me" voice.
            self.init(
                isMe: false, diarizedSlot: slot, speakerID: nil, start: turn.start + globalOffset, end: turn.end + globalOffset,
                text: turn.text, isMicChannel: true)
        }
    }
}

/// One tappable stretch of a rendered meeting note (see
/// `MeetingSpeakerTranscriptRenderer.renderWithSpans`): the character range its turn's text
/// occupies in the rendered note (`startIndex`/`endIndex`, `String` character offsets), the turn
/// audio's seconds range for playback seeking, and the label the turn rendered under. Persisted
/// on the Transcription as JSON (`Transcription.meetingTurnSpansData`); notes written before this
/// existed have no spans and render exactly as they always did.
struct TurnSpan: Codable, Equatable {
    let startIndex: Int
    let endIndex: Int
    let startSeconds: Double
    let endSeconds: Double
    let speakerLabel: String
    /// The stereo channel this span's turn audio lives in - "mic" for a mic-diarized room
    /// speaker, `nil` for the system channel (same encoding as `MeetingTurnRecord.isMicChannel`).
    let channel: String?

    /// Rejects ranges that cannot address a non-empty stretch of the note, so a corrupted or
    /// empty turn can never become a dead tap target. (The upper bound - `endIndex` <= the
    /// rendered text's length - holds by construction in `renderWithSpans`, which slices the
    /// spans straight out of the string it just built.)
    init?(
        startIndex: Int, endIndex: Int, startSeconds: Double, endSeconds: Double, speakerLabel: String,
        channel: String? = nil
    ) {
        guard startIndex >= 0, startIndex < endIndex, startSeconds >= 0, startSeconds <= endSeconds else { return nil }
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.speakerLabel = speakerLabel
        self.channel = channel
    }

    private enum CodingKeys: String, CodingKey {
        case startIndex, endIndex, startSeconds, endSeconds, speakerLabel, channel
    }

    /// Custom decoding only so spans persisted before `channel` existed (key absent) decode with
    /// `channel == nil` - the system channel, the faithful default - instead of failing. Mirrors
    /// `MeetingTurnRecord.init(from:)`'s convention for `isMicChannel`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        startIndex = try container.decode(Int.self, forKey: .startIndex)
        endIndex = try container.decode(Int.self, forKey: .endIndex)
        startSeconds = try container.decode(Double.self, forKey: .startSeconds)
        endSeconds = try container.decode(Double.self, forKey: .endSeconds)
        speakerLabel = try container.decode(String.self, forKey: .speakerLabel)
        channel = try container.decodeIfPresent(String.self, forKey: .channel)
    }
}

/// Maps a playback position to the turn span it belongs to - the lookup behind the
/// follow-along highlight in `MeetingTranscriptParagraphs`. Spans are ordered and
/// non-overlapping (built left-to-right by `renderWithSpans`), so the answer is simply the last
/// span that has started: a gap between turns snaps back to the turn that just played, and a
/// time before the first / after the last turn clamps to the first / last span.
enum TurnSpanLocator {
    static func spanIndex(at time: TimeInterval, in spans: [TurnSpan]) -> Int? {
        guard !spans.isEmpty else { return nil }
        var index = 0
        for (candidate, span) in spans.enumerated() where span.startSeconds <= time {
            index = candidate
        }
        return index
    }

    /// A still-unidentified speaker as it renders: a raw `spk-` id (4-6 hex chars - the shape
    /// `SpeakerMatching.generateID` mints and the live tracker carries) instead of a name. A
    /// named voice never renders as its raw id, so the label alone decides.
    static func isUnnamedSpeakerID(_ label: String) -> Bool {
        guard label.hasPrefix("spk-") else { return false }
        let digits = label.dropFirst(4)
        return (4...6).contains(digits.count) && digits.allSatisfy(\.isHexDigit)
    }

    /// The next paragraph (after `current`, wrapping around) whose label is an unnamed speaker id
    /// - the jump-to-unidentified-speaker button's target. `current == nil` picks the first one;
    /// past the last unnamed paragraph it cycles back to the first.
    static func nextUnnamedParagraphIndex(
        after current: Int?, labels: [String], isUnnamed: (String) -> Bool = isUnnamedSpeakerID
    ) -> Int? {
        let candidates = labels.indices.filter { isUnnamed(labels[$0]) }
        guard !candidates.isEmpty else { return nil }
        return candidates.first { $0 > (current ?? -1) } ?? candidates[0]
    }
}

/// Renders a meeting's structured turns into the `[Label:] text` transcript, resolving each turn's
/// `speakerID` against the speaker library's current name (or the id itself while unnamed) - the
/// single place "naming a voice updates every past transcript" runs from.
enum MeetingSpeakerTranscriptRenderer {
    /// The generic label for the user's own turns - used while the library's `isMe` voice has no
    /// name yet (see `label(for:nameForSpeakerID:meName:)`).
    static let meLabel = String(localized: "Me")

    static func render(
        _ turns: [MeetingTurnRecord], nameForSpeakerID: (String) -> String?, meName: String? = nil
    ) -> String {
        renderWithSpans(turns, nameForSpeakerID: nameForSpeakerID, meName: meName).text
    }

    /// `render` plus, for every rendered turn, the character range its text occupies in the
    /// returned string and its audio's seconds range - the data that makes any stretch of a
    /// meeting note tappable for playback (see `Transcription.meetingTurnSpans`). Built in the
    /// same pass as the text so the two can never drift apart; turns whose trimmed text is empty
    /// render nothing and get no span.
    static func renderWithSpans(
        _ turns: [MeetingTurnRecord], nameForSpeakerID: (String) -> String?, meName: String? = nil
    ) -> (text: String, spans: [TurnSpan]) {
        var paragraphs: [(label: String, entries: [(text: String, turn: MeetingTurnRecord)])] = []
        for turn in turns {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let label = label(for: turn, nameForSpeakerID: nameForSpeakerID, meName: meName)

            if paragraphs.last?.label == label {
                paragraphs[paragraphs.count - 1].entries.append((text, turn))
            } else {
                paragraphs.append((label, [(text, turn)]))
            }
        }

        var text = ""
        var spans: [TurnSpan] = []
        for paragraph in paragraphs {
            if !text.isEmpty { text += "\n\n" }
            text += "[\(paragraph.label):] "
            for (index, entry) in paragraph.entries.enumerated() {
                if index > 0 { text += " " }
                let startIndex = text.count
                text += entry.text
                if let span = TurnSpan(
                    startIndex: startIndex, endIndex: text.count,
                    startSeconds: Double(entry.turn.start) / Double(MeetingVAD.sampleRate),
                    endSeconds: Double(entry.turn.end) / Double(MeetingVAD.sampleRate),
                    speakerLabel: paragraph.label,
                    channel: entry.turn.isMicChannel ? "mic" : nil)
                {
                    spans.append(span)
                }
            }
        }
        return (text, spans)
    }

    /// Internal (not private) so the per-turn correction path (`MeetingSpeakerCorrection`) can
    /// resolve the exact label a turn renders under, keeping one source of label truth. A `isMe`
    /// turn renders the me voice's NAME once the library flags a voice as the user's own and that
    /// voice is named - `meName == nil` (unnamed voice, or a caller without the library) keeps the
    /// generic `meLabel`.
    static func label(for turn: MeetingTurnRecord, nameForSpeakerID: (String) -> String?, meName: String? = nil) -> String {
        if turn.isMe { return meName ?? meLabel }
        guard let speakerID = turn.speakerID else { return String(localized: "Others") }
        return nameForSpeakerID(speakerID) ?? speakerID
    }

    /// What a STORED label shows as right now: a note's spans keep the label they rendered with
    /// (an old note's me paragraphs stay stored as `meLabel`), so the me voice's current name maps
    /// on display instead - the same rule `label(for:nameForSpeakerID:meName:)` applies when the
    /// note is re-rendered. Any other stored label shows as-is.
    static func displayLabel(for storedLabel: String, meName: String?) -> String {
        storedLabel == meLabel ? (meName ?? storedLabel) : storedLabel
    }
}
