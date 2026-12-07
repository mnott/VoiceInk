import SwiftUI

/// The spannable meeting-transcript body shared by the History detail view and the inline history
/// rows: when the note carries turn spans AND their audio still exists, each turn paragraph becomes
/// a visibly tappable, follow-along block (see `MeetingTranscriptParagraphs`); otherwise it renders
/// exactly as a plain Markdown note.
struct MeetingTranscriptView: View {
    let text: String
    /// Non-empty only when the spans point into `text` and the audio they seek in still exists.
    var spans: [TurnSpan] = []
    var onSpanTap: ((TurnSpan) -> Void)? = nil
    /// The audio player the visible player controls drive - the same instance, so tapping a span
    /// and the waveform never talk over each other. nil renders no playback affordances.
    var player: AudioPlayerManager? = nil
    var alignment: Alignment = .leading
    /// When set, each paragraph offers per-turn speaker correction (see
    /// `MeetingSpeakerCorrection`); nil renders exactly the playback-only transcript.
    var correction: MeetingSpeakerCorrection.Scope? = nil

    var body: some View {
        if !spans.isEmpty, let onSpanTap {
            MeetingTranscriptParagraphs(
                text: text,
                spans: spans,
                onSpanTap: onSpanTap,
                currentTime: player?.currentTime ?? 0,
                isPlaying: player?.isPlaying ?? false,
                seekCount: player?.seekCount ?? 0,
                alignment: alignment,
                meName: correction?.library.meVoice?.name,
                correction: correction
            )
        } else {
            MarkdownContentView(
                text,
                fontSize: 14,
                foregroundColor: AppTheme.Text.primary,
                alignment: alignment
            )
        }
    }
}

/// A meeting note rendered as one visibly tappable block per turn paragraph: hovering shows a
/// background tint, the link cursor and a play glyph before the speaker label; tapping the
/// paragraph seeks the player to its first turn. While audio plays, the paragraph containing the
/// playhead (see `TurnSpanLocator`) stays tinted and is auto-scrolled into view - replacing the
/// earlier invisible AttributedString links, which nobody could discover.
struct MeetingTranscriptParagraphs: View {
    let text: String
    let spans: [TurnSpan]
    let onSpanTap: (TurnSpan) -> Void
    let currentTime: TimeInterval
    let isPlaying: Bool
    /// Bumped on every `AudioPlayerManager.seek` - a scrub is an explicit "show me this moment",
    /// so it re-takes scroll control from a previous manual scroll.
    let seekCount: Int
    let alignment: Alignment
    /// The library's `isMe` voice's name - what a stored "[Me:]" label displays as (see
    /// `MeetingSpeakerTranscriptRenderer.displayLabel`). `nil` keeps "[Me:]".
    var meName: String? = nil
    var correction: MeetingSpeakerCorrection.Scope? = nil

    @State private var hoveredParagraph: Int?
    /// The paragraph whose correction popover is open (nil = none) - driven by both the hover
    /// glyph and the context menu, so there is exactly one popover per paragraph.
    @State private var correctingParagraph: Int?
    /// The paragraph the jump-to-unidentified button last landed on - the next click continues
    /// from there, cycling through the unnamed speakers.
    @State private var jumpedParagraph: Int?
    // ponytail: SwiftUI has no user-scroll notification on macOS 14 (onScrollGeometryChange is
    // 15+), so scroll intent is approximated with a local scrollWheel event monitor; the
    // programmatic scrollTo itself moves no wheel, needing no flag window. Scrolling the *outer*
    // detail scroll view also suspends follow-along - defensible, the user scrolled something.
    @State private var scrollMonitor: Any?
    @State private var userTookOverScroll = false

    private struct Paragraph {
        let id: Int
        let text: String
        /// `text` with display-time label mapping applied (a stored "[Me:]" shows the me voice's
        /// name); spans keep pointing into the STORED text.
        let displayText: String
        let spanIndices: [Int]
    }

    /// The note split into its `\n\n` paragraphs, each mapped to the turn spans it contains
    /// - spans are ordered and left-to-right (built by `renderWithSpans`), so a single containment
    /// check against the paragraph's offset window is enough.
    private var paragraphs: [Paragraph] {
        var result: [Paragraph] = []
        var offset = 0
        for (id, chunk) in text.components(separatedBy: "\n\n").enumerated() {
            let end = offset + chunk.count
            let spanIndices = spans.indices.filter { spans[$0].startIndex >= offset && spans[$0].startIndex < end }
            var displayText = chunk
            if let first = spanIndices.first {
                let stored = spans[first].speakerLabel
                let display = MeetingSpeakerTranscriptRenderer.displayLabel(for: stored, meName: meName)
                let prefix = "[\(stored):] "
                if display != stored, chunk.hasPrefix(prefix) {
                    displayText = "[\(display):] " + chunk.dropFirst(prefix.count)
                }
            }
            result.append(Paragraph(id: id, text: chunk, displayText: displayText, spanIndices: spanIndices))
            offset = end + 2
        }
        return result
    }

    /// The paragraph the playhead is in right now - playing OR scrubbed/paused there (the
    /// highlight follows a seek immediately, it is not gated on playback).
    private var activeParagraphID: Int? {
        guard let spanIndex = TurnSpanLocator.spanIndex(at: currentTime, in: spans) else { return nil }
        return paragraphs.first { $0.spanIndices.contains(spanIndex) }?.id
    }

    /// This note's per-paragraph stored labels (a paragraph renders under exactly one).
    private var paragraphLabels: [String] {
        paragraphs.map { $0.spanIndices.first.map { spans[$0].speakerLabel } ?? "" }
    }

    /// How many DISTINCT speakers in this note are still unnamed raw ids - the jump button's
    /// badge, and its visibility (hidden once every speaker is named).
    private var unnamedSpeakerCount: Int {
        Set(paragraphLabels.filter(TurnSpanLocator.isUnnamedSpeakerID)).count
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 2) {
                ForEach(paragraphs, id: \.id) { paragraph in
                    paragraphView(paragraph)
                        .id(paragraph.id)
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment)
            .overlay(alignment: .topTrailing) {
                if unnamedSpeakerCount > 0 {
                    jumpToUnnamedButton(proxy: proxy)
                        .padding(4)
                }
            }
            .onChange(of: isPlaying) { _, playing in
                if playing { userTookOverScroll = false }
            }
            .onChange(of: seekCount) { _, _ in
                userTookOverScroll = false
            }
            .onChange(of: activeParagraphID) { _, paragraphID in
                guard let paragraphID, !userTookOverScroll else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(paragraphID, anchor: .center)
                }
            }
            .onAppear {
                scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                    if isPlaying { userTookOverScroll = true }
                    return event
                }
            }
            .onDisappear {
                if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
                scrollMonitor = nil
            }
        }
    }

    /// Scrolls to the next paragraph whose speaker is still an unnamed raw id, cycling (see
    /// `TurnSpanLocator.nextUnnamedParagraphIndex`); a scrub or follow-along re-takes control.
    private func jumpToUnnamedButton(proxy: ScrollViewProxy) -> some View {
        Button {
            guard
                let target = TurnSpanLocator.nextUnnamedParagraphIndex(
                    after: jumpedParagraph, labels: paragraphLabels, isUnnamed: TurnSpanLocator.isUnnamedSpeakerID)
            else { return }
            jumpedParagraph = target
            userTookOverScroll = false
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(paragraphs[target].id, anchor: .center)
            }
        } label: {
            Image(systemName: "person.badge.clock")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(AppTheme.Text.muted)
                .padding(6)
                .background(Circle().fill(AppTheme.Surface.controlActive))
                .overlay(alignment: .topTrailing) {
                    Text(verbatim: "\(unnamedSpeakerCount)")
                        .font(.system(size: 8, weight: .bold))
                        .monospacedDigit()
                        .foregroundColor(AppTheme.Text.onAccent)
                        .padding(3)
                        .background(Circle().fill(AppTheme.Accent.primary))
                        .offset(x: 6, y: -6)
                }
        }
        .buttonStyle(.plain)
        .help("Jump to next unidentified speaker")
        .accessibilityLabel("Jump to next unidentified speaker")
    }

    @ViewBuilder
    private func paragraphView(_ paragraph: Paragraph) -> some View {
        if let spanIndex = paragraph.spanIndices.first, let correction {
            paragraphCore(paragraph)
                .contextMenu {
                    Button("Correct Speaker...") { correctingParagraph = paragraph.id }
                }
                .popover(isPresented: popoverBinding(paragraph)) {
                    MeetingSpeakerCorrectionPopover(
                        scope: correction,
                        span: spans[spanIndex],
                        spans: spans,
                        onDismiss: { correctingParagraph = nil }
                    )
                }
        } else {
            paragraphCore(paragraph)
        }
    }

    private func popoverBinding(_ paragraph: Paragraph) -> Binding<Bool> {
        Binding(
            get: { correctingParagraph == paragraph.id },
            set: { if !$0 { correctingParagraph = nil } }
        )
    }

    private func paragraphCore(_ paragraph: Paragraph) -> some View {
        let isHovered = hoveredParagraph == paragraph.id
        let isActive = activeParagraphID == paragraph.id
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            // Glyphs keep their column at all times (opacity, not existence) so hovering never
            // reflows the paragraph.
            HStack(spacing: 2) {
                // The tap target toggles: this paragraph playing shows the pause glyph, anything
                // else the play glyph (tapping seeks there and keeps playing / starts).
                Image(systemName: isActive && isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(AppTheme.Text.muted)
                    .opacity(isHovered ? 1 : 0)
                if correction != nil {
                    Button {
                        correctingParagraph = paragraph.id
                    } label: {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(AppTheme.Text.muted)
                    }
                    .buttonStyle(.plain)
                    .help("Correct Speaker")
                    .opacity(isHovered ? 1 : 0)
                }
            }
            .frame(width: correction == nil ? 11 : 25)
            Text(verbatim: paragraph.displayText)
                .font(.system(size: 14))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundColor(AppTheme.Text.primary)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? AppTheme.Surface.controlActive : isActive ? AppTheme.Surface.subtle : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onTapGesture {
            guard let spanIndex = paragraph.spanIndices.first else { return }
            onSpanTap(spans[spanIndex])
        }
        .onHover { hovering in
            hoveredParagraph = hovering ? paragraph.id : nil
            (hovering ? NSCursor.pointingHand : NSCursor.arrow).set()
        }
    }
}

extension AudioPlayerManager {
    /// A tapped transcript paragraph: pause when THIS paragraph is the one playing; otherwise
    /// seek to its start and play - tapping a DIFFERENT paragraph while playing continues
    /// playback there. Both History surfaces route their span taps through this, so the toggle
    /// behaves identically everywhere.
    func playSpan(_ span: TurnSpan) {
        if isPlaying, currentTime >= span.startSeconds, currentTime < span.endSeconds {
            pause()
            return
        }
        seek(to: span.startSeconds)
        if !isPlaying { play() }
    }
}
