import Foundation
import SwiftData

enum TranscriptionStatus: String, Codable {
    case pending
    case completed
    case failed
    case canceled
}

@Model
final class Transcription {
    static let canceledTranscriptionText = "The transcription was canceled."

    var id: UUID = UUID()
    /// The transcript after filtering, vocabulary, formatting and word replacements.
    var text: String = ""
    /// The model's raw output; nil when processing changed nothing or for older transcriptions.
    var rawText: String?
    /// User-given name for this entry, shown above the text preview when set. `nil` for every
    /// pre-existing record, lightweight-migration safe the same way `isMeetingRecording` is.
    var title: String?
    var enhancedText: String?
    var timestamp: Date = Date()
    var duration: TimeInterval = 0
    var audioFileURL: String?
    var transcriptionModelName: String?
    var aiEnhancementModelName: String?
    var promptName: String?
    var transcriptionDuration: TimeInterval?
    var enhancementDuration: TimeInterval?
    var aiRequestSystemMessage: String?
    var aiRequestUserMessage: String?
    @Attribute(originalName: "powerModeName")
    var modeName: String?
    @Attribute(originalName: "powerModeEmoji")
    var modeEmoji: String?
    var transcriptionStatus: String?
    /// Whether this record is the one continuous, speaker-labelled transcript of a Meeting
    /// Capture session (left = "Me"/mic, right = "Others"/system in `audioFileURL`), rather than
    /// a normal dictation. Defaults to `false` so existing records need no migration.
    var isMeetingRecording: Bool = false
    /// JSON-encoded `[MeetingTurnRecord]` for a meeting recording - `nil` for every non-meeting
    /// record and for meeting records predating this field, both lightweight-migration safe the
    /// same way `isMeetingRecording` is (a new `Optional` stored property with a default). `text`
    /// is rendered from this via `MeetingSpeakerTranscriptRenderer`, not edited directly, once it
    /// is present.
    var meetingTurnsData: Data?
    /// JSON-encoded `[TurnSpan]` for a meeting recording - the character + seconds ranges that
    /// make the rendered `text` tappable for playback (see
    /// `MeetingSpeakerTranscriptRenderer.renderWithSpans`). `nil` for every non-meeting record
    /// and for meeting records predating this field, lightweight-migration safe the same way
    /// `meetingTurnsData` is; those notes render exactly as before, just without tap targets.
    var meetingTurnSpansData: Data?
    /// Non-`nil` once the record has been moved to "Recently Deleted" - the record and its audio
    /// are kept (see `TranscriptionTrashService`) until it is restored or purged after
    /// `TranscriptionTrashService.retentionDays`. `nil` for every pre-existing record, lightweight-
    /// migration safe the same way `isMeetingRecording` is.
    var deletedAt: Date?

    var meetingTurns: [MeetingTurnRecord]? {
        get { meetingTurnsData.flatMap { try? JSONDecoder().decode([MeetingTurnRecord].self, from: $0) } }
        set { meetingTurnsData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    var meetingTurnSpans: [TurnSpan]? {
        get { meetingTurnSpansData.flatMap { try? JSONDecoder().decode([TurnSpan].self, from: $0) } }
        set { meetingTurnSpansData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    /// The one way a meeting path writes the structured transcript: keeps the turns, the rendered
    /// note and the tap spans in sync, so `text` and `meetingTurnSpans` always describe the same
    /// rendering of `turns` (naming a voice re-renders both - see `SpeakerLibraryService`).
    /// `meName` is the library's `isMe` voice's name (see
    /// `MeetingSpeakerTranscriptRenderer.label`).
    func setMeetingTurns(_ turns: [MeetingTurnRecord], nameForSpeakerID: (String) -> String?, meName: String? = nil) {
        meetingTurns = turns
        let rendered = MeetingSpeakerTranscriptRenderer.renderWithSpans(turns, nameForSpeakerID: nameForSpeakerID, meName: meName)
        text = rendered.text
        meetingTurnSpans = rendered.spans
    }

    init(
        text: String,
        rawText: String? = nil,
        duration: TimeInterval,
        enhancedText: String? = nil,
        audioFileURL: String? = nil,
        transcriptionModelName: String? = nil,
        aiEnhancementModelName: String? = nil,
        promptName: String? = nil,
        transcriptionDuration: TimeInterval? = nil,
        enhancementDuration: TimeInterval? = nil,
        aiRequestSystemMessage: String? = nil,
        aiRequestUserMessage: String? = nil,
        modeName: String? = nil,
        modeEmoji: String? = nil,
        transcriptionStatus: TranscriptionStatus = .pending,
        isMeetingRecording: Bool = false
    ) {
        self.id = UUID()
        self.text = text
        self.rawText = Self.storedRawText(rawText, processedText: text)
        self.enhancedText = enhancedText
        self.timestamp = Date()
        self.duration = duration
        self.audioFileURL = audioFileURL
        self.transcriptionModelName = transcriptionModelName
        self.aiEnhancementModelName = aiEnhancementModelName
        self.promptName = promptName
        self.transcriptionDuration = transcriptionDuration
        self.enhancementDuration = enhancementDuration
        self.aiRequestSystemMessage = aiRequestSystemMessage
        self.aiRequestUserMessage = aiRequestUserMessage
        self.modeName = modeName
        self.modeEmoji = modeEmoji
        self.transcriptionStatus = transcriptionStatus.rawValue
        self.isMeetingRecording = isMeetingRecording
    }

    /// The model output worth keeping beside `processedText`: nil when processing left it as is.
    static func storedRawText(_ rawText: String?, processedText: String) -> String? {
        guard let rawText, rawText != processedText else { return nil }
        return rawText
    }

    func markAsCanceledTranscription(
        duration: TimeInterval? = nil,
        modelName: String? = nil
    ) {
        text = Self.canceledTranscriptionText
        rawText = nil
        enhancedText = nil
        transcriptionStatus = TranscriptionStatus.canceled.rawValue
        if let duration {
            self.duration = duration
        }
        if let modelName {
            transcriptionModelName = modelName
        }
        // Keep enhancement metadata when cancellation happens after an AI attempt.
        transcriptionDuration = nil
        aiRequestSystemMessage = nil
        aiRequestUserMessage = nil
    }
}
