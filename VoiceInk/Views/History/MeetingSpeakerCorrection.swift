import SwiftData
import SwiftUI

/// Per-paragraph speaker corrections on a rendered meeting transcript. Every action edits the ONE
/// `MeetingTurnRecord` its span maps to (or the whole label set, for naming a voice) and then goes
/// through `Transcription.setMeetingTurns`, so the note's text and spans are rebuilt consistently
/// - no span surgery. Where a correction is also a voice-identification signal, the corrected
/// span's clip feeds the target library voice (embeddings improve over time).
///
/// NOTE on durability: a later "Identify Speakers"/re-diarize pass reassigns whole diarized slots
/// and can overwrite these display-level corrections. That wipe is ACCEPTED: re-diarization
/// starts fresh but matches against better embeddings - which these corrections just fed.
@MainActor
enum MeetingSpeakerCorrection {
    /// Everything an action needs: the note being corrected, the speaker library names resolve
    /// against, and the SwiftData context to save re-renders into.
    struct Scope {
        let transcription: Transcription
        let library: SpeakerLibraryStore
        let modelContext: ModelContext
    }

    /// The rendered "Me"/"Others" labels (`MeetingSpeakerTranscriptRenderer.label`'s fallbacks) -
    /// compared against span labels to special-case "move to Me"/"move to Others".
    private static var meLabel: String { MeetingSpeakerTranscriptRenderer.meLabel }
    private static var othersLabel: String { String(localized: "Others") }

    /// Cap on the clip one correction extracts - same ceiling as
    /// `MeetingSpeakerIdentifier.maxSampleClipSamples`.
    private static let maxClipSamples = 160_000

    // MARK: - Mapping a span back to its turn

    /// The turn a span was rendered from: spans store their turn's audio range in seconds, turns
    /// in 16 kHz samples, and `renderWithSpans` derives one from the other - so exact round-trip
    /// matching on both boundaries identifies the turn. `nil` when no turn matches (stale spans)
    /// or the seconds don't round-trip into valid sample offsets.
    static func turnIndex(matching span: TurnSpan, in turns: [MeetingTurnRecord]) -> Int? {
        guard let start = Int(exactly: (span.startSeconds * MeetingVAD.sampleRate).rounded()),
            let end = Int(exactly: (span.endSeconds * MeetingVAD.sampleRate).rounded()),
            start >= 0, end >= 0
        else { return nil }
        return turns.firstIndex { $0.start == start && $0.end == end }
    }

    /// The label a turn renders under right now (the renderer's own rule - `isMe` -> the me
    /// voice's name or "Me", no `speakerID` -> "Others", otherwise the library name or the raw
    /// id).
    static func renderedLabel(for turn: MeetingTurnRecord, library: SpeakerLibraryStore) -> String {
        MeetingSpeakerTranscriptRenderer.label(for: turn, nameForSpeakerID: { library.name(for: $0) }, meName: library.meVoice?.name)
    }

    /// The speaker-library id behind `span`: the turn it maps to carries it - or, when the span is
    /// stale against the turns (labels drifted, e.g. the voice was renamed after the note rendered),
    /// the id of any turn still rendering the span's label. `nil` when neither resolves.
    static func speakerID(for span: TurnSpan, in turns: [MeetingTurnRecord], library: SpeakerLibraryStore) -> String? {
        if let index = turnIndex(matching: span, in: turns), let id = turns[index].speakerID { return id }
        return turns.first { renderedLabel(for: $0, library: library) == span.speakerLabel }?.speakerID
    }

    /// The library voice a correction targets, resolved deterministically: the span's `speakerID`
    /// (via ``speakerID(for:in:library:)``) when a voice exists for it, else - given a clip
    /// embedding - the best embed match, else a fresh registration from the clip (`preferredID` =
    /// the span's `spk-` label when it looks like one, so a session id keeps its id - the same
    /// rule `MeetingSpeakerIdentifier` registers under). `registeredFresh` marks a voice whose
    /// registration already carries this exact embedding+clip, so callers skip re-recording it.
    private static func resolveTargetVoice(
        span: TurnSpan, clip: [Int16]?, embedding: [Float]?, scope: Scope
    ) -> (id: String, registeredFresh: Bool)? {
        let turns = scope.transcription.meetingTurns ?? []
        if let id = speakerID(for: span, in: turns, library: scope.library), scope.library.voice(for: id) != nil {
            return (id, false)
        }
        guard let embedding else { return nil }
        if let match = SpeakerMatching.bestMatch(for: embedding, in: scope.library.voices) {
            return (match.id, false)
        }
        let voice = scope.library.registerVoice(
            embedding: embedding, clipSamples: clip, meetingID: scope.transcription.id,
            preferredID: span.speakerLabel.hasPrefix("spk-") ? span.speakerLabel : nil)
        return (voice.id, true)
    }

    /// The corrected turn's audio, straight out of the record's stereo WAV: the turn's own channel
    /// (`isMicChannel` -> mic, else system), falling back to the system channel when the mic slice
    /// is all zeros (imported audio keeps the mic channel silent), bounds-checked against the
    /// channel and capped at 10 s. `nil` on any failure or empty result - callers skip learning
    /// silently.
    // ponytail: readChannels loads the whole file (fine for the Identify Speakers path it was
    // built for); a multi-hour meeting costs a transient memory spike on each correction -
    // switch to a ChannelReader window read if that ever matters.
    static func clipSamples(for turn: MeetingTurnRecord, span: TurnSpan, audioURL: URL?) -> [Int16]? {
        guard let audioURL, let channels = try? MeetingRecordingWriter.readChannels(from: audioURL) else { return nil }
        func slice(_ channel: [Int16]) -> [Int16]? {
            let upper = min(min(turn.end, channel.count), turn.start + maxClipSamples)
            guard turn.start < upper else { return nil }
            return Array(channel[turn.start..<upper])
        }
        // A mic turn's audio lives in the mic channel - unless that slice is all zeros (imported
        // audio keeps the mic channel silent), which falls back to the system channel.
        guard var samples = slice(turn.isMicChannel ? channels.mic : channels.system) else { return nil }
        if turn.isMicChannel, samples.allSatisfy({ $0 == 0 }) {
            guard let system = slice(channels.system) else { return nil }
            samples = system
        }
        return samples.isEmpty ? nil : samples
    }

    /// The span's OWN seconds range sliced off the note's audio file - the fallback for a stale
    /// span whose turn no longer exists (`turnIndex(matching:) == nil`, e.g. a re-diarize replaced
    /// the turns under an open note): spans carry their audio range independently of the turn
    /// mapping. Channel per the span's tag, with the same all-zeros-mic fallback as
    /// ``clipSamples(for:span:audioURL:)``; capped at the same ceiling. `nil` on any failure.
    static func spanClipSamples(for span: TurnSpan, audioURL: URL?) -> [Int16]? {
        guard let audioURL, let channels = try? MeetingRecordingWriter.readChannels(from: audioURL) else { return nil }
        let start = Int((span.startSeconds * MeetingVAD.sampleRate).rounded())
        let end = Int((span.endSeconds * MeetingVAD.sampleRate).rounded())
        func slice(_ channel: [Int16]) -> [Int16]? {
            guard start >= 0, start < end else { return nil }
            let upper = min(min(end, channel.count), start + maxClipSamples)
            guard start < upper else { return nil }
            return Array(channel[start..<upper])
        }
        guard var samples = slice(span.channel == "mic" ? channels.mic : channels.system) else { return nil }
        if span.channel == "mic", samples.allSatisfy({ $0 == 0 }) {
            guard let system = slice(channels.system) else { return nil }
            samples = system
        }
        return samples.isEmpty ? nil : samples
    }

    // MARK: - (a) Name this voice

    /// Names the voice behind `label` - the whole transcript (this note and every other meeting
    /// referencing the voice) relabels, via `SpeakerLibraryService.rename`. The target voice is
    /// resolved from the CLICKED turn first (``resolveTargetVoice``): its `speakerID` when a
    /// library voice exists, otherwise the label's own id set, otherwise a clip match or fresh
    /// registration - so there is always something to name even when the note's rendered labels
    /// no longer map onto its ids. The clip comes from the clicked turn's audio, falling back to
    /// the span's own seconds range (``spanClipSamples(for:audioURL:)``) for a stale span.
    ///
    /// A typed name that EQUALS an existing library voice's name never registers a second voice:
    /// this label's turns merge onto the existing one (ids re-pointed, clip fed to it). Naming a
    /// "Me" label renames the library's `isMe` voice (registering it `isMe` if it didn't exist).
    ///
    /// This note is then made visibly consistent in one pass: every turn rendering `label` - or
    /// already carrying the voice's id - ends up on it, and the re-render goes through
    /// `setMeetingTurns`. Returns `nil` on success, else a user-facing error line (e.g. the
    /// span's audio is gone entirely) for the popover to show instead of silently doing nothing.
    @discardableResult
    static func nameVoice(
        label: String, to newName: String, span: TurnSpan, scope: Scope,
        embed: ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async -> String? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != label else { return nil }
        guard var turns = scope.transcription.meetingTurns, !turns.isEmpty else { return nil }

        let audioURL = scope.transcription.audioFileURL.flatMap(URL.init(string:))
        var clip: [Int16]?
        if let index = turnIndex(matching: span, in: turns) {
            clip = clipSamples(for: turns[index], span: span, audioURL: audioURL)
        }
        if clip == nil { clip = spanClipSamples(for: span, audioURL: audioURL) }
        var embedding: [Float]?
        if let clip { embedding = await embed(clip) }

        // Naming onto an existing voice's name MERGES - a second voice with the same name is how
        // the library ended up with duplicates. (A "Me" label is excluded: the me voice is the
        // user themselves, never merged into another person.)
        if label != meLabel, let existing = scope.library.voices.first(where: { $0.name == trimmed }) {
            for index in turns.indices
            where !turns[index].isMe && turns[index].speakerID != existing.id
                && renderedLabel(for: turns[index], library: scope.library) == label {
                turns[index].speakerID = existing.id
            }
            scope.transcription.setMeetingTurns(
                turns, nameForSpeakerID: { scope.library.name(for: $0) }, meName: scope.library.meVoice?.name)
            try? scope.modelContext.save()
            if let embedding, let clip {
                scope.library.recordMatch(id: existing.id, embedding: embedding, clipSamples: clip, meetingID: scope.transcription.id)
            }
            return nil
        }

        let target: (id: String, registeredFresh: Bool)?
        if label == meLabel, let me = scope.library.meVoice {
            target = (me.id, false)
        } else {
            target = resolveTargetVoice(span: span, clip: clip, embedding: embedding, scope: scope)
        }
        guard let target else {
            return String(localized: "This speaker's audio is missing, so the voice can't be identified.")
        }
        if label == meLabel, target.registeredFresh { scope.library.setIsMe(id: target.id, isMe: true) }

        // The rename relabels every OTHER meeting referencing the voice; the remap below then
        // makes THIS note consistent in one pass - turns that rendered `label` without carrying
        // the voice's id (ids absent, stale span label) adopt it here, and the rebuild through
        // `setMeetingTurns` re-renders text and spans together.
        SpeakerLibraryService.rename(id: target.id, to: trimmed, library: scope.library, modelContext: scope.modelContext)
        for index in turns.indices
        where !turns[index].isMe && turns[index].speakerID != target.id
            && renderedLabel(for: turns[index], library: scope.library) == label {
            turns[index].speakerID = target.id
        }
        scope.transcription.setMeetingTurns(
            turns, nameForSpeakerID: { scope.library.name(for: $0) }, meName: scope.library.meVoice?.name)
        try? scope.modelContext.save()

        // Learning: feed the corrected span's clip to the target voice. A freshly registered
        // voice already carries this exact embedding + clip (registering IS its first sample), so
        // recording again would double-count one correction.
        if !target.registeredFresh, let embedding, let clip {
            scope.library.recordMatch(id: target.id, embedding: embedding, clipSamples: clip, meetingID: scope.transcription.id)
        }
        return nil
    }

    // MARK: - (b)/(c)/(d) Move one turn / this is me

    /// Moves exactly the turn `span` renders to the note's speaker behind `targetLabel` - a
    /// rendered "Me" label makes the turn a `isMe` one, "Others" clears its `speakerID`, anything
    /// else re-points `speakerID` at the id that label renders for in this note. Exactly this
    /// turn, never the whole voice. The turn's clip then feeds only the TARGET voice.
    static func moveTurn(
        span: TurnSpan, toLabel targetLabel: String, scope: Scope,
        embed: ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async {
        let turns = scope.transcription.meetingTurns ?? []
        if targetLabel == meLabel {
            await applyTurnChange(span: span, scope: scope, learningID: nil, embed: embed) { $0.isMe = true }
        } else if targetLabel == othersLabel {
            await applyTurnChange(span: span, scope: scope, learningID: nil, embed: embed) {
                $0.isMe = false
                $0.speakerID = nil
            }
        } else {
            let ids = Set(
                turns.filter { renderedLabel(for: $0, library: scope.library) == targetLabel }.compactMap(\.speakerID))
            guard let id = ids.first else { return }
            await applyTurnChange(span: span, scope: scope, learningID: id, embed: embed) {
                $0.isMe = false
                $0.speakerID = id
            }
        }
    }

    /// Moves exactly the turn `span` renders onto a library voice that appears nowhere in this
    /// note - the popover's "other known voices" section. Learning identical to `moveTurn`.
    static func moveTurn(
        span: TurnSpan, toVoice targetVoice: SpeakerVoice, scope: Scope,
        embed: ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async {
        await applyTurnChange(span: span, scope: scope, learningID: targetVoice.id, embed: embed) {
            $0.isMe = false
            $0.speakerID = targetVoice.id
        }
    }

    /// Claims the WHOLE voice the turn `span` renders as the user's own: the resolved voice
    /// (``resolveTargetVoice`` - clicked turn's id, else a clip match or fresh registration) is
    /// flagged `isMe` in the library - the same flag in-person "This is me" sets - and every turn
    /// in this note carrying that voice, or rendering its label without an id, flips to `isMe`,
    /// so the whole transcript re-renders as "[Me:]" in one pass via `setMeetingTurns`. The
    /// span's clip still feeds that voice. A turn that already renders "Me" is never re-claimed;
    /// with no voice resolvable at all (no clip/embedding), the claim falls back to this one turn,
    /// display-level.
    static func markAsMe(
        span: TurnSpan, scope: Scope,
        embed: ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async {
        guard var turns = scope.transcription.meetingTurns, !turns.isEmpty,
            let index = turnIndex(matching: span, in: turns), !turns[index].isMe, span.speakerLabel != meLabel
        else { return }

        let audioURL = scope.transcription.audioFileURL.flatMap(URL.init(string:))
        let clip = clipSamples(for: turns[index], span: span, audioURL: audioURL)
        var embedding: [Float]?
        if let clip { embedding = await embed(clip) }

        guard let target = resolveTargetVoice(span: span, clip: clip, embedding: embedding, scope: scope) else {
            await applyTurnChange(span: span, scope: scope, learningID: nil, embed: embed) { $0.isMe = true }
            return
        }

        scope.library.setIsMe(id: target.id, isMe: true)
        for turnIndex in turns.indices where !turns[turnIndex].isMe {
            if turns[turnIndex].speakerID == target.id
                || (turns[turnIndex].speakerID == nil
                    && renderedLabel(for: turns[turnIndex], library: scope.library) == span.speakerLabel) {
                turns[turnIndex].isMe = true
            }
        }
        scope.transcription.setMeetingTurns(
            turns, nameForSpeakerID: { scope.library.name(for: $0) }, meName: scope.library.meVoice?.name)
        try? scope.modelContext.save()

        // Learning: same rule as `nameVoice` - a freshly registered voice already carries this
        // exact embedding + clip.
        if !target.registeredFresh, let embedding, let clip {
            scope.library.recordMatch(id: target.id, embedding: embedding, clipSamples: clip, meetingID: scope.transcription.id)
        }
    }

    // MARK: - (e) Use this paragraph as an enrollment sample

    /// Files this paragraph's audio into its voice's ENROLLMENT set and feeds the embedding
    /// (recordMatch) - the "I know a better sample of this voice" action: the clip counts against
    /// `SpeakerEnrollment`'s per-voice budget and is what a model-change re-embedding later
    /// averages (see `SpeakerLibraryStore.reenrollEmbeddings`). Audio precedence identical to
    /// `nameVoice` (the clicked turn's slice, else the span's own seconds range). An unknown
    /// speaker registers as a new voice from this sample - the same resolution
    /// ``resolveTargetVoice`` applies everywhere. Display-level no-op: the note is never
    /// re-rendered. Returns `nil` on success, else a user-facing error line.
    @discardableResult
    static func useAsSample(
        span: TurnSpan, scope: Scope,
        embed: ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async -> String? {
        let turns = scope.transcription.meetingTurns ?? []
        let audioURL = scope.transcription.audioFileURL.flatMap(URL.init(string:))
        var clip = turnIndex(matching: span, in: turns).flatMap { clipSamples(for: turns[$0], span: span, audioURL: audioURL) }
        if clip == nil { clip = spanClipSamples(for: span, audioURL: audioURL) }
        guard let clip else {
            return String(localized: "This speaker's audio is missing, so the voice can't be identified.")
        }

        let embedding = await embed(clip)
        guard let target = resolveTargetVoice(span: span, clip: clip, embedding: embedding, scope: scope) else {
            return String(localized: "This speaker's audio is missing, so the voice can't be identified.")
        }
        // A freshly registered voice already carries this exact embedding + clip as its first
        // sample; otherwise feed both the fingerprint and the enrollment budget. A clip whose
        // embedding failed still counts as an enrollment sample - it's for a FUTURE model.
        if !target.registeredFresh {
            if let embedding {
                scope.library.recordMatch(id: target.id, embedding: embedding, clipSamples: clip, meetingID: scope.transcription.id)
            } else {
                scope.library.enroll(clip, voiceID: target.id)
            }
        }
        return nil
    }

    /// The one place a per-turn edit lands: mutate the single turn its span maps to, re-render via
    /// `setMeetingTurns` (text and spans rebuild consistently - no span surgery), save, then feed
    /// the corrected clip to `learningID`'s voice. A nil/unknown `learningID` (Me/Others moves)
    /// learns nothing - a wrong-voice clip must never land on another voice.
    private static func applyTurnChange(
        span: TurnSpan, scope: Scope, learningID: String?,
        embed: ([Int16]) async -> [Float]?, _ mutate: (inout MeetingTurnRecord) -> Void
    ) async {
        guard var turns = scope.transcription.meetingTurns,
            let index = turnIndex(matching: span, in: turns)
        else { return }
        mutate(&turns[index])
        scope.transcription.setMeetingTurns(
            turns, nameForSpeakerID: { scope.library.name(for: $0) }, meName: scope.library.meVoice?.name)
        try? scope.modelContext.save()

        guard let learningID else { return }
        let audioURL = scope.transcription.audioFileURL.flatMap(URL.init(string:))
        guard let clip = clipSamples(for: turns[index], span: span, audioURL: audioURL),
            let embedding = await embed(clip)
        else { return }
        scope.library.recordMatch(id: learningID, embedding: embedding, clipSamples: clip, meetingID: scope.transcription.id)
    }
}

/// The per-paragraph correction popover ("Correct Speaker..." on a meeting transcript paragraph):
/// name the voice this paragraph renders under (relabels the whole transcript), move exactly this
/// turn to another speaker in the note or any other known voice, or claim it as "[Me:]".
/// Styling mirrors `IdentifySpeakersSheet`.
struct MeetingSpeakerCorrectionPopover: View {
    let scope: MeetingSpeakerCorrection.Scope
    /// The span of the paragraph's first turn - the one every action targets.
    let span: TurnSpan
    /// All of the note's spans - the source of "the other labels in this note".
    let spans: [TurnSpan]
    let onDismiss: () -> Void

    @State private var draft = ""
    /// Set when an action fails instead of silently no-oping (e.g. naming a leftover span whose
    /// audio is gone entirely) - shown inline; the popover stays open so the user can retry.
    @State private var errorMessage: String?

    private var meLabel: String { String(localized: "Me") }

    private var namedSuggestions: [String] {
        scope.library.voices.compactMap(\.name).sorted()
    }

    /// This note's other distinct labels (minus the corrected paragraph's own).
    private var otherNoteLabels: [String] {
        var seen = Set<String>()
        return spans.map(\.speakerLabel).filter { $0 != span.speakerLabel && seen.insert($0).inserted }
    }

    /// Library voices that appear nowhere in this note - one id per label by construction, so
    /// "not behind any label" is just "not among the note's turn ids".
    private var offNoteVoices: [SpeakerVoice] {
        let noteIDs = Set((scope.transcription.meetingTurns ?? []).compactMap(\.speakerID))
        return scope.library.voices.filter { $0.name != nil && !noteIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Section 1: name this voice (whole transcript relabels).
            VStack(alignment: .leading, spacing: 6) {
                Text("Correct Speaker").font(.headline)
                Text(
                    verbatim: "[\(MeetingSpeakerTranscriptRenderer.displayLabel(for: span.speakerLabel, meName: scope.library.meVoice?.name)):]"
                )
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)

                TextField("Name", text: $draft)
                    .textFieldStyle(.roundedBorder)

                if !namedSuggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(namedSuggestions, id: \.self) { name in
                                Button(name) { draft = name }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                Button("Name This Voice") {
                    Task {
                        if let error = await MeetingSpeakerCorrection.nameVoice(
                            label: span.speakerLabel, to: draft, span: span, scope: scope)
                        {
                            errorMessage = error
                        } else {
                            onDismiss()
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .onAppear(perform: prefillCurrentName)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(AppTheme.Status.error)
                }
            }

            Divider()

            // Section 2: move exactly this turn to another speaker in this note.
            if !otherNoteLabels.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Move this turn to:").font(.subheadline.weight(.medium))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(otherNoteLabels, id: \.self) { label in
                                Button("[\(label)]") {
                                    Task {
                                        await MeetingSpeakerCorrection.moveTurn(span: span, toLabel: label, scope: scope)
                                        onDismiss()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Divider()
            }

            // Section 3: other known voices not appearing in this note.
            if !offNoteVoices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Other known voices").font(.subheadline.weight(.medium))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(offNoteVoices, id: \.id) { voice in
                                Button(voice.name ?? voice.id) {
                                    Task {
                                        await MeetingSpeakerCorrection.moveTurn(span: span, toVoice: voice, scope: scope)
                                        onDismiss()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Divider()
            }

            // Section 4: claim this turn's voice as the user's own.
            Button("This is Me") {
                Task {
                    await MeetingSpeakerCorrection.markAsMe(span: span, scope: scope)
                    onDismiss()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(span.speakerLabel == meLabel)

            // Section 5: keep this paragraph's audio as the voice's enrollment sample (feeds the
            // embedding too) - for when the library heard a better version of this voice.
            Button("Use As Sample") {
                Task {
                    if let error = await MeetingSpeakerCorrection.useAsSample(span: span, scope: scope) {
                        errorMessage = error
                    } else {
                        onDismiss()
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(
                "Saves this paragraph's audio as one of this voice's enrollment samples and feeds its fingerprint. Enrollment samples let a future speaker-embedding model re-learn the voice from raw audio.")
        }
        .padding(20)
        .frame(width: 340)
    }

    /// Prefills the name field with the label's CURRENT voice name, so re-naming an already-named
    /// voice starts from it instead of an empty field.
    private func prefillCurrentName() {
        guard draft.isEmpty else { return }
        let turns = scope.transcription.meetingTurns ?? []
        guard
            let id = MeetingSpeakerCorrection.speakerID(for: span, in: turns, library: scope.library),
            let name = scope.library.name(for: id)
        else { return }
        draft = name
    }
}
