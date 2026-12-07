import SwiftUI

struct TranscriptionDetailView: View {
    let transcription: Transcription
    var onInfoTap: (() -> Void)?
    /// Owned here and injected into `AudioPlayerView` so tapping a transcript span and the
    /// player controls drive the same `AVAudioPlayer`.
    @StateObject private var playerManager = AudioPlayerManager()
    @Environment(\.modelContext) private var modelContext

    private var hasAudioFile: Bool {
        if let urlString = transcription.audioFileURL,
            let url = URL(string: urlString),
            FileManager.default.fileExists(atPath: url.path)
        {
            return true
        }
        return false
    }

    /// A meeting note is tappable only when it carries spans AND the audio they point into still
    /// exists - otherwise (old notes, deleted audio) it renders exactly as it always did.
    private var playableSpans: [TurnSpan] {
        guard hasAudioFile, let spans = transcription.meetingTurnSpans, !spans.isEmpty else { return [] }
        return spans
    }

    var body: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 16) {
                    MessageBubble(
                        label: "Original",
                        text: transcription.text,
                        isEnhanced: false,
                        spans: playableSpans,
                        onSpanTap: { playerManager.playSpan($0) },
                        player: playerManager,
                        correction: MeetingSpeakerCorrection.Scope(
                            transcription: transcription, library: .shared, modelContext: modelContext)
                    )

                    if let enhancedText = transcription.enhancedText {
                        MessageBubble(
                            label: "Enhanced",
                            text: enhancedText,
                            isEnhanced: true
                        )
                    }
                }
                .padding(16)
            }

            if hasAudioFile, let urlString = transcription.audioFileURL,
                let url = URL(string: urlString)
            {
                VStack(spacing: 0) {
                    Divider()

                    AudioPlayerView(url: url, transcription: transcription, onInfoTap: onInfoTap, playerManager: playerManager)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                                .fill(AppTheme.Surface.materialCard)
                                .overlay {
                                    RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                                        .strokeBorder(AppTheme.Border.card, lineWidth: 1)
                                }
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }
            }
        }
        .padding(.vertical, 12)
    }
}

private struct MessageBubble: View {
    let label: LocalizedStringKey
    let text: String
    let isEnhanced: Bool
    /// Non-empty only for a meeting note whose audio still exists: each turn paragraph becomes a
    /// visibly tappable block (see `MeetingTranscriptView`). Empty renders the note exactly
    /// as before.
    var spans: [TurnSpan] = []
    var onSpanTap: ((TurnSpan) -> Void)? = nil
    /// The bubble's own audio player - the same instance the waveform controls drive - read here
    /// for the follow-along highlight while playback runs. nil for bubbles with no playback.
    var player: AudioPlayerManager? = nil
    /// Speaker-correction scope for a meeting note; nil for bubbles without one.
    var correction: MeetingSpeakerCorrection.Scope? = nil

    var body: some View {
        HStack(alignment: .bottom) {
            if isEnhanced { Spacer(minLength: 60) }

            VStack(alignment: isEnhanced ? .leading : .trailing, spacing: 4) {
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(AppTheme.Text.muted)
                    .padding(.horizontal, 12)

                ScrollView {
                    MeetingTranscriptView(
                        text: text,
                        spans: spans,
                        onSpanTap: onSpanTap,
                        player: player,
                        alignment: isEnhanced ? .leading : .trailing,
                        correction: correction
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .frame(maxHeight: 350)
                .background {
                    if isEnhanced {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                            .fill(AppTheme.Surface.subtle)
                            .overlay {
                                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                                    .strokeBorder(AppTheme.Border.tint, lineWidth: 1)
                            }
                    } else {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                            .fill(AppTheme.Surface.materialCard)
                            .overlay(
                                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                                    .strokeBorder(AppTheme.Border.subtle, lineWidth: 1)
                            )
                    }
                }
                .hoverCopyButton(textToCopy: text)
            }

            if !isEnhanced { Spacer(minLength: 60) }
        }
    }

}
