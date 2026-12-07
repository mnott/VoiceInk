import Foundation
import Testing

@testable import VoiceInk

// MARK: - Rendering structured turns with speaker labels

struct MeetingSpeakerTranscriptRendererTests {
    private func turn(isMe: Bool, slot: Int? = nil, speakerID: String? = nil, text: String) -> MeetingTurnRecord {
        MeetingTurnRecord(isMe: isMe, diarizedSlot: slot, speakerID: speakerID, start: 0, end: 0, text: text)
    }

    @Test func meAndUnidentifiedOthersUseBracketLabels() {
        let text = MeetingSpeakerTranscriptRenderer.render(
            [turn(isMe: true, text: "hello"), turn(isMe: false, text: "hi back")], nameForSpeakerID: { _ in nil })
        #expect(text == "[Me:] hello\n\n[Others:] hi back")
    }

    @Test func namedMeVoiceRendersItsName() {
        let text = MeetingSpeakerTranscriptRenderer.render(
            [turn(isMe: true, text: "hello")], nameForSpeakerID: { _ in nil }, meName: "Alex")
        #expect(text == "[Alex:] hello", "the isMe voice's name replaces the generic Me label")
    }

    @Test func identifiedButUnnamedVoiceShowsItsSpkID() {
        let text = MeetingSpeakerTranscriptRenderer.render(
            [turn(isMe: false, slot: 0, speakerID: "spk-abcd", text: "hello")], nameForSpeakerID: { _ in nil })
        #expect(text == "[spk-abcd:] hello")
    }

    @Test func namedVoiceShowsItsName() {
        let text = MeetingSpeakerTranscriptRenderer.render(
            [turn(isMe: false, slot: 0, speakerID: "spk-abcd", text: "hello")],
            nameForSpeakerID: { $0 == "spk-abcd" ? "Anna" : nil })
        #expect(text == "[Anna:] hello")
    }

    @Test func consecutiveTurnsFromTheSameSpeakerIDMergeIntoOneParagraph() {
        let text = MeetingSpeakerTranscriptRenderer.render(
            [
                turn(isMe: false, slot: 0, speakerID: "spk-abcd", text: "one"),
                turn(isMe: false, slot: 0, speakerID: "spk-abcd", text: "two"),
            ], nameForSpeakerID: { _ in nil })
        #expect(text == "[spk-abcd:] one two")
    }

    @Test func namingAVoiceLaterChangesTheRenderedLabelWithoutTouchingStoredTurns() {
        // The core "naming updates every past transcript" property: the same turns render
        // differently purely because the name resolver now returns a name - nothing about the
        // turn itself changes.
        let turns = [turn(isMe: false, slot: 0, speakerID: "spk-abcd", text: "hello")]
        #expect(MeetingSpeakerTranscriptRenderer.render(turns, nameForSpeakerID: { _ in nil }) == "[spk-abcd:] hello")
        #expect(
            MeetingSpeakerTranscriptRenderer.render(turns, nameForSpeakerID: { $0 == "spk-abcd" ? "Anna" : nil })
                == "[Anna:] hello")
    }
}

// MARK: - Speaker id generation

struct SpeakerIDGenerationTests {
    @Test func generatedIDsHaveTheExpectedPrefixAndLength() {
        let id = SpeakerMatching.generateID(excluding: [])
        #expect(id.hasPrefix("spk-"))
        #expect(id.count == "spk-".count + 4)
    }

    @Test func generationAvoidsEveryExcludedID() {
        // Force collisions on every 4-hex-char id so it must fall through to a longer one.
        let allFourHex = Set((0..<0x10000).map { String(format: "spk-%04x", $0) })
        let id = SpeakerMatching.generateID(excluding: allFourHex)
        #expect(!allFourHex.contains(id))
        #expect(id.hasPrefix("spk-"))
    }

    @Test func repeatedGenerationExcludingItsOwnOutputNeverRepeats() {
        var seen = Set<String>()
        for _ in 0..<200 {
            let id = SpeakerMatching.generateID(excluding: seen)
            #expect(!seen.contains(id))
            seen.insert(id)
        }
    }
}

// MARK: - Rename commit gating

// Regression coverage for a live bug: a rename `TextField` bound to fire on every keystroke left
// a voice's name armed to be silently overwritten by whatever stray text (e.g. dictation typed at
// the cursor while the field kept focus after a previous Return) reached it next - "Guest" became
// "I" between two Meeting Capture sessions with no deliberate rename in between. The fix gates
// persistence behind an explicit commit point (Return / focus loss) and this pure comparison.
struct SpeakerRenameCommitGatingTests {
    @Test func unchangedDraftPersistsNothing() {
        #expect(SpeakerLibraryService.valueToPersist(draft: "Guest", currentName: "Guest") == nil)
    }

    @Test func draftMatchingNoPriorNamePersistsNothing() {
        #expect(SpeakerLibraryService.valueToPersist(draft: "", currentName: nil) == nil)
    }

    @Test func changedDraftPersistsTheNewValue() {
        #expect(SpeakerLibraryService.valueToPersist(draft: "Alice", currentName: "Guest") == "Alice")
    }

    @Test func firstNamePersistsFromNoPriorName() {
        #expect(SpeakerLibraryService.valueToPersist(draft: "Alice", currentName: nil) == "Alice")
    }
}

// MARK: - Matching / merging (pure, synthetic embeddings)

struct SpeakerMatchingTests {
    private func voice(id: String, embedding: [Float], count: Int = 1) -> SpeakerVoice {
        SpeakerVoice(
            id: id, name: nil, embedding: embedding, embeddingCount: count, sampleClipFileNames: [], firstHeard: .now,
            lastHeard: .now, meetingIDs: [])
    }

    @Test func identicalEmbeddingsHaveSimilarityOne() {
        let a: [Float] = [1, 0, 0]
        #expect(abs(SpeakerMatching.cosineSimilarity(a, a) - 1.0) < 0.0001)
    }

    @Test func orthogonalEmbeddingsHaveSimilarityZero() {
        #expect(SpeakerMatching.cosineSimilarity([1, 0], [0, 1]) == 0)
    }

    @Test func opositeEmbeddingsHaveSimilarityNegativeOne() {
        #expect(abs(SpeakerMatching.cosineSimilarity([1, 0], [-1, 0]) - (-1.0)) < 0.0001)
    }

    @Test func bestMatchFindsTheClosestVoiceAboveThreshold() {
        let voices = [voice(id: "spk-a", embedding: [1, 0, 0]), voice(id: "spk-b", embedding: [0, 1, 0])]
        let match = SpeakerMatching.bestMatch(for: [0.9, 0.1, 0], in: voices)
        #expect(match?.id == "spk-a")
    }

    @Test func belowThresholdReturnsNoMatch() {
        let voices = [voice(id: "spk-a", embedding: [1, 0, 0])]
        let match = SpeakerMatching.bestMatch(for: [0, 1, 0], in: voices)
        #expect(match == nil)
    }

    @Test func emptyLibraryNeverMatches() {
        #expect(SpeakerMatching.bestMatch(for: [1, 0, 0], in: []) == nil)
    }

    @Test func averagingWeightsByExistingSampleCount() {
        // 3 prior samples averaging to 0, one new sample of 4 -> (0*3 + 4) / 4 = 1.
        let averaged = SpeakerMatching.averaging(existing: [0], count: 3, new: [4])
        #expect(averaged == [1])
    }

    @Test func averagingWithNoPriorSamplesReturnsTheNewEmbeddingUnchanged() {
        #expect(SpeakerMatching.averaging(existing: [], count: 0, new: [5, 6]) == [5, 6])
    }

    @Test func mergeKeepsTargetIDAndUnionsMeetings() {
        var source = voice(id: "spk-source", embedding: [1, 0], count: 2)
        source.meetingIDs = [UUID()]
        var target = voice(id: "spk-target", embedding: [0, 1], count: 2)
        let sharedMeeting = UUID()
        target.meetingIDs = [sharedMeeting]
        source.meetingIDs.append(sharedMeeting)

        let merged = SpeakerMatching.merge(source: source, into: target)
        #expect(merged.id == "spk-target")
        #expect(merged.embeddingCount == 4)
        // Equal weight (2 samples each) average of [1,0] and [0,1] is [0.5, 0.5].
        #expect(merged.embedding == [0.5, 0.5])
        #expect(Set(merged.meetingIDs) == Set(source.meetingIDs + target.meetingIDs))
    }

    @Test func mergePrefersTargetsNameButFallsBackToSources() {
        var named = voice(id: "spk-a", embedding: [1, 0])
        named.name = "Anna"
        let unnamed = voice(id: "spk-b", embedding: [1, 0])

        #expect(SpeakerMatching.merge(source: unnamed, into: named).name == "Anna")
        #expect(SpeakerMatching.merge(source: named, into: unnamed).name == "Anna")
    }

    @Test func mergeKeepsTheIsMeFlagIfEitherSideHadIt() {
        var isMeVoice = voice(id: "spk-a", embedding: [1, 0])
        isMeVoice.isMe = true
        let plainVoice = voice(id: "spk-b", embedding: [0, 1])

        #expect(SpeakerMatching.merge(source: isMeVoice, into: plainVoice).isMe)
        #expect(SpeakerMatching.merge(source: plainVoice, into: isMeVoice).isMe)
    }

    @Test func playableClipFileNamesPutsEnrollmentClipsFirstThenDisjointLegacyPreviews() {
        var v = voice(id: "spk-a", embedding: [1, 0])
        v.enrollmentClips = [
            SpeakerVoice.EnrollmentClip(fileName: "e0.wav", sampleCount: 1, rms: 1, recordedAt: .now),
            SpeakerVoice.EnrollmentClip(fileName: "e1.wav", sampleCount: 1, rms: 1, recordedAt: .now),
        ]
        v.sampleClipFileNames = ["p0.wav", "e0.wav"]

        #expect(v.playableClipFileNames == ["e0.wav", "e1.wav", "p0.wav"])
    }

    @Test func playableClipFileNamesReturnsJustTheEnrollmentClipsWhenThereAreNoPreviews() {
        var v = voice(id: "spk-a", embedding: [1, 0])
        v.enrollmentClips = [SpeakerVoice.EnrollmentClip(fileName: "e0.wav", sampleCount: 1, rms: 1, recordedAt: .now)]

        #expect(v.playableClipFileNames == ["e0.wav"])
    }

    @Test func enrollmentSecondsSumsEnrollmentClipsOnlyExcludingLegacyPreviews() {
        var v = voice(id: "spk-a", embedding: [1, 0])
        v.enrollmentClips = [
            SpeakerVoice.EnrollmentClip(fileName: "e0.wav", sampleCount: 16_000, rms: 1, recordedAt: .now),
            SpeakerVoice.EnrollmentClip(fileName: "e1.wav", sampleCount: 8_000, rms: 1, recordedAt: .now),
        ]
        v.sampleClipFileNames = ["p0.wav"]

        #expect(v.enrollmentSeconds == 1.5)
    }

    @Test func voiceCreatedBeforeTheIsMeFieldExistedDecodesAsFalse() throws {
        // Mirrors a `speakers.json` written before `isMe` existed - the key is simply absent.
        let legacyJSON = """
            {
                "id": "spk-a", "embedding": [1, 0], "embeddingCount": 1, "sampleClipFileNames": [],
                "firstHeard": 0, "lastHeard": 0, "meetingIDs": []
            }
            """
        let decoded = try JSONDecoder().decode(SpeakerVoice.self, from: Data(legacyJSON.utf8))
        #expect(!decoded.isMe)
    }
}

// MARK: - Passive recognition must be label-only (see `SpeakerLibraryStore.recordEncounter`)

extension SharedSpeakerLibrarySuites {
/// A bare RECOGNITION of an already-known voice (offline "Identify Speakers", live capture
/// matching) must never learn into the curated library - only a deliberate path (corrections,
/// "Name Speaker", "Use As Sample", "Build Samples From This Transcript") does.
@MainActor
struct PassiveRecognitionIsLabelOnlyTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6).lowercased() }

    @Test func recordEncounterUpdatesOnlyLastHeardAndMeetingMembership() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let voice = library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)
        let firstMeeting = voice.meetingIDs
        let secondMeeting = UUID()

        library.recordEncounter(id: id, distance: 0.1, meetingID: secondMeeting)

        let updated = library.voice(for: id)
        #expect(updated?.embedding == [1, 0, 0], "no averaging into the fingerprint")
        #expect(updated?.embeddingCount == 1, "no growth from a passive match")
        #expect(updated?.enrollmentClips.isEmpty == true, "no clip filed")
        #expect(Set(updated?.meetingIDs ?? []) == Set(firstMeeting + [secondMeeting]), "encounter recorded")
        #expect((updated?.lastHeard ?? .distantPast) >= voice.lastHeard)
    }
}
}

// MARK: - Drift badge (see `SpeakerVoice.isDrifting`, `SpeakerLibraryStore.recordEncounter`/`clearDrift`)

extension SharedSpeakerLibrarySuites {
@MainActor
struct SpeakerDriftBadgeTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6).lowercased() }

    @Test func recordEncounterRingBufferCapsAtFiveMostRecentDistances() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)

        for i in 0..<7 {
            library.recordEncounter(id: id, distance: Float(i), meetingID: UUID())
        }

        #expect(library.voice(for: id)?.recentMatchDistances == [2, 3, 4, 5, 6], "only the last 5 are kept")
    }

    @Test func isDriftingIsFalseBelowThreeSamples() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)

        library.recordEncounter(id: id, distance: 0.9, meetingID: UUID())
        library.recordEncounter(id: id, distance: 0.9, meetingID: UUID())

        #expect(library.voice(for: id)?.isDrifting == false)
    }

    @Test func isDriftingIsTrueWhenTheMeanDistanceReachesTheDriftThreshold() {
        // 0.8 * SpeakerMatching.matchThreshold (0.55) == 0.44 - 0.5 sits safely above
        // the cutoff that would have registered a new voice instead.
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)

        for _ in 0..<3 { library.recordEncounter(id: id, distance: 0.5, meetingID: UUID()) }

        #expect(library.voice(for: id)?.isDrifting == true)
    }

    @Test func isDriftingIsFalseWhenComfortablyWithinTheThreshold() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)

        for _ in 0..<3 { library.recordEncounter(id: id, distance: 0.05, meetingID: UUID()) }

        #expect(library.voice(for: id)?.isDrifting == false)
    }

    @Test func reembedResetsTheDriftHistory() async {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(
            embedding: [Float](repeating: 0, count: 17), clipSamples: [Int16](repeating: 1_000, count: 32_000),
            meetingID: UUID(), preferredID: id)
        for _ in 0..<3 { library.recordEncounter(id: id, distance: 0.5, meetingID: UUID()) }
        #expect(library.voice(for: id)?.isDrifting == true)

        await library.reembed(id: id, embed: { samples in [Float](repeating: Float(samples.first ?? 0), count: 17) })

        #expect(library.voice(for: id)?.recentMatchDistances == nil, "rebuilding the fingerprint resets drift history")
    }

    @Test func clearDriftResetsTheDriftHistory() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)
        for _ in 0..<3 { library.recordEncounter(id: id, distance: 0.5, meetingID: UUID()) }
        #expect(library.voice(for: id)?.isDrifting == true)

        library.clearDrift(id: id)

        #expect(library.voice(for: id)?.recentMatchDistances == nil)
        #expect(library.voice(for: id)?.isDrifting == false)
    }
}
}

// MARK: - Per-clip removal (Settings -> Speakers sample audit, see `SpeakerLibraryStore.removeEnrollmentClip`)

extension SharedSpeakerLibrarySuites {
@MainActor
struct SpeakerClipRemovalTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6).lowercased() }

    /// A fake embedder: the vector is the clip's first sample's amplitude in every dimension, in
    /// 9 dims - unique among the suites' synthetic embeddings so no other voice can match it.
    private func fakeEmbed(_ samples: [Int16]) -> [Float]? {
        guard let first = samples.first else { return nil }
        return [Float](repeating: Float(first), count: 9)
    }

    @Test func removeEnrollmentClipRemovesEntryFileAndReembeds() async throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let voice = library.registerVoice(
            embedding: [Float](repeating: 0, count: 9), clipSamples: [Int16](repeating: 1_000, count: 32_000),
            meetingID: UUID(), preferredID: id)
        _ = library.enroll([Int16](repeating: 3_000, count: 32_000), voiceID: voice.id)
        let clips = library.voice(for: id)?.enrollmentClips ?? []
        #expect(clips.count == 2)
        let removedName = clips[0].fileName
        let keptName = clips[1].fileName

        await library.removeEnrollmentClip(fileName: removedName, voiceID: id, embed: { self.fakeEmbed($0) })

        let updated = library.voice(for: id)
        #expect(updated?.enrollmentClips.map(\.fileName) == [keptName])
        #expect(!(updated?.sampleClipFileNames.contains(removedName) ?? false))
        #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: removedName).path))
        #expect(updated?.embedding == [Float](repeating: 3_000, count: 9), "re-embedded from the surviving clip only")
        #expect(updated?.embeddingCount == 1)
    }

    @Test func removingAPreviewOnlyNameDropsItWithoutTouchingEnrollment() async throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let voice = library.registerVoice(
            embedding: [Float](repeating: 0, count: 9), clipSamples: [Int16](repeating: 1_000, count: 32_000),
            meetingID: UUID(), preferredID: id)
        let previewName = "\(id)-preview-only.wav"
        try MeetingAudioCapture.writeWAV([Int16](repeating: 500, count: 16_000), to: library.clipURL(for: previewName))
        var updated = library.voice(for: voice.id)!
        updated.sampleClipFileNames.append(previewName)
        library.registerImported(updated)
        let priorClips = library.voice(for: id)?.enrollmentClips ?? []

        await library.removeEnrollmentClip(fileName: previewName, voiceID: id, embed: { self.fakeEmbed($0) })

        let result = library.voice(for: id)
        #expect(!(result?.sampleClipFileNames.contains(previewName) ?? true))
        #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: previewName).path))
        #expect(result?.enrollmentClips.map(\.fileName) == priorClips.map(\.fileName), "enrollment untouched")
    }
}
}

// MARK: - "This is me" exclusivity (Settings -> Speakers toggle, see `SpeakerLibraryStore.setIsMe`)

extension SharedSpeakerLibrarySuites {
@MainActor
struct SpeakerIsMeExclusivityTests {
    @Test func flaggingOneVoiceClearsEveryOtherAndUnflaggingLeavesNone() {
        let library = SpeakerLibraryStore.shared
        let a = "spk-" + UUID().uuidString.prefix(6)
        let b = "spk-" + UUID().uuidString.prefix(6)
        let meetingID = UUID()
        let priorMeID = library.voices.first(where: \.isMe)?.id
        defer {
            if let priorMeID {
                library.setIsMe(id: priorMeID, isMe: true)
            } else if let me = library.voices.first(where: \.isMe) {
                library.setIsMe(id: me.id, isMe: false)
            }
            library.delete(id: a)
            library.delete(id: b)
        }

        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: meetingID, preferredID: a)
        library.registerVoice(embedding: [0, 1, 0], clipSamples: nil, meetingID: meetingID, preferredID: b)

        library.setIsMe(id: a, isMe: true)
        #expect(library.voice(for: a)?.isMe == true)
        #expect(library.voice(for: b)?.isMe == false)

        library.setIsMe(id: b, isMe: true)
        #expect(library.voice(for: a)?.isMe == false, "flagging b cleared a - only one me voice exists")
        #expect(library.voice(for: b)?.isMe == true)

        library.setIsMe(id: b, isMe: false)
        #expect(library.meVoice == nil, "unflagging leaves no me voice")
    }
}
}

// MARK: - One "me" display name everywhere (see `SpeakerLibraryStore.meDisplayName`)

extension SharedSpeakerLibrarySuites {
/// The user's own voice renders under ONE name everywhere: the stored note always used
/// `meVoice?.name` (`MeetingSpeakerTranscriptRenderer`), while the live paths hardcoded "Me".
/// All three live sites now receive `meDisplayName` from their engine call sites - these tests
/// prove the value those call sites hand over drives every live label.
@MainActor
struct MeDisplayNameTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6).lowercased() }

    /// Flags a fresh voice as "this is me" (optionally named) for the duration of `body`,
    /// restoring the prior me voice (or none) and deleting the voice afterwards.
    private func withMeVoice(named name: String?, body: () throws -> Void) rethrows {
        let id = uniqueID()
        let priorMeID = library.voices.first(where: \.isMe)?.id
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)
        library.setIsMe(id: id, isMe: true)
        library.rename(id: id, to: name)
        defer {
            if let priorMeID {
                library.setIsMe(id: priorMeID, isMe: true)
            } else {
                library.setIsMe(id: id, isMe: false)
            }
            library.delete(id: id)
        }
        try body()
    }

    /// Leaves the library with NO me voice for the duration of `body`, restoring whatever it had.
    private func withNoMeVoice(body: () throws -> Void) rethrows {
        let priorMeID = library.voices.first(where: \.isMe)?.id
        if let priorMeID { library.setIsMe(id: priorMeID, isMe: false) }
        defer { if let priorMeID { library.setIsMe(id: priorMeID, isMe: true) } }
        try body()
    }

    @Test func namedMeVoiceDrivesEveryLiveMeLabel() throws {
        try withMeVoice(named: "Alex") {
            let meName = library.meDisplayName
            let meID = library.meVoice?.id
            #expect(meName == "Alex")
            // In-person mic slot matched against the library (menu-bar label, live chunk text)
            #expect(
                MeetingMicSpeakerMapper.label(
                    libraryID: meID, isMeVoice: { $0 == meID }, fallback: "spk-0001", meName: meName)
                == "Alex")
            // Live tracker's .me label (menu-bar current speaker in call mode)
            #expect(MeetingLiveSpeakerState().label(for: .me, meName: meName) == "Alex")
            // The .me paragraph of a pasted meeting chunk
            #expect(
                MeetingTurnTranscriptRenderer.render(
                    [.init(speaker: .me, text: "hello")], meName: meName)
                == "[Alex:] hello")
        }
    }

    @Test func unnamedMeVoiceKeepsTheGenericMeEverywhere() throws {
        try withMeVoice(named: nil) {
            let meName = library.meDisplayName
            let meID = library.meVoice?.id
            #expect(meName == "Me")
            #expect(
                MeetingMicSpeakerMapper.label(
                    libraryID: meID, isMeVoice: { $0 == meID }, fallback: "spk-0001", meName: meName)
                == "Me")
            #expect(MeetingLiveSpeakerState().label(for: .me, meName: meName) == "Me")
            #expect(
                MeetingTurnTranscriptRenderer.render([.init(speaker: .me, text: "hi")], meName: meName)
                == "[Me:] hi")
        }
    }

    @Test func noMeVoiceAtAllFallsBackToMe() throws {
        try withNoMeVoice {
            #expect(library.meVoice == nil)
            #expect(library.meDisplayName == "Me")
        }
    }
}
}

// MARK: - Resolving a diarized slot's id (pure decision rule behind `assignSpeakers`)

struct ResolvedSpeakerIDTests {
    @Test func libraryMatchOverridesTheSessionIDWhenEmbeddingIsPresent() {
        let id = MeetingSpeakerIdentifier.resolvedSpeakerID(
            libraryMatchID: "spk-library", sessionID: "spk-session", freshID: "spk-fresh")
        #expect(id == "spk-library")
    }

    @Test func sessionIDIsReusedWhenThereIsNoLibraryMatch() {
        let id = MeetingSpeakerIdentifier.resolvedSpeakerID(libraryMatchID: nil, sessionID: "spk-session", freshID: "spk-fresh")
        #expect(id == "spk-session")
    }

    @Test func aFreshIDIsGeneratedOnlyWhenNeitherALibraryMatchNorASessionIDExists() {
        let id = MeetingSpeakerIdentifier.resolvedSpeakerID(libraryMatchID: nil, sessionID: nil, freshID: "spk-fresh")
        #expect(id == "spk-fresh")
    }
}

// MARK: - assignSpeakers never collapses a diarized slot to "Others", even without an embedder

extension SharedSpeakerLibrarySuites {
@MainActor
struct MeetingSpeakerIdentifierAssignmentTests {
    private func turn(diarizedSlot: Int, start: Int) -> MeetingTurnRecord {
        MeetingTurnRecord(isMe: false, diarizedSlot: diarizedSlot, speakerID: nil, start: start, end: start + 32_000, text: "hello")
    }
    private let systemChannel = [Int16](repeating: 100, count: 400_000)

    @Test func distinctDiarizedSlotsGetDistinctIDsWhenTheEmbedderReturnsNil() async {
        // Reproduces the bug: no speaker-embedding model downloaded -> `embed` always returns nil.
        // Every diarized slot must still end up with its own stable id, never a shared/nil one.
        let turns = [turn(diarizedSlot: 0, start: 0), turn(diarizedSlot: 1, start: 100_000), turn(diarizedSlot: 2, start: 200_000)]
        let result = await MeetingSpeakerIdentifier.assignSpeakers(
            to: turns, systemChannel: systemChannel, meetingID: UUID(), library: SpeakerLibraryStore.shared, embed: { _ in nil })

        let ids = result.map(\.speakerID)
        #expect(ids.allSatisfy { $0 != nil })
        #expect(Set(ids).count == 3)
    }

    @Test func liveSessionIDsAreReusedWhenTheEmbedderReturnsNil() async {
        // The note must show the same ids the live chunks of this session already showed for these
        // slots, not freshly generated ones.
        let turns = [turn(diarizedSlot: 0, start: 0), turn(diarizedSlot: 1, start: 100_000)]
        let result = await MeetingSpeakerIdentifier.assignSpeakers(
            to: turns, systemChannel: systemChannel, meetingID: UUID(), library: SpeakerLibraryStore.shared,
            sessionIDBySlot: [0: "spk-0000", 1: "spk-0001"], embed: { _ in nil })

        #expect(result.first { $0.diarizedSlot == 0 }?.speakerID == "spk-0000")
        #expect(result.first { $0.diarizedSlot == 1 }?.speakerID == "spk-0001")
    }

    /// A library match found during the offline identify pass must only label the turn - never
    /// grow the matched voice's fingerprint or enrollment clips (see
    /// `SpeakerLibraryStore.recordEncounter`).
    @MainActor
    @Test func aLibraryMatchRecordsAnEncounterWithoutLearning() async {
        let library = SpeakerLibraryStore.shared
        let id = "spk-" + UUID().uuidString.prefix(6).lowercased()
        defer { library.delete(id: id) }
        // 11 dims: unique among the suites' synthetic embeddings so nothing else can match it.
        let embedding = [Float](repeating: 1, count: 11)
        library.registerVoice(embedding: embedding, clipSamples: nil, meetingID: UUID(), preferredID: id)

        let meetingID = UUID()
        let turns = [turn(diarizedSlot: 0, start: 0)]
        let result = await MeetingSpeakerIdentifier.assignSpeakers(
            to: turns, systemChannel: systemChannel, meetingID: meetingID, library: library, embed: { _ in embedding })

        #expect(result.first?.speakerID == id, "the pre-registered voice matched")
        let updated = library.voice(for: id)
        #expect(updated?.embedding == embedding, "no averaging from a passive match")
        #expect(updated?.embeddingCount == 1, "no growth from a passive match")
        #expect(updated?.enrollmentClips.isEmpty == true, "no clip filed")
        #expect(updated?.meetingIDs.contains(meetingID) == true, "encounter recorded")
    }

    /// BIRTH: a voice registered during THIS pass keeps enriching (embedding + clip) when a later
    /// slot in the same pass matches it - the old learning call's job. A slot matching a voice from
    /// a PRIOR pass/meeting stays label-only, exactly like `aLibraryMatchRecordsAnEncounterWithoutLearning`.
    @Test func newbornVoiceEnrichesWithinThePassButAPreExistingMatchStaysLabelOnly() async {
        let library = SpeakerLibraryStore.shared
        // Unique dims among the suites' synthetic embeddings so nothing else can accidentally match.
        let newbornEmbedding = [Float](repeating: 1, count: 13)
        let existingEmbedding = [Float](repeating: 1, count: 15)
        let existingID = "spk-" + UUID().uuidString.prefix(6).lowercased()
        defer { library.delete(id: existingID) }
        library.registerVoice(embedding: existingEmbedding, clipSamples: nil, meetingID: UUID(), preferredID: existingID)

        // Slots 0/1 share one amplitude (the newborn, embedded/matched to itself); slot 2 sits over
        // a different amplitude region routed to the pre-existing voice's embedding.
        var channel = [Int16](repeating: 1_000, count: 400_000)
        for i in 200_000..<232_000 { channel[i] = 2_000 }
        let meetingID = UUID()
        let turns = [turn(diarizedSlot: 0, start: 0), turn(diarizedSlot: 1, start: 100_000), turn(diarizedSlot: 2, start: 200_000)]

        let result = await MeetingSpeakerIdentifier.assignSpeakers(
            to: turns, systemChannel: channel, meetingID: meetingID, library: library,
            embed: { samples in samples.first == 2_000 ? existingEmbedding : newbornEmbedding })

        let newbornID = result.first { $0.diarizedSlot == 0 }?.speakerID
        defer { if let newbornID { library.delete(id: newbornID) } }
        #expect(newbornID != nil && newbornID != existingID)
        #expect(result.first { $0.diarizedSlot == 1 }?.speakerID == newbornID, "both newborn slots resolve to the same voice")
        #expect(result.first { $0.diarizedSlot == 2 }?.speakerID == existingID, "the third slot matches the pre-existing voice")

        let newborn = library.voice(for: newbornID ?? "")
        #expect(newborn?.enrollmentClips.count == 2, "birth clip (slot 0) + enrichment from slot 1's match")
        #expect(newborn?.embeddingCount == 2, "the enrichment match also grew the fingerprint's sample count")

        let existing = library.voice(for: existingID)
        #expect(existing?.embedding == existingEmbedding, "no averaging from a passive match")
        #expect(existing?.embeddingCount == 1, "no growth from a passive match")
        #expect(existing?.enrollmentClips.isEmpty == true, "no clip filed")
        #expect(existing?.meetingIDs.contains(meetingID) == true, "encounter recorded")
    }
}
}

// MARK: - Migration safety: the new optional field decodes as nil for existing records

struct MeetingTurnsMigrationSafetyTests {
    @Test func aRecordCreatedBeforeThisFieldHasNoTurnsAndDefaultsToNilData() {
        // Mirrors the existing `isMeetingRecording` convention: a new stored `Optional` property
        // needs no migration, and every pre-existing record simply decodes with it `nil`.
        let transcription = Transcription(text: "hello", duration: 1)
        #expect(transcription.meetingTurnsData == nil)
        #expect(transcription.meetingTurns == nil)
    }

    @Test func settingMeetingTurnsRoundTripsThroughTheJSONBackedProperty() throws {
        let transcription = Transcription(text: "", duration: 1, isMeetingRecording: true)
        let turns = [
            MeetingTurnRecord(isMe: true, diarizedSlot: nil, speakerID: nil, start: 0, end: 100, text: "hi"),
            MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: "spk-abcd", start: 100, end: 200, text: "hello"),
        ]
        transcription.meetingTurns = turns
        #expect(transcription.meetingTurnsData != nil)
        #expect(transcription.meetingTurns == turns)
    }
}
