import Foundation
import Testing

@testable import VoiceInk

/// The enrollment budget and its eviction policy - pure, no file I/O.
struct SpeakerEnrollmentPolicyTests {
    private func clip(
        _ name: String, samples: Int, rms: Float = 1000, at interval: TimeInterval = 0
    ) -> SpeakerVoice.EnrollmentClip {
        SpeakerVoice.EnrollmentClip(fileName: name, sampleCount: samples, rms: rms, recordedAt: Date(timeIntervalSince1970: interval))
    }

    @Test func rmsOfConstantAmplitudeSamplesIsTheirAmplitude() {
        #expect(SpeakerEnrollment.rms([Int16](repeating: 100, count: 16)) == 100)
        #expect(SpeakerEnrollment.rms([]) == 0)
    }

    /// The intake floor: 1.5 s (24 000 samples @16 kHz) AND non-silent (rms > 200) - shorter
    /// interjections or near-silence are never filed as enrollment samples.
    @Test func theIntakeFloorRequiresLengthAndNonSilence() {
        // Exactly at the floor: loud and long enough - filed.
        #expect(SpeakerEnrollment.meetsIntakeFloor([Int16](repeating: 1_000, count: 24_000)))
        // One sample short of 1.5 s: not filed.
        #expect(!SpeakerEnrollment.meetsIntakeFloor([Int16](repeating: 1_000, count: 23_999)))
        // Full length but near-silence (rms 100 <= 200): not filed.
        #expect(!SpeakerEnrollment.meetsIntakeFloor([Int16](repeating: 100, count: 24_000)))
    }

    @Test func aClipOverAFullBudgetEvictsTheLowestScoredOne() {
        // A full budget of healthy clips + one tiny quiet latecomer... the tiny quiet one is
        // ALREADY there: the next healthy clip arrives and must evict exactly the weakest.
        var clips = (0..<SpeakerEnrollment.maxClips).map { clip("keep-\($0).wav", samples: 80_000, rms: 3000, at: Double($0) * 600) }
        clips.append(clip("weak.wav", samples: 5_000, rms: 50, at: 3_000))

        let (kept, evicted) = SpeakerEnrollment.enforceBudget(on: clips)

        #expect(kept.count == SpeakerEnrollment.maxClips)
        #expect(evicted.map(\.fileName) == ["weak.wav"], "the shortest, quietest clip goes first")
        #expect(!kept.contains { $0.fileName == "weak.wav" })
    }

    @Test func theOnlyClipIsNeverEvictedEvenOverBudget() {
        let lone = clip("only.wav", samples: SpeakerEnrollment.maxTotalSamples + 1)
        let (kept, evicted) = SpeakerEnrollment.enforceBudget(on: [lone])
        #expect(kept == [lone], "a voice with one sample keeps it - without it the embedding could never regenerate")
        #expect(evicted.isEmpty)
    }

    @Test func emptyInputStaysEmpty() {
        #expect(SpeakerEnrollment.enforceBudget(on: []).kept.isEmpty)
    }

    @Test func overTotalTimeBudgetEvictsUntilItFits() {
        // 40 x 20 s pseudo-clips: within the clip-count cap, but 800 s total > the 10-min budget.
        let clips = (0..<40).map { clip("t-\($0).wav", samples: 20 * 16_000, rms: 1000, at: Double($0) * 600) }
        let (kept, evicted) = SpeakerEnrollment.enforceBudget(on: clips)
        #expect(kept.reduce(0) { $0 + $1.sampleCount } <= SpeakerEnrollment.maxTotalSamples)
        #expect(!kept.isEmpty)
        #expect(evicted.count == clips.count - kept.count)
    }

    @Test func timeSpreadBreaksTiesTowardTheIsolatedClip() {
        // Same length, same loudness: of two eviction candidates, the one recorded right next to
        // its neighbour is worth less than the time-isolated one.
        let nearA = clip("near-a.wav", samples: 80_000, rms: 1000, at: 1_000)
        let nearB = clip("near-b.wav", samples: 80_000, rms: 1000, at: 1_001)
        let isolated = clip("isolated.wav", samples: 80_000, rms: 1000, at: 60_000)
        let others = (0..<3).map { clip("o-\($0).wav", samples: 80_000, rms: 3000, at: 10_000 + Double($0) * 60_000) }

        #expect(
            SpeakerEnrollment.keepScore(isolated, in: [nearA, nearB, isolated] + others)
                > SpeakerEnrollment.keepScore(nearA, in: [nearA, nearB, isolated] + others))
    }
}

extension SharedSpeakerLibrarySuites {
/// The store wiring: enrollment files land on disk, the budget evicts files, and the
/// re-enrollment pass regenerates embeddings from clips. Runs against
/// `SpeakerLibraryStore.shared` (private init) like every other library suite; voices use
/// per-run unique ids and are deleted again, and the embedding-model stamp is restored, so the
/// developer's real library survives.
@MainActor
struct SpeakerEnrollmentStoreTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6) }

    /// 1.5 s of constant-amplitude audio - exactly the intake floor, loud enough to pass it.
    private func samples(amplitude: Int16 = 4000, count: Int = 24_000) -> [Int16] {
        [Int16](repeating: amplitude, count: count)
    }

    @Test func recordMatchFilesClipsIntoTheEnrollmentBudgetAndEvicts() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID(), preferredID: id)

        // Fill the budget with matches. The next healthy clip then evicts, never accumulates.
        for i in 0..<(SpeakerEnrollment.maxClips - 1) {
            library.recordMatch(id: id, embedding: [1, 0, 0], clipSamples: samples(count: 24_000 + i), meetingID: UUID())
        }
        #expect(library.voice(for: id)?.enrollmentClips.count == SpeakerEnrollment.maxClips)

        library.recordMatch(id: id, embedding: [1, 0, 0], clipSamples: samples(count: 24_006), meetingID: UUID())
        let clips = library.voice(for: id)?.enrollmentClips ?? []
        #expect(clips.count == SpeakerEnrollment.maxClips, "the budget stays at max even as more clips arrive")
        #expect(FileManager.default.fileExists(atPath: library.clipURL(for: clips[0].fileName).path), "kept clips exist on disk")
    }

    /// The 0.25 s interjection (the live 8 044-byte wavs): no preview, no enrollment clip, no
    /// wav - nothing is filed, via either intake.
    @Test func subFloorClipsAreNotFiled() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let tiny = [Int16](repeating: 2_000, count: 4_000)

        library.registerVoice(embedding: [1, 0, 0], clipSamples: tiny, meetingID: UUID(), preferredID: id)
        let voice = library.voice(for: id)
        #expect(voice?.enrollmentClips.isEmpty == true, "registerVoice does not file the interjection")
        #expect(voice?.sampleClipFileNames.isEmpty == true, "no preview clip either")

        library.recordMatch(id: id, embedding: [1, 0, 0], clipSamples: tiny, meetingID: UUID())
        #expect(library.voice(for: id)?.enrollmentClips.isEmpty == true, "recordMatch does not file it")
    }

    /// Full 1.5 s but near-silence (rms 100 <= 200) is equally not filed; a clean clip at the
    /// floor is.
    @Test func silentClipsAtFullLengthAreNotFiledButCleanOnesAre() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)

        library.enroll([Int16](repeating: 100, count: 24_000), voiceID: id)
        #expect(library.voice(for: id)?.enrollmentClips.isEmpty == true, "near-silence is not filed even at full length")

        let kept = library.enroll(samples(amplitude: 2_000), voiceID: id)
        #expect(kept.count == 1, "a clean 1.5 s clip passes the floor")
        #expect(kept.first?.sampleCount == 24_000)
        #expect(FileManager.default.fileExists(atPath: library.clipURL(for: kept[0].fileName).path))
    }

    @Test func deletingAVoiceRemovesItsEnrollmentFiles() {
        let id = uniqueID()
        library.registerVoice(embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID(), preferredID: id)
        let fileName = library.voice(for: id)?.enrollmentClips.first?.fileName
        library.delete(id: id)
        if let fileName {
            #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: fileName).path))
        }
    }

    @Test func reEnrollmentReplacesTheEmbeddingWhenTheModelDiffers() async {
        let id = uniqueID()
        let priorModel = library.embeddingModel
        defer {
            library.setEmbeddingModel(priorModel)
            library.delete(id: id)
        }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID(), preferredID: id)
        library.recordMatch(id: id, embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID())
        library.setEmbeddingModel("wespeaker_v1-test")

        await library.reenrollEmbeddings(to: "wespeaker_v2-test", only: [id], embed: { _ in [7, 7, 7] })

        #expect(library.voice(for: id)?.embedding == [7, 7, 7], "the re-embed REPLACES the stale fingerprint")
        #expect(library.embeddingModel == "wespeaker_v2-test", "the pass stamps the new model")
    }

    @Test func sameModelReEnrollmentIsANoOp() async {
        let id = uniqueID()
        let priorModel = library.embeddingModel
        defer {
            library.setEmbeddingModel(priorModel)
            library.delete(id: id)
        }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID(), preferredID: id)
        library.setEmbeddingModel("wespeaker_v2-test")

        await library.reenrollEmbeddings(to: "wespeaker_v2-test", only: [id], embed: { _ in [9, 9, 9] })

        #expect(library.voice(for: id)?.embedding == [1, 0, 0], "matching stamp: the embedding is untouched")
    }

    @Test func aCliplessVoiceKeepsItsEmbeddingThroughAPass() async {
        let id = uniqueID()
        let priorModel = library.embeddingModel
        defer {
            library.setEmbeddingModel(priorModel)
            library.delete(id: id)
        }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)
        library.setEmbeddingModel("wespeaker_v1-test")

        await library.reenrollEmbeddings(to: "wespeaker_v2-test", only: [id], embed: { _ in [5, 5, 5] })

        #expect(library.voice(for: id)?.embedding == [1, 0, 0], "no clips, no regeneration - but no crash either")
    }

    @Test func aFailedEmbedDoesNotStampTheModel() async {
        let id = uniqueID()
        let priorModel = library.embeddingModel
        defer {
            library.setEmbeddingModel(priorModel)
            library.delete(id: id)
        }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID(), preferredID: id)
        library.setEmbeddingModel("wespeaker_v1-test")

        await library.reenrollEmbeddings(to: "wespeaker_v2-test", only: [id], embed: { _ in nil })

        #expect(library.embeddingModel == "wespeaker_v1-test", "an unusable pass leaves the stamp for the next retry")
        #expect(library.voice(for: id)?.embedding == [1, 0, 0])
    }

    @Test func needsReEnrollmentMirrorsTheStampRules() {
        let priorModel = library.embeddingModel
        defer { library.setEmbeddingModel(priorModel) }

        library.setEmbeddingModel(nil)
        #expect(!library.needsReenrollment(to: "m"), "a pre-stamp library never triggers a pass")
        library.setEmbeddingModel("m")
        #expect(!library.needsReenrollment(to: "m"))
        #expect(library.needsReenrollment(to: "n"))
    }

    /// The migration for voices enrolled before the clip store existed: preview .wavs on disk,
    /// `enrollmentClips` empty - adoption files them into the enrollment budget (by reference,
    /// the files are still the previews), and a second pass changes nothing.
    @Test func legacyPreviewClipsAreAdoptedIntoTheEnrollmentBudget() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let clipsDir = SpeakerLibraryStore.clipsDirectory
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 32_000), to: clipsDir.appendingPathComponent("\(id)-0.wav"))
        try MeetingAudioCapture.writeWAV([Int16](repeating: 1_000, count: 40_000), to: clipsDir.appendingPathComponent("\(id)-1.wav"))
        library.registerImported(
            SpeakerVoice(
                id: id, name: "Legacy", embedding: [1, 0, 0], embeddingCount: 1,
                sampleClipFileNames: ["\(id)-0.wav", "\(id)-1.wav"],
                firstHeard: Date(timeIntervalSince1970: 100), lastHeard: Date(timeIntervalSince1970: 200),
                meetingIDs: []))
        #expect(library.voice(for: id)?.enrollmentClips.isEmpty == true, "the legacy shape to migrate")

        library.adoptLegacyPreviewClips()

        let voice = library.voice(for: id)
        #expect(voice?.enrollmentClips.map(\.fileName) == ["\(id)-0.wav", "\(id)-1.wav"])
        #expect(voice?.enrollmentClips.first?.sampleCount == 32_000, "metadata computed from the wav")
        #expect(voice?.enrollmentClips.first.map { abs($0.rms - 2_000) < 1 } == true)
        #expect(voice?.sampleClipFileNames == ["\(id)-0.wav", "\(id)-1.wav"], "the previews keep their files")
        for clip in voice?.enrollmentClips ?? [] {
            #expect(FileManager.default.fileExists(atPath: clipsDir.appendingPathComponent(clip.fileName).path))
        }

        let snapshot = voice?.enrollmentClips
        library.adoptLegacyPreviewClips()
        #expect(library.voice(for: id)?.enrollmentClips == snapshot, "a second pass is a no-op")
    }

    /// Sub-floor preview clips are never adopted into the enrollment budget - the wavs stay as
    /// previews, they just don't become enrollment samples.
    @Test func subFloorPreviewClipsAreNotAdopted() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let clipsDir = SpeakerLibraryStore.clipsDirectory
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: clipsDir.appendingPathComponent("\(id)-0.wav"))
        library.registerImported(
            SpeakerVoice(
                id: id, name: "Legacy", embedding: [1, 0, 0], embeddingCount: 1,
                sampleClipFileNames: ["\(id)-0.wav"],
                firstHeard: Date(timeIntervalSince1970: 100), lastHeard: Date(timeIntervalSince1970: 200),
                meetingIDs: []))

        library.adoptLegacyPreviewClips()

        let voice = library.voice(for: id)
        #expect(voice?.enrollmentClips.isEmpty == true, "the 0.25 s preview is not filed")
        #expect(voice?.sampleClipFileNames == ["\(id)-0.wav"], "it stays a playable preview")
    }

    /// The one-time purge: a 0.25 s clip on disk (the live 8 044-byte wavs) is dropped on load -
    /// wav deleted, metadata removed - while the voice and its healthy clip and embedding stay.
    @Test func undersizedEnrollmentClipsArePurgedAndTheVoiceKept() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: samples(), meetingID: UUID(), preferredID: id)
        guard var voice = library.voice(for: id), let healthy = voice.enrollmentClips.first else {
            fatalError("voice with one floor-passing clip just registered")
        }
        let tinyName = "\(id)-e9.wav"
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: library.clipURL(for: tinyName))
        voice.enrollmentClips.append(
            SpeakerVoice.EnrollmentClip(fileName: tinyName, sampleCount: 4_000, rms: 2_000, recordedAt: .now))
        library.registerImported(voice)

        library.purgeUndersizedEnrollmentClips()

        let purged = library.voice(for: id)
        #expect(purged?.enrollmentClips.map(\.fileName) == [healthy.fileName], "only the undersized clip is dropped")
        #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: tinyName).path), "its wav is deleted")
        #expect(purged?.embedding == [1, 0, 0], "the voice and its embedding are kept")

        library.purgeUndersizedEnrollmentClips()
        #expect(library.voice(for: id)?.enrollmentClips.map(\.fileName) == [healthy.fileName], "a second pass is a no-op")
    }

    /// A voice whose every clip is undersized ends up clipless but is never deleted.
    @Test func aVoiceWhoseOnlyClipIsUndersizedStaysKeptButClipless() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let tinyName = "\(id)-e0.wav"
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: library.clipURL(for: tinyName))
        library.registerImported(
            SpeakerVoice(
                id: id, name: "Tiny", embedding: [1, 0, 0], embeddingCount: 1, sampleClipFileNames: [],
                firstHeard: .now, lastHeard: .now, meetingIDs: [],
                enrollmentClips: [
                    SpeakerVoice.EnrollmentClip(fileName: tinyName, sampleCount: 4_000, rms: 2_000, recordedAt: .now)
                ]))

        library.purgeUndersizedEnrollmentClips()

        let purged = library.voice(for: id)
        #expect(purged != nil, "the voice is kept")
        #expect(purged?.enrollmentClips.isEmpty == true)
        #expect(purged?.embedding == [1, 0, 0], "its stale embedding survives")
        #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: tinyName).path))
    }

    /// The husk purge: a NAMELESS, not-me voice whose clip set the undersized-clip purge emptied
    /// and whose embeddingCount never grew past 1 is deleted on load - preview .wav included.
    @Test func aHuskVoiceIsDeletedWithItsLeftoverPreviewFiles() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let clipsDir = SpeakerLibraryStore.clipsDirectory
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        let tinyName = "\(id)-e0.wav"
        let previewName = "\(id)-p0.wav"
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: library.clipURL(for: tinyName))
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: library.clipURL(for: previewName))
        library.registerImported(
            SpeakerVoice(
                id: id, name: nil, embedding: [1, 0, 0], embeddingCount: 1,
                sampleClipFileNames: [previewName], firstHeard: .now, lastHeard: .now, meetingIDs: [],
                enrollmentClips: [
                    SpeakerVoice.EnrollmentClip(fileName: tinyName, sampleCount: 4_000, rms: 2_000, recordedAt: .now)
                ]))

        library.purgeUndersizedEnrollmentClips()
        let before = library.voices.count
        library.purgeHuskVoices()

        #expect(library.voice(for: id) == nil, "the husk is gone")
        #expect(library.voices.count == before - 1)
        #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: previewName).path), "its preview wav is deleted too")
        #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: tinyName).path))

        library.purgeHuskVoices()
        #expect(library.voice(for: id) == nil, "a second pass is a no-op")
    }

    /// The same clip state with a NAME attached: the voice stays.
    @Test func aNamedVoiceInTheHuskStateIsKept() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let tinyName = "\(id)-e0.wav"
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: library.clipURL(for: tinyName))
        library.registerImported(
            SpeakerVoice(
                id: id, name: "Tiny", embedding: [1, 0, 0], embeddingCount: 1, sampleClipFileNames: [],
                firstHeard: .now, lastHeard: .now, meetingIDs: [],
                enrollmentClips: [
                    SpeakerVoice.EnrollmentClip(fileName: tinyName, sampleCount: 4_000, rms: 2_000, recordedAt: .now)
                ]))

        library.purgeUndersizedEnrollmentClips()
        library.purgeHuskVoices()

        #expect(library.voice(for: id)?.enrollmentClips.isEmpty == true, "precondition: the purge left it clipless")
        #expect(library.voice(for: id) != nil, "the name keeps the voice")
    }

    /// The "me" flag alone keeps a nameless, clipless, single-embedding voice.
    @Test func anIsMeVoiceInTheHuskStateIsKept() {
        let id = uniqueID()
        let priorMe = library.meVoice?.id
        defer {
            library.delete(id: id)
            if let priorMe { library.setIsMe(id: priorMe, isMe: true) }
        }
        library.registerImported(
            SpeakerVoice(
                id: id, name: nil, embedding: [1, 0, 0], embeddingCount: 1, sampleClipFileNames: [],
                firstHeard: .now, lastHeard: .now, meetingIDs: [], isMe: true))

        library.purgeHuskVoices()

        #expect(library.voice(for: id) != nil, "isMe keeps the voice")
    }

    /// A voice whose embedding was confirmed twice (embeddingCount >= 2) is kept even though it
    /// has no clips and no name - it matched across meetings, so it earns its slot.
    @Test func aTwiceMatchedCliplessVoiceIsKept() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerImported(
            SpeakerVoice(
                id: id, name: nil, embedding: [1, 0, 0], embeddingCount: 2, sampleClipFileNames: [],
                firstHeard: .now, lastHeard: .now, meetingIDs: []))

        library.purgeHuskVoices()

        #expect(library.voice(for: id) != nil, "a second embedding keeps the voice")
    }

    /// The bulk delete: every nameless, not-me voice goes with its wavs; named voices and the
    /// flagged "me" voice stay even when unnamed.
    @Test func deleteUnnamedDeletesOnlyNamelessNonMeVoicesAndTheirFiles() throws {
        let guarded = guardRealUnnamedVoices()
        let unnamed = [uniqueID(), uniqueID()]
        let named = uniqueID()
        let me = uniqueID()
        let priorMe = library.meVoice?.id
        let guardedMe = priorMe.flatMap { library.voice(for: $0)?.name == nil ? $0 : nil }
        if let guardedMe { library.rename(id: guardedMe, to: "spk-guard-\(UUID().uuidString.prefix(6))") }
        defer {
            for id in unnamed + [named, me] { library.delete(id: id) }
            for id in guarded + [guardedMe].compactMap { $0 } { library.rename(id: id, to: nil) }
            if let priorMe { library.setIsMe(id: priorMe, isMe: true) }
        }
        // Two unnamed husk survivors (clips keep them alive), one named voice, one unnamed "me".
        var files: [String: [String]] = [:]
        let fixtures: [(String, String?, Bool)] = [
            (unnamed[0], nil, false), (unnamed[1], nil, false), (named, "Nina", false), (me, nil, true)
        ]
        for (id, name, isMe) in fixtures {
            let preview = "\(id)-p0.wav", enrollment = "\(id)-e0.wav"
            try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 4_000), to: library.clipURL(for: preview))
            try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 32_000), to: library.clipURL(for: enrollment))
            library.registerImported(
                SpeakerVoice(
                    id: id, name: name, embedding: [1, 0, 0], embeddingCount: 1,
                    sampleClipFileNames: [preview], firstHeard: .now, lastHeard: .now, meetingIDs: [], isMe: isMe,
                    enrollmentClips: [
                        SpeakerVoice.EnrollmentClip(fileName: enrollment, sampleCount: 32_000, rms: 2_000, recordedAt: .now)
                    ]))
            files[id] = [preview, enrollment]
        }

        library.deleteUnnamed()

        for id in unnamed {
            #expect(library.voice(for: id) == nil, "the unnamed voice is deleted")
            for fileName in files[id] ?? [] {
                #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: fileName).path), "its wavs are gone")
            }
        }
        #expect(library.voice(for: named)?.name == "Nina", "the named voice is kept")
        #expect(library.voice(for: me) != nil, "the me flag protects an unnamed voice")
        for id in [named, me] {
            for fileName in files[id] ?? [] {
                #expect(FileManager.default.fileExists(atPath: library.clipURL(for: fileName).path), "kept voices keep their wavs")
            }
        }
    }

    /// Zero candidates (everything named or flagged "me"): a no-op.
    @Test func deleteUnnamedWithNoCandidatesIsANoOp() {
        let guarded = guardRealUnnamedVoices()
        let named = uniqueID()
        let me = uniqueID()
        let priorMe = library.meVoice?.id
        let guardedMe = priorMe.flatMap { library.voice(for: $0)?.name == nil ? $0 : nil }
        if let guardedMe { library.rename(id: guardedMe, to: "spk-guard-\(UUID().uuidString.prefix(6))") }
        defer {
            library.delete(id: named)
            library.delete(id: me)
            for id in guarded + [guardedMe].compactMap({ $0 }) { library.rename(id: id, to: nil) }
            if let priorMe { library.setIsMe(id: priorMe, isMe: true) }
        }
        library.registerImported(
            SpeakerVoice(
                id: named, name: "Nina", embedding: [1, 0, 0], embeddingCount: 1, sampleClipFileNames: [],
                firstHeard: .now, lastHeard: .now, meetingIDs: []))
        library.registerImported(
            SpeakerVoice(
                id: me, name: nil, embedding: [1, 0, 0], embeddingCount: 1, sampleClipFileNames: [],
                firstHeard: .now, lastHeard: .now, meetingIDs: [], isMe: true))
        let count = library.voices.count

        let deleted = library.deleteUnnamed()

        #expect(deleted.isEmpty, "nothing qualified for the bulk delete")
        #expect(library.voices.count == count)
        #expect(library.voice(for: named) != nil && library.voice(for: me) != nil)
    }

    /// The suites share `SpeakerLibraryStore.shared` with the developer's real library, and the
    /// bulk delete would otherwise consume its real unnamed voices. Renaming is non-destructive
    /// (no wav is touched), so every pre-existing nameless, not-me voice gets a guard name for
    /// the test's duration; the caller restores the nil names afterwards.
    private func guardRealUnnamedVoices() -> [String] {
        let guarded = library.voices.filter { $0.name == nil && !$0.isMe }.map(\.id)
        for id in guarded { library.rename(id: id, to: "spk-guard-\(UUID().uuidString.prefix(6))") }
        return guarded
    }
}
}

extension SharedSpeakerLibrarySuites {
/// The speaker-library file format (`SpeakerLibraryFile`) and its own backup: a single
/// timestamped zip archive (`library.json` + `clips/*.wav`, via /usr/bin/zip and
/// /usr/bin/unzip), with the legacy JSON + sidecar clips folder still accepted on import -
/// merging into the store like the settings-backup path always did.
@MainActor
struct SpeakerLibraryBackupTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6) }

    private func file(voices: [SpeakerLibraryBackup.Voice], model: String?) -> SpeakerLibraryBackup.File {
        SpeakerLibraryBackup.File(format: SpeakerLibraryBackup.formatID, version: 1, embeddingModel: model, voices: voices)
    }

    private func backupVoice(id: String, name: String?, clips: [String] = []) -> SpeakerLibraryBackup.Voice {
        SpeakerLibraryBackup.Voice(
            id: id, name: name, isMe: false, embedding: [0.5, 0.5], embeddingCount: 2,
            firstHeard: Date(timeIntervalSince1970: 1_000), lastHeard: Date(timeIntervalSince1970: 2_000),
            enrollmentClipFileNames: clips)
    }

    @Test func fileRoundTripsThroughJSON() throws {
        let exported = file(
            voices: [backupVoice(id: "spk-aaaa", name: "Anna", clips: ["spk-aaaa-e0.wav"])], model: "wespeaker_v2")
        let decoded = try JSONDecoder().decode(SpeakerLibraryBackup.File.self, from: JSONEncoder().encode(exported))

        #expect(decoded.format == SpeakerLibraryBackup.formatID)
        #expect(decoded.embeddingModel == "wespeaker_v2")
        #expect(decoded.voices[0].enrollmentClipFileNames == ["spk-aaaa-e0.wav"])
        #expect(decoded.voices[0].name == "Anna")
    }

    @Test func clipsDirectoryResolvesTheSiblingFolder() {
        let json = URL(fileURLWithPath: "/tmp/x/VoiceInk_Speaker_Library.voices.json")
        #expect(SpeakerLibraryBackup.clipsDirectory(forJSON: json).lastPathComponent == "VoiceInk_Speaker_Library.clips")

        let renamed = URL(fileURLWithPath: "/tmp/x/renamed.json")
        #expect(SpeakerLibraryBackup.clipsDirectory(forJSON: renamed).lastPathComponent == "renamed.clips")
    }

    @Test func importRegistersNewVoicesWithTheirClipsAndCopiesTheAudio() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }

        // A real clip in a temp sidecar folder; the second name deliberately dangles.
        let clipsDir = FileManager.default.temporaryDirectory.appendingPathComponent("clips-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        try MeetingAudioCapture.writeWAV(
            [Int16](repeating: 2_000, count: 4_000), to: clipsDir.appendingPathComponent("\(id)-e0.wav"))

        let result = mergeIntoLibrary(file: file(voices: [backupVoice(id: id, name: "Anna", clips: ["\(id)-e0.wav", "missing.wav"])], model: nil), clipsDir: clipsDir)

        let voice = library.voice(for: id)
        #expect(voice?.name == "Anna")
        #expect(voice?.embeddingCount == 2)
        #expect(voice?.enrollmentClips.map(\.fileName) == ["\(id)-e0.wav"], "the dangling clip name is skipped, not crashed on")
        #expect(voice?.enrollmentClips.first?.sampleCount == 4_000, "metadata computed from the copied audio")
        #expect(result.voices == 1 && result.clips == 1)
        #expect(FileManager.default.fileExists(atPath: library.clipURL(for: "\(id)-e0.wav").path))
    }

    @Test func importOfAnExistingIDAdoptsOnlyTheMissingName() {
        let id = uniqueID()
        defer { library.delete(id: id) }
        library.registerVoice(embedding: [1, 0, 0], clipSamples: nil, meetingID: UUID(), preferredID: id)
        let before = library.voice(for: id)

        let result = mergeIntoLibrary(file: file(voices: [backupVoice(id: id, name: "Anna", clips: ["whatever.wav"])], model: nil), clipsDir: nil)

        let after = library.voice(for: id)
        #expect(after?.name == "Anna", "a missing name is adopted")
        #expect(after?.embedding == before?.embedding, "the local embedding is NEVER overwritten")
        #expect(after?.enrollmentClips.isEmpty == true, "local clips stay local")
        #expect(result.voices == 0 && result.clips == 0)
    }

    @Test func aLibrarySavedBeforeEnrollmentExistedDecodesBare() throws {
        // Legacy speakers.json: a bare array, no stamp.
        let legacyJSON = """
            [{"id": "spk-a", "embedding": [1, 0], "embeddingCount": 1, "sampleClipFileNames": [], "firstHeard": 0, "lastHeard": 0, "meetingIDs": []}]
            """
        let decoded = try JSONDecoder().decode(SpeakerLibraryFile.self, from: Data(legacyJSON.utf8))
        #expect(decoded.embeddingModel == nil)
        #expect(decoded.voices.count == 1)
        #expect(decoded.voices[0].enrollmentClips.isEmpty)
    }

    @Test func stampedFileRoundTripsAndDefaultsMissingEnrollment() throws {
        let stamped = SpeakerLibraryFile(
            embeddingModel: "wespeaker_v2",
            voices: [
                SpeakerVoice(
                    id: "spk-b", name: nil, embedding: [1], embeddingCount: 1, sampleClipFileNames: [],
                    firstHeard: .now, lastHeard: .now, meetingIDs: [])
            ])
        let data = try JSONEncoder().encode(stamped)
        let decoded = try JSONDecoder().decode(SpeakerLibraryFile.self, from: data)
        #expect(decoded.embeddingModel == "wespeaker_v2")
        #expect(decoded.voices[0].enrollmentClips.isEmpty, "a voice without enrollment clips decodes empty, not failing")
    }

    @Test func theSuggestedArchiveNameCarriesTheTimestamp() {
        let name = SpeakerLibraryBackup.suggestedArchiveName(now: Date(timeIntervalSince1970: 1_790_000_000))
        #expect(name.hasPrefix("VoiceInk-SpeakerLibrary-") && name.hasSuffix(".zip"))
        // "YYYY-MM-dd_HH-mm" in the machine's local time - only the shape is portable.
        let stamp = name.dropFirst("VoiceInk-SpeakerLibrary-".count).dropLast(".zip".count)
        #expect(stamp.count == 16)
        #expect(stamp.components(separatedBy: CharacterSet.decimalDigits.inverted).count == 5, "yyyy-MM-dd_HH-mm")
    }

    /// Registers a real voice with one floor-passing clip and returns its export shape - the
    /// fixture the archive tests build on.
    private func registerVoiceWithClip(id: String) -> SpeakerLibraryBackup.File {
        library.registerVoice(
            embedding: [1, 0, 0], clipSamples: [Int16](repeating: 2_000, count: 32_000), meetingID: UUID(),
            preferredID: id)
        guard let voice = library.voice(for: id) else { fatalError("voice just registered") }
        return SpeakerLibraryBackup.File(
            format: SpeakerLibraryBackup.formatID, version: SpeakerLibraryBackup.version,
            embeddingModel: library.embeddingModel, voices: [SpeakerLibraryBackup.Voice(voice: voice)])
    }

    /// The tool decision is made by EXECUTING the binary, not by statting it: present tools
    /// answer, absent ones and exiting-nonzero ones don't - the check that once mis-read
    /// /usr/bin/zip as unavailable in the app context.
    @Test func toolAvailabilityIsDecidedByExecutingIt() {
        #expect(SpeakerLibraryBackup.toolAvailable("/usr/bin/zip"))
        #expect(SpeakerLibraryBackup.toolAvailable("/usr/bin/unzip"))
        #expect(!SpeakerLibraryBackup.toolAvailable("/usr/bin/this-does-not-exist"))
        #expect(!SpeakerLibraryBackup.toolAvailable("/usr/bin/false"), "present but failing to run: unusable")
    }

    /// The view-facing export (the function behind `exportLibrary`'s save panel) produces ONE
    /// zip - never the legacy pair - carrying library.json and the enrollment audio, as
    /// /usr/bin/unzip -l would show a human.
    @Test func exportThroughTheViewFacingFunctionProducesASingleZip() throws {
        let id = uniqueID()
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceink-view-\(UUID().uuidString).zip")
        defer {
            library.delete(id: id)
            try? FileManager.default.removeItem(at: destination)
        }
        registerVoiceWithClip(id: id)

        let (clips, zipped) = try SpeakerLibraryBackup.exportPayload(library, to: destination)

        #expect(zipped, "the app-context availability probe must find a working /usr/bin/zip")
        #expect(clips >= 1)
        #expect(FileManager.default.fileExists(atPath: destination.path))
        let stem = destination.deletingPathExtension().appendingPathExtension("voices.json")
        #expect(!FileManager.default.fileExists(atPath: stem.path), "no legacy json beside the zip")
        #expect(
            !FileManager.default.fileExists(
                atPath: destination.deletingPathExtension().appendingPathExtension("clips").path),
            "no legacy clips folder beside the zip")

        // The acceptance proof, exactly as a human would check it: unzip -l.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-l", destination.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let listing = String(data: output, encoding: .utf8) ?? ""
        #expect(listing.contains("library.json"))
        #expect(
            listing.split(separator: "\n").contains { $0.contains(".wav") && $0.contains("clips/") },
            "the archive carries the enrollment audio, not just the json")
    }

    @Test func importOfTheArchiveRestoresVoicesAndClips() throws {
        let id = uniqueID()
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceink-test-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: destination) }
        let file = registerVoiceWithClip(id: id)
        let original = library.voice(for: id)
        _ = try SpeakerLibraryBackup.writeArchive(
            to: destination, file: file, clipsSource: SpeakerLibraryStore.clipsDirectory)
        library.delete(id: id)  // round-trip: delete the local voice, then restore it from the zip

        let (payload, clipsDir, extracted) = try SpeakerLibraryBackup.readPayload(at: destination)
        defer { if let extracted { try? FileManager.default.removeItem(at: extracted) } }
        let result = mergeIntoLibrary(file: payload, clipsDir: clipsDir)

        let restored = library.voice(for: id)
        #expect(result.voices == 1 && result.clips == 1)
        #expect(restored?.embedding == original?.embedding, "embeddings travel through the archive untouched")
        #expect(restored?.enrollmentClips.map(\.fileName) == original?.enrollmentClips.map(\.fileName))
        #expect(restored?.enrollmentClips.first?.sampleCount == original?.enrollmentClips.first?.sampleCount)
        if let fileName = original?.enrollmentClips.first?.fileName {
            #expect(FileManager.default.fileExists(atPath: library.clipURL(for: fileName).path))
        }
    }

    @Test func importReadsTheLegacyJSONPairToo() throws {
        let id = uniqueID()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceink-legacy-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            library.delete(id: id)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let jsonURL = dir.appendingPathComponent("VoiceInk_Speaker_Library.voices.json")
        try JSONEncoder().encode(file(voices: [backupVoice(id: id, name: "Anna", clips: ["\(id)-e0.wav"])], model: nil))
            .write(to: jsonURL)
        let clipsDir = SpeakerLibraryBackup.clipsDirectory(forJSON: jsonURL)
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        try MeetingAudioCapture.writeWAV(
            [Int16](repeating: 2_000, count: 4_000), to: clipsDir.appendingPathComponent("\(id)-e0.wav"))

        let (payload, clips, extracted) = try SpeakerLibraryBackup.readPayload(at: jsonURL)

        #expect(extracted == nil, "the legacy shape needs no extraction")
        #expect(payload.voices.map(\.id) == [id])
        let result = mergeIntoLibrary(file: payload, clipsDir: clips)
        #expect(result.voices == 1 && result.clips == 1)
        #expect(library.voice(for: id)?.enrollmentClips.first?.sampleCount == 4_000)
    }

    /// `SpeakerLibraryBackup.merge` against the shared store - one call site for the tests above.
    private func mergeIntoLibrary(file: SpeakerLibraryBackup.File, clipsDir: URL?) -> (
        voices: Int, clips: Int
    ) {
        SpeakerLibraryBackup.merge(file: file, clipsDirectory: clipsDir, into: library)
    }
}
}

/// The Identify Speakers sheet groups rows by voice NAME - named ids collapse into one row (all
/// their samples playable, one name edit for all), unnamed ids stay one row each.
struct IdentifySpeakersGroupingTests {
    private func rows(_ ids: [String], names: [String: String]) -> [IdentifySpeakersSheet.Row] {
        IdentifySpeakersSheet.rows(speakerIDs: ids) { names[$0] }
    }

    @Test func namedIDsCollapseIntoOneRowPerName() {
        let rows = rows(["spk-a", "spk-b", "spk-c"], names: ["spk-a": "Anna", "spk-b": "Anna", "spk-c": "Bob"])
        #expect(rows.map(\.name) == ["Anna", "Bob"], "one row per distinct name")
        #expect(rows[0].voiceIDs == ["spk-a", "spk-b"], "both underlying voices live under the name's row")
        #expect(rows[1].voiceIDs == ["spk-c"])
    }

    @Test func groupingIsCaseInsensitiveAndKeepsTheFirstSpelling() {
        let rows = rows(["spk-a", "spk-b"], names: ["spk-a": "anna", "spk-b": "Anna"])
        #expect(rows.count == 1)
        #expect(rows[0].name == "anna", "the first spelling seen becomes the display form")
    }

    @Test func unnamedIDsStayOneRowEachAndSortLast() {
        let rows = rows(["spk-b", "spk-a", "spk-n"], names: ["spk-n": "Nina"])
        #expect(rows.map(\.name) == ["Nina", nil, nil], "named rows first, then the unnamed ones")
        #expect(rows[1].id == "spk-a" && rows[1].voiceIDs == ["spk-a"])
        #expect(rows[2].id == "spk-b")
    }

    @Test func emptyInputYieldsNoRows() {
        #expect(rows([], names: [:]).isEmpty)
    }
}
