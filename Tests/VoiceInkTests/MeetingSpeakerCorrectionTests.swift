import Foundation
import SwiftData
import Testing

@testable import VoiceInk

extension SharedSpeakerLibrarySuites {
/// Per-paragraph speaker corrections (`MeetingSpeakerCorrection`): naming a voice from a span,
/// moving exactly one turn to another speaker, and claiming a turn as "[Me:]" - each re-rendering
/// the note through `Transcription.setMeetingTurns` (no span surgery) and, where the action is
/// also a voice-identification signal, feeding the corrected clip to the target library voice
/// only. Runs against `SpeakerLibraryStore.shared` (its init is private) like the assignment
/// tests; every voice a test registers carries a per-run unique id and is deleted again, so the
/// developer's real library is neither matched against nor polluted.
@MainActor
struct MeetingSpeakerCorrectionTests {
    /// 17 dimensions on purpose: neither a real WeSpeaker embedding (256-dim) nor another test's
    /// synthetic 3-dim vector can even be compared against it (`cosineSimilarity` guards on equal
    /// dims), so `bestMatch` deterministically fails and the register path always runs - whatever
    /// the shared library happens to contain.
    private static let fakeEmbedding: [Float] = (0..<17).map { Float(sin(Double($0) * 0.7)) }

    private func makeContext() throws -> ModelContext {
        ModelContext(
            try ModelContainer(for: Transcription.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    /// A meeting Transcription whose turns address into a real tiny stereo WAV (silent mic,
    /// non-silent system channel), rendered once so it carries text + spans.
    private func makeTranscriptionWithAudio(
        turns: [MeetingTurnRecord], context: ModelContext, amplitude: Int16 = 7
    ) throws -> Transcription {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("correction-\(UUID().uuidString).wav")
        let frames = turns.map(\.end).max() ?? 16_000
        let writer = try MeetingRecordingWriter(url: url)
        try writer.append(mic: [Int16](repeating: 0, count: frames), system: [Int16](repeating: amplitude, count: frames))
        try writer.finish()

        let transcription = Transcription(
            text: "", duration: Double(frames) / 16_000, audioFileURL: url.absoluteString, isMeetingRecording: true)
        transcription.setMeetingTurns(turns) { SpeakerLibraryStore.shared.name(for: $0) }
        context.insert(transcription)
        return transcription
    }

    @Test func nameVoiceRegistersAndNamesAnUnregisteredSessionID() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let sessionID = "spk-" + UUID().uuidString.prefix(6)
        let otherID = "spk-" + UUID().uuidString.prefix(6)
        defer { library.delete(id: sessionID) }

        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: sessionID, start: 0, end: 32_000, text: "hello there"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 1, speakerID: otherID, start: 32_000, end: 64_000, text: "hi back"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: sessionID, start: 64_000, end: 96_000, text: "more words"),
        ]
        // Floor-passing audio (2 s @ rms ~2000): the corrected span's clip must actually be
        // filed, not silently dropped by the intake floor.
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context, amplitude: 2_000)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)

        let spans = transcription.meetingTurnSpans ?? []
        #expect(spans[0].speakerLabel == sessionID, "an unregistered id renders as itself")
        await MeetingSpeakerCorrection.nameVoice(
            label: sessionID, to: "Alice", span: spans[0], scope: scope, embed: { _ in Self.fakeEmbedding })

        let voice = library.voice(for: sessionID)
        let clipCount = voice?.sampleClipFileNames.count ?? 0
        #expect(voice != nil, "the session id is registered as-is")
        #expect(voice?.name == "Alice")
        #expect(voice?.embeddingCount == 1, "registering is the one sample - the correction is not double-counted")
        #expect(clipCount > 0, "the corrected span's clip was kept")

        #expect(transcription.text.contains("[Alice:] hello there"))
        #expect(transcription.text.contains("[Alice:] more words"), "BOTH spans of the id relabel")
        #expect(transcription.text.contains("[\(otherID):] hi back"), "the other speaker's spans are untouched")
        #expect((transcription.meetingTurns ?? []).allSatisfy { $0.speakerID == sessionID || $0.speakerID == otherID })
    }

    @Test func nameVoiceResolvesThroughTheClickedTurnWhenSpanLabelsAreStale() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let voiceID = "spk-" + UUID().uuidString.prefix(6)
        defer { library.delete(id: voiceID) }

        let otherID = "spk-" + UUID().uuidString.prefix(6)
        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: voiceID, start: 0, end: 16_000, text: "first"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 1, speakerID: otherID, start: 16_000, end: 32_000, text: "middle"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: voiceID, start: 32_000, end: 48_000, text: "second"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)

        // Drift: the voice is renamed after the note rendered, so every turn now renders "Temp"
        // while the persisted spans still carry the old label - no turn renders the span's label.
        library.rename(id: voiceID, to: "Temp")
        let staleLabel = (transcription.meetingTurnSpans ?? [])[0].speakerLabel

        await MeetingSpeakerCorrection.nameVoice(
            label: staleLabel, to: "Final", span: (transcription.meetingTurnSpans ?? [])[0], scope: scope,
            embed: { _ in Self.fakeEmbedding })

        #expect(library.voice(for: voiceID)?.name == "Final", "the rename landed on the clicked turn's voice")
        #expect(!transcription.text.contains("[Temp:]") && !transcription.text.contains("[\(staleLabel):]"))
        #expect(transcription.text.contains("[Final:] first"))
        #expect(transcription.text.contains("[Final:] second"), "EVERY paragraph of the voice relabels")
        #expect(transcription.text.contains("[\(otherID):] middle"), "the other speaker's paragraph is untouched")
    }

    @Test func nameVoiceAdoptsTurnsThatRenderTheLabelWithoutAnID() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let fooName = "Foo-" + UUID().uuidString.prefix(6)
        let beforeIDs = Set(library.voices.map(\.id))

        // Undiarized turns: no speakerID anywhere, all rendering the generic "Others" label.
        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: nil, speakerID: nil, start: 0, end: 16_000, text: "first"),
            MeetingTurnRecord(isMe: false, diarizedSlot: nil, speakerID: nil, start: 16_000, end: 32_000, text: "second"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)
        #expect((transcription.meetingTurnSpans ?? []).allSatisfy { $0.speakerLabel == "Others" })

        await MeetingSpeakerCorrection.nameVoice(
            label: "Others", to: fooName, span: (transcription.meetingTurnSpans ?? [])[0], scope: scope,
            embed: { _ in (0..<19).map { $0 == 18 ? Float(1) : Float(0) } })

        let newIDs = Set(library.voices.map(\.id)).subtracting(beforeIDs)
        #expect(newIDs.count == 1, "one voice is registered from the clip")
        for id in newIDs {
            #expect(library.voice(for: id)?.name == fooName)
            #expect(library.voice(for: id)?.embeddingCount == 1, "registering is the one sample")
            library.delete(id: id)
        }

        #expect(!transcription.text.contains("[Others:]"), "no turn is left under the generic label")
        #expect(transcription.text == "[\(fooName):] first second", "both turns relabel (adjacent same-speaker turns share one paragraph)")
        #expect((transcription.meetingTurns ?? []).allSatisfy { $0.speakerID != nil }, "the turns adopted the voice's id")
        #expect((transcription.meetingTurnSpans ?? []).map(\.speakerLabel) == [fooName, fooName], "every turn that rendered Others carries the named voice's label")
    }

    @Test func moveTurnMovesExactlyOneTurnAndFeedsOnlyTheTargetVoice() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let voiceA = library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID())
        let voiceB = library.registerVoice(embedding: [0, 1, 0], clipSamples: nil, meetingID: UUID())
        defer {
            library.delete(id: voiceA.id)
            library.delete(id: voiceB.id)
        }

        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: voiceA.id, start: 0, end: 16_000, text: "from a one"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 1, speakerID: voiceB.id, start: 16_000, end: 32_000, text: "from b"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: voiceA.id, start: 32_000, end: 48_000, text: "from a two"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)

        let countA = library.voice(for: voiceA.id)?.embeddingCount
        let countB = library.voice(for: voiceB.id)?.embeddingCount
        await MeetingSpeakerCorrection.moveTurn(
            span: (transcription.meetingTurnSpans ?? [])[0], toLabel: voiceB.id, scope: scope, embed: { _ in [1, 0, 0] })

        let updatedTurns = transcription.meetingTurns ?? []
        #expect(updatedTurns[0].speakerID == voiceB.id, "exactly the first turn moves")
        #expect(updatedTurns[1].speakerID == voiceB.id)
        #expect(updatedTurns[2].speakerID == voiceA.id, "the untouched turns keep their speaker")
        #expect(updatedTurns.map(\.start) == turns.map(\.start), "audio offsets never move")

        let updatedSpans = transcription.meetingTurnSpans ?? []
        #expect(updatedSpans.map(\.speakerLabel) == [voiceB.id, voiceB.id, voiceA.id], "exactly one span's label flips")

        #expect(library.voice(for: voiceA.id)?.embeddingCount == countA, "learning never touches the wrong voice")
        #expect(library.voice(for: voiceB.id)?.embeddingCount == countB.map { $0 + 1 }, "the target voice gets exactly one more sample")
    }

    @Test func markAsMeClaimsTheWholeVoiceAndFlagsTheLibrary() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        // 5-dim vectors: unique among the suites' synthetic embeddings (3- and 17-dim), so no
        // parallel test's shared-library voice can clear the match threshold against them.
        let meEmbedding: [Float] = [1, 0, 0, 0, 0]
        let voiceMe = library.registerVoice(embedding: meEmbedding, clipSamples: nil, meetingID: UUID())
        let voiceOther = library.registerVoice(embedding: [0, 1, 0, 0, 0], clipSamples: nil, meetingID: UUID())
        let priorMeID = library.voices.first(where: \.isMe)?.id
        defer {
            // Undo the exclusive library flag before deleting the test voices.
            if let priorMeID { library.setIsMe(id: priorMeID, isMe: true) } else { library.setIsMe(id: voiceMe.id, isMe: false) }
            library.delete(id: voiceOther.id)
            library.delete(id: voiceMe.id)
        }

        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: voiceMe.id, start: 0, end: 16_000, text: "one"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 1, speakerID: voiceOther.id, start: 16_000, end: 32_000, text: "two"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: voiceMe.id, start: 32_000, end: 48_000, text: "three"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)

        await MeetingSpeakerCorrection.markAsMe(
            span: (transcription.meetingTurnSpans ?? [])[0], scope: scope, embed: { _ in meEmbedding })

        let updatedTurns = transcription.meetingTurns ?? []
        #expect(updatedTurns[0].isMe && updatedTurns[2].isMe, "EVERY turn of the voice flips to Me")
        #expect(!updatedTurns[1].isMe, "the other speaker's turn is untouched")
        #expect(updatedTurns.map(\.speakerID) == turns.map(\.speakerID), "claiming flips isMe, never the ids")
        #expect(library.voice(for: voiceMe.id)?.isMe == true, "the library voice is flagged isMe")
        #expect(library.voice(for: voiceOther.id)?.isMe == false)
        #expect(library.voice(for: voiceMe.id)?.embeddingCount == 2, "the span's clip still feeds the voice")
        #expect(library.voice(for: voiceOther.id)?.embeddingCount == 1)

        #expect(transcription.text.contains("[Me:] one") && transcription.text.contains("[Me:] three"))
        #expect(transcription.text.contains("[\(voiceOther.id):] two"))
        #expect((transcription.meetingTurnSpans ?? []).map(\.speakerLabel) == ["Me", voiceOther.id, "Me"])

        // A "Me" turn is never re-claimable - claiming again learns nothing.
        let claimedSpan = (transcription.meetingTurnSpans ?? [])[0]
        await MeetingSpeakerCorrection.markAsMe(span: claimedSpan, scope: scope, embed: { _ in meEmbedding })
        #expect(library.voice(for: voiceMe.id)?.embeddingCount == 2)
    }

    @Test func markAsMeFallsBackToPerTurnClaimWhenNoVoiceResolves() async throws {
        let context = try makeContext()
        let keepID = "spk-" + UUID().uuidString.prefix(6)
        let meID = "spk-" + UUID().uuidString.prefix(6)
        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: keepID, start: 0, end: 16_000, text: "one"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: meID, start: 16_000, end: 32_000, text: "two"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: keepID, start: 32_000, end: 48_000, text: "three"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(
            transcription: transcription, library: SpeakerLibraryStore.shared, modelContext: context)

        // No embedding resolvable (no clip audio worth learning from): the claim stays
        // display-level on exactly this turn - nothing registers, no library flag flips.
        await MeetingSpeakerCorrection.markAsMe(
            span: (transcription.meetingTurnSpans ?? [])[1], scope: scope, embed: { _ in nil })

        let updatedTurns = transcription.meetingTurns ?? []
        #expect(updatedTurns[1].isMe)
        #expect(!updatedTurns[0].isMe && !updatedTurns[2].isMe, "only the claimed turn flips")
        #expect(updatedTurns.map(\.speakerID) == turns.map(\.speakerID), "ids are untouched - a display-level claim")
        #expect(SpeakerLibraryStore.shared.voice(for: meID) == nil, "nothing was registered")

        let updatedSpans = transcription.meetingTurnSpans ?? []
        // The claimed turn renders "Me" - or the shared library's me voice's name, when one is
        // already named on this machine (the label mapping is a renderer concern).
        let meDisplay = MeetingSpeakerTranscriptRenderer.displayLabel(for: "Me", meName: SpeakerLibraryStore.shared.meVoice?.name)
        #expect(updatedSpans.map(\.speakerLabel) == [keepID, meDisplay, keepID])
        #expect(transcription.text.contains("[\(meDisplay):] two"))
        #expect(transcription.text.contains("[\(keepID):] one"))
    }

    // MARK: - Naming a "Me" paragraph renames the library's isMe voice

    @Test func nameVoiceRenamesTheMeVoiceFromAMeLabelParagraph() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let meVoice = library.registerVoice(embedding: [1, 0, 0, 0, 0, 0], clipSamples: nil, meetingID: UUID())
        let priorMeID = library.voices.first(where: \.isMe)?.id
        library.setIsMe(id: meVoice.id, isMe: true)
        let meName = "Mim-" + UUID().uuidString.prefix(6)
        defer {
            // Undo the exclusive library flag before deleting the test voice.
            if let priorMeID { library.setIsMe(id: priorMeID, isMe: true) } else { library.setIsMe(id: meVoice.id, isMe: false) }
            library.delete(id: meVoice.id)
        }

        let turns = [
            MeetingTurnRecord(isMe: true, diarizedSlot: nil, speakerID: meVoice.id, start: 0, end: 16_000, text: "mine"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: "spk-" + UUID().uuidString.prefix(6), start: 16_000, end: 32_000, text: "theirs"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)
        #expect((transcription.meetingTurnSpans ?? [])[0].speakerLabel == "Me")

        let error = await MeetingSpeakerCorrection.nameVoice(
            label: "Me", to: meName, span: (transcription.meetingTurnSpans ?? [])[0], scope: scope,
            embed: { _ in [1, 0, 0, 0, 0, 0] })

        #expect(error == nil)
        #expect(library.voice(for: meVoice.id)?.name == meName, "a Me paragraph names the library's isMe voice")
        #expect(library.voice(for: meVoice.id)?.isMe == true, "the isMe flag survives the rename")
        #expect(transcription.text.contains("[\(meName):] mine"), "the me paragraph re-renders under the name")
        #expect(library.voice(for: meVoice.id)?.embeddingCount == 2, "the span's clip feeds the me voice")
    }

    // MARK: - Stale/leftover spans must never silently no-op

    @Test func nameVoiceRegistersFromTheSpanSliceWhenTheTurnIsGone() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let sessionID = "spk-" + UUID().uuidString.prefix(6).lowercased()
        defer { library.delete(id: sessionID) }

        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: "spk-" + UUID().uuidString.prefix(6), start: 0, end: 32_000, text: "kept"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context, amplitude: 2_000)
        // A leftover session-id span whose turn no longer exists (a re-diarize replaced the turns
        // under the open note): its seconds range only addresses the audio FILE.
        let staleSpan = TurnSpan(startIndex: 0, endIndex: 5, startSeconds: 0.5, endSeconds: 2.0, speakerLabel: sessionID)!
        transcription.meetingTurnSpans = [staleSpan]
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)
        #expect(library.voice(for: sessionID) == nil)

        let error = await MeetingSpeakerCorrection.nameVoice(
            label: sessionID, to: "Slice-" + UUID().uuidString.prefix(6), span: staleSpan, scope: scope,
            embed: { _ in Self.fakeEmbedding })

        #expect(error == nil, "a stale span with audio must not no-op silently")
        let voice = library.voice(for: sessionID)
        #expect(voice != nil, "the voice registered under the span's own session id")
        #expect(voice?.name?.hasPrefix("Slice-") == true)
        #expect(voice?.embeddingCount == 1, "the span-slice clip is its first sample")
        #expect(voice?.sampleClipFileNames.isEmpty == false, "the slice was kept as a clip")
    }

    @Test func namingWithAnExistingVoiceNameMergesIntoIt() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let existing = library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID())
        let existingName = "Merge-" + UUID().uuidString.prefix(6)
        library.rename(id: existing.id, to: existingName)
        defer { library.delete(id: existing.id) }
        let sessionID = "spk-" + UUID().uuidString.prefix(6).lowercased()
        defer { library.delete(id: sessionID) }

        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: sessionID, start: 0, end: 16_000, text: "one"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: sessionID, start: 16_000, end: 32_000, text: "two"),
        ]
        let transcription = try makeTranscriptionWithAudio(turns: turns, context: context)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)

        let error = await MeetingSpeakerCorrection.nameVoice(
            label: sessionID, to: existingName, span: (transcription.meetingTurnSpans ?? [])[0], scope: scope,
            embed: { _ in [0, 0, 1] })

        #expect(error == nil)
        #expect(library.voices.filter { $0.name == existingName }.count == 1, "no second voice registered under the same name")
        #expect(library.voice(for: sessionID) == nil)
        #expect(library.voice(for: existing.id)?.embeddingCount == 2, "the clip fed the EXISTING voice")
        #expect((transcription.meetingTurns ?? []).allSatisfy { $0.speakerID == existing.id }, "this label's turns re-point to the existing voice")
        #expect(transcription.text.contains("[\(existingName):] one two"), "the transcript relabels onto the existing name")
    }

    @Test func nameVoiceSurfacesAnErrorWhenTheSpanHasNoAudio() async throws {
        let context = try makeContext()
        let library = SpeakerLibraryStore.shared
        let sessionID = "spk-" + UUID().uuidString.prefix(6).lowercased()
        defer { library.delete(id: sessionID) }

        let turns = [
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: sessionID, start: 0, end: 16_000, text: "hello"),
        ]
        let transcription = Transcription(
            text: "", duration: 1,
            audioFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).wav").absoluteString,
            isMeetingRecording: true)
        transcription.setMeetingTurns(turns) { library.name(for: $0) }
        context.insert(transcription)
        let scope = MeetingSpeakerCorrection.Scope(transcription: transcription, library: library, modelContext: context)

        let error = await MeetingSpeakerCorrection.nameVoice(
            label: sessionID, to: "Ghost", span: (transcription.meetingTurnSpans ?? [])[0], scope: scope, embed: { _ in nil })

        #expect(error != nil, "no turn clip, no span slice: the popover shows an error line instead of a silent no-op")
        #expect(library.voice(for: sessionID) == nil, "nothing is registered without audio")
        #expect(transcription.text.contains("[\(sessionID):]"), "the note is untouched")
    }
}
}
