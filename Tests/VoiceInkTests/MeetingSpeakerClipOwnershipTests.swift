import AVFoundation
import Foundation
import Testing

@testable import VoiceInk

extension SharedSpeakerLibrarySuites {
/// Clip OWNERSHIP across the paths that move voices around (merge, rename, library import): a
/// voice's clip files end up listed only under its own id, or deleted together with it when a
/// merge/deletion absorbs the voice - never under a different voice's id, and the survivor never
/// lists file names whose wavs are gone. Runs against `SpeakerLibraryStore.shared` like the other
/// library suites; every voice carries a per-run unique id and is deleted again.
@MainActor
struct MeetingSpeakerClipOwnershipTests {
    private let library = SpeakerLibraryStore.shared

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6).lowercased() }

    /// Writes one floor-passing 2 s clip of constant amplitude into the live clips directory.
    private func writeClip(_ name: String, amplitude: Int16 = 2_000) throws {
        try MeetingAudioCapture.writeWAV([Int16](repeating: amplitude, count: 32_000), to: library.clipURL(for: name))
    }

    private func clipMeta(_ name: String, rms: Float = 2_000) -> SpeakerVoice.EnrollmentClip {
        SpeakerVoice.EnrollmentClip(fileName: name, sampleCount: 32_000, rms: rms, recordedAt: .now)
    }

    private func registerVoice(
        id: String, name: String?, clips: [SpeakerVoice.EnrollmentClip], previews: [String] = []
    ) {
        library.registerImported(
            SpeakerVoice(
                id: id, name: name, embedding: [1, 0, 0], embeddingCount: 1,
                sampleClipFileNames: previews, firstHeard: .now, lastHeard: .now, meetingIDs: [],
                enrollmentClips: clips))
    }

    private func fileExists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: library.clipURL(for: name).path)
    }

    // MARK: - Merge

    /// A merge unions the survivor's clip lists. When the survivor already has a FULL preview
    /// list, the merged-away voice's preview files drop out of the union - their wavs must be
    /// GONE, never left behind, and the survivor must not list dead names.
    @Test func aFullSurvivorDeletesTheMergedVoicesLeftoverPreviewFiles() throws {
        let source = uniqueID()
        let target = uniqueID()
        defer {
            library.delete(id: source)
            library.delete(id: target)
        }
        try writeClip("\(source)-p0.wav")
        try writeClip("\(source)-p1.wav")
        try writeClip("\(source)-e0.wav")
        try writeClip("\(target)-p0.wav")
        try writeClip("\(target)-p1.wav")
        try writeClip("\(target)-p2.wav")
        registerVoice(id: source, name: nil, clips: [clipMeta("\(source)-e0.wav")], previews: ["\(source)-p0.wav", "\(source)-p1.wav"])
        registerVoice(id: target, name: nil, clips: [], previews: ["\(target)-p0.wav", "\(target)-p1.wav", "\(target)-p2.wav"])

        library.merge(sourceID: source, intoTargetID: target)

        let merged = library.voice(for: target)
        #expect(library.voice(for: source) == nil)
        #expect(merged?.sampleClipFileNames.allSatisfy { $0.hasPrefix("\(target)-") } == true,
            "the survivor lists none of the merged-away voice's preview names")
        #expect(!fileExists("\(source)-p0.wav") && !fileExists("\(source)-p1.wav"),
            "the dropped previews' wavs are deleted, not orphaned")
        #expect(merged?.enrollmentClips.map(\.fileName) == ["\(source)-e0.wav"],
            "the absorbed enrollment clip is listed ONLY under the survivor")
        #expect(fileExists("\(source)-e0.wav"), "the absorbed enrollment clip stays playable")
    }

    /// The mirror case: the survivor has NO previews, so the union keeps the merged-away voice's
    /// preview NAMES - their FILES must survive with them (the old code deleted all of the
    /// merged-away voice's preview wavs while the survivor went on listing them: dead sample
    /// buttons, and a later export/import round-trip resurrected the mismatch).
    @Test func anEmptySurvivorKeepsTheMergedVoicesPreviewsPlayable() throws {
        let source = uniqueID()
        let target = uniqueID()
        defer {
            library.delete(id: source)
            library.delete(id: target)
        }
        try writeClip("\(source)-p0.wav")
        try writeClip("\(source)-e0.wav")
        registerVoice(id: source, name: nil, clips: [clipMeta("\(source)-e0.wav")], previews: ["\(source)-p0.wav"])
        registerVoice(id: target, name: nil, clips: [], previews: [])

        library.merge(sourceID: source, intoTargetID: target)

        let merged = library.voice(for: target)
        #expect(merged?.sampleClipFileNames == ["\(source)-p0.wav"], "the union keeps the absorbed previews")
        #expect(fileExists("\(source)-p0.wav"), "a listed preview always has its wav")
    }

    // MARK: - Rename

    @Test func renamingAVoiceNeverMovesItsClips() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        try writeClip("\(id)-e0.wav")
        registerVoice(id: id, name: nil, clips: [clipMeta("\(id)-e0.wav")])

        library.rename(id: id, to: "Renamed-\(id)")

        let voice = library.voice(for: id)
        #expect(voice?.name == "Renamed-\(id)")
        #expect(voice?.enrollmentClips.map(\.fileName) == ["\(id)-e0.wav"], "a rename touches only the name")
        #expect(fileExists("\(id)-e0.wav"))
    }

    // MARK: - Import

    /// The crossing root the export/import round-trips exposed: an archive voice whose ID is new
    /// but whose NAME equals a live voice's must not register a same-named duplicate (the
    /// Identify sheet groups rows by NAME, so the duplicate's clips played under the other
    /// voice's row). It merges into the same-named voice instead: local embedding kept, and the
    /// backed-up clips filed under the EXISTING voice's id - never under the archive's id.
    @Test func importingASameNamedVoiceMergesIntoItInsteadOfDuplicatingIt() throws {
        let localID = uniqueID()
        let localName = "Anna-" + UUID().uuidString.prefix(6)
        defer { library.delete(id: localID) }
        try writeClip("\(localID)-e0.wav", amplitude: 2_000)
        registerVoice(id: localID, name: localName, clips: [clipMeta("\(localID)-e0.wav")])

        let backupID = uniqueID()
        let clipsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ownership-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: clipsDir) }
        try MeetingAudioCapture.writeWAV(
            [Int16](repeating: 4_000, count: 32_000), to: clipsDir.appendingPathComponent("\(backupID)-e0.wav"))
        let file = SpeakerLibraryBackup.File(
            format: SpeakerLibraryBackup.formatID, version: SpeakerLibraryBackup.version, embeddingModel: nil,
            voices: [
                SpeakerLibraryBackup.Voice(
                    id: backupID, name: localName, isMe: false, embedding: [0, 1, 0], embeddingCount: 5,
                    firstHeard: Date(timeIntervalSince1970: 1_000), lastHeard: Date(timeIntervalSince1970: 2_000),
                    enrollmentClipFileNames: ["\(backupID)-e0.wav"])
            ])

        let result = SpeakerLibraryBackup.merge(file: file, clipsDirectory: clipsDir, into: library)

        #expect(library.voice(for: backupID) == nil, "no same-named duplicate is registered")
        #expect(library.voices.filter { $0.name == localName }.count == 1)
        let merged = library.voice(for: localID)
        #expect(merged?.embedding == [1, 0, 0], "the local embedding is never overwritten")
        #expect(merged?.enrollmentClips.map(\.fileName) == ["\(localID)-e0.wav", "\(localID)-e1.wav"],
            "the backup's clip lands under the EXISTING voice's id, never the archive's id")
        #expect(merged?.enrollmentClips[1].sampleCount == 32_000, "metadata computed from the copied audio")
        #expect(fileExists("\(localID)-e1.wav"))
        #expect(result.voices == 0 && result.clips == 1)
    }

    // MARK: - Named-voice budget guard (see `SpeakerLibraryStore.enroll`)

    /// A NAMED voice at the enrollment cap (`SpeakerEnrollment.maxClips`) is curated - an automatic
    /// pass must never evict a clip the user could have reviewed. Once full, a new clip is simply
    /// not filed: no wav written, no existing clip or file touched.
    @Test func aNamedVoiceAtTheCapRejectsNewClipsWithoutEvicting() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let existing = try (0..<SpeakerEnrollment.maxClips).map { i -> SpeakerVoice.EnrollmentClip in
            try writeClip("\(id)-e\(i).wav")
            return clipMeta("\(id)-e\(i).wav")
        }
        registerVoice(id: id, name: "Nina", clips: existing)

        let kept = library.enroll([Int16](repeating: 3_000, count: 32_000), voiceID: id)

        #expect(kept.map(\.fileName) == existing.map(\.fileName), "the corpus is unchanged")
        #expect(library.voice(for: id)?.enrollmentClips.map(\.fileName) == existing.map(\.fileName))
        for clip in existing {
            #expect(fileExists(clip.fileName), "no existing file evicted")
        }
        let rejectedFileName = "\(id)-e\(SpeakerEnrollment.maxClips).wav"
        #expect(!fileExists(rejectedFileName), "the rejected clip is never written to disk")
    }

    /// The mirror case: an UNNAMED voice at the same cap is still self-managing - it keeps evicting
    /// its weakest clip to admit a new one, same as before this guard existed.
    @Test func anUnnamedVoiceAtTheCapStillEvicts() throws {
        let id = uniqueID()
        defer { library.delete(id: id) }
        let existing = try (0..<SpeakerEnrollment.maxClips).map { i -> SpeakerVoice.EnrollmentClip in
            try writeClip("\(id)-e\(i).wav", amplitude: 250)
            return clipMeta("\(id)-e\(i).wav", rms: 250)
        }
        registerVoice(id: id, name: nil, clips: existing)

        let kept = library.enroll([Int16](repeating: 3_000, count: 32_000), voiceID: id)

        #expect(kept.count == SpeakerEnrollment.maxClips, "the budget still caps the count")
        let newFileName = "\(id)-e\(SpeakerEnrollment.maxClips).wav"
        #expect(kept.contains { $0.fileName == newFileName }, "the strong new clip was filed and kept")
        let survivingOriginals = existing.filter { fileExists($0.fileName) }
        #expect(survivingOriginals.count == SpeakerEnrollment.maxClips - 1, "exactly one weak clip was evicted")
    }
}
}

extension SharedSpeakerLibrarySuites {
/// "Build Samples From This Transcript" (`MeetingTranscriptSampleBuilder`): every distinct span
/// label routes to one voice - "Me" to the flagged voice, a named label to a registered-and-named
/// voice, a raw `spk-` id to a voice registered under it - the speaker's turns become enrollment
/// samples under the budget, and every touched voice is re-embedded from its clips.
@MainActor
struct MeetingTranscriptSampleBuilderTests {
    private let library = SpeakerLibraryStore.shared
    /// 23 dimensions: unique among the suites' synthetic embeddings (3, 5, 6, 17, 19-dim), so no
    /// real or other test voice in the shared library can accidentally match them.
    private let dims = 23

    /// A fake embedder: the vector is the clip's first sample's amplitude in every dimension -
    /// so per-turn amplitudes make the rebuilt averages assertable exactly.
    private func fakeEmbed(_ samples: [Int16]) -> [Float]? {
        guard let first = samples.first else { return nil }
        return [Float](repeating: Float(first), count: dims)
    }

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6).lowercased() }

    /// A note whose SYSTEM channel carries each turn's constant amplitude (the mic channel is
    /// silent) - the shape `slice` reads spans out of.
    private func makeNote(turns: [(start: Double, end: Double, amplitude: Int16)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("builder-\(UUID().uuidString).wav")
        let frames = Int((turns.map(\.end).max() ?? 1) * Double(MeetingVAD.sampleRate))
        var system = [Int16](repeating: 0, count: frames)
        var mic = [Int16](repeating: 0, count: frames)
        for turn in turns {
            let start = Int(turn.start * Double(MeetingVAD.sampleRate))
            let end = Int(turn.end * Double(MeetingVAD.sampleRate))
            for index in start..<end { system[index] = turn.amplitude }
        }
        let writer = try MeetingRecordingWriter(url: url)
        try writer.append(mic: mic, system: system)
        try writer.finish()
        return url
    }

    private func span(start: Double, end: Double, label: String) -> TurnSpan {
        TurnSpan(startIndex: 0, endIndex: 5, startSeconds: start, endSeconds: end, speakerLabel: label)!
    }

    @Test func threeSpeakersBuildThreeVoicesWithReplacedEmbeddings() async throws {
        let priorMeID = library.voices.first(where: \.isMe)?.id
        let meVoice = library.registerVoice(embedding: [7, 7, 7], clipSamples: nil, meetingID: UUID())
        library.setIsMe(id: meVoice.id, isMe: true)
        let alice = "Alice-" + UUID().uuidString.prefix(6)
        let session = uniqueID()
        defer {
            // Undo the exclusive "me" flag, then remove everything the test registered.
            if let priorMeID {
                library.setIsMe(id: priorMeID, isMe: true)
            } else {
                library.setIsMe(id: meVoice.id, isMe: false)
            }
            library.delete(id: meVoice.id)
            library.delete(id: session)
            for voice in library.voices where voice.name == alice { library.delete(id: voice.id) }
        }

        let url = try makeNote(turns: [
            (0, 2, 1_000), (2, 4, 2_000),  // Me
            (4, 6, 3_000), (6, 8, 3_000), (8, 10, 3_000),  // named speaker
            (10, 12, 4_000), (12, 14, 4_000), (14, 16, 4_000),  // raw session id
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let spans = [
            span(start: 0, end: 2, label: "Me"), span(start: 2, end: 4, label: "Me"),
            span(start: 4, end: 6, label: alice), span(start: 6, end: 8, label: alice),
            span(start: 8, end: 10, label: alice),
            span(start: 10, end: 12, label: session), span(start: 12, end: 14, label: session),
            span(start: 14, end: 16, label: session),
        ]

        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: spans, audioURL: url, library: library, meetingID: UUID(), embed: { self.fakeEmbed($0) })

        // Routing: Me -> the flagged voice (no second voice), the named label -> registered AND
        // named, the raw id -> registered under its own id.
        #expect(library.voice(for: meVoice.id)?.enrollmentClips.count == 2)
        #expect(library.meVoice?.id == meVoice.id)
        let aliceVoice = library.voices.first { $0.name == alice }
        #expect(aliceVoice != nil && aliceVoice?.id != meVoice.id, "the named speaker registered once, named")
        #expect(aliceVoice?.enrollmentClips.count == 3)
        #expect(library.voice(for: session)?.enrollmentClips.count == 3, "the session id registered under its id")

        // Re-embed: every touched voice's fingerprint is the average over its clips' vectors.
        #expect(library.voice(for: meVoice.id)?.embedding == [Float](repeating: 1_500, count: dims),
            "the me voice's stale fingerprint was replaced by the rebuilt average")
        #expect(library.voice(for: meVoice.id)?.embeddingCount == 2)
        #expect(aliceVoice?.embedding == [Float](repeating: 3_000, count: dims))
        #expect(aliceVoice?.embeddingCount == 3)

        // The result line: per-speaker tally in transcript order.
        #expect(report.speakers.map(\.label) == ["Me", alice, session])
        #expect(report.speakers.map(\.clipsFiled) == [2, 3, 3])
        #expect(report.speakers.map(\.seconds) == [4, 6, 6])
    }

    /// One speaker whose turns alone exceed the per-voice budget: the voice caps at the policy's
    /// clip count, only clips that actually stuck are counted, and the re-embed averages the
    /// whole kept set.
    @Test func theBudgetCapsOneSpeakersSampleRun() async throws {
        let session = uniqueID()
        defer { library.delete(id: session) }
        let turns = (0..<30).map { (start: Double($0) * 2, end: Double($0) * 2 + 2, amplitude: Int16(3_000)) }
        let url = try makeNote(turns: turns)
        defer { try? FileManager.default.removeItem(at: url) }
        let spans = turns.map { span(start: $0.start, end: $0.end, label: session) }

        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: spans, audioURL: url, library: library, meetingID: UUID(), embed: { self.fakeEmbed($0) })

        let voice = library.voice(for: session)
        #expect(voice?.enrollmentClips.count == SpeakerEnrollment.maxClips)
        #expect(report.speakers.map(\.clipsFiled) == [SpeakerEnrollment.maxClips])
        #expect(voice?.embeddingCount == SpeakerEnrollment.maxClips, "the re-embed averaged the whole kept set")
        #expect(voice?.embedding == [Float](repeating: 3_000, count: dims))
    }

    /// A plain mono 16 kHz PCM wav (an imported recording, not a meeting stereo capture) carrying
    /// the same per-turn constant-amplitude pattern `makeNote` writes into the system channel -
    /// `readChannels` can't parse this layout directly, so `buildSamples` must fall back through
    /// `MeetingRecordingTranscriber.systemOnlyStereoWAV` the same way `identifySpeakersInImportedAudio`
    /// does.
    private func makeMonoNote(turns: [(start: Double, end: Double, amplitude: Int16)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("builder-mono-\(UUID().uuidString).wav")
        let frames = Int((turns.map(\.end).max() ?? 1) * Double(MeetingVAD.sampleRate))
        var samples = [Int16](repeating: 0, count: frames)
        for turn in turns {
            let start = Int(turn.start * Double(MeetingVAD.sampleRate))
            let end = Int(turn.end * Double(MeetingVAD.sampleRate))
            for index in start..<end { samples[index] = turn.amplitude }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(MeetingVAD.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(MeetingVAD.sampleRate), channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        let out = buffer.floatChannelData![0]
        for (i, sample) in samples.enumerated() { out[i] = Float(sample) / 32768.0 }
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
        return url
    }

    @Test func importedMonoWAVBuildsSamples() async throws {
        let alice = "Alice-" + UUID().uuidString.prefix(6)
        let session = uniqueID()
        defer {
            for voice in library.voices where voice.name == alice { library.delete(id: voice.id) }
            library.delete(id: session)
        }

        let url = try makeMonoNote(turns: [
            (0, 2, 3_000), (2, 4, 3_000), (4, 6, 3_000),  // named speaker
            (6, 8, 4_000), (8, 10, 4_000), (10, 12, 4_000),  // raw session id
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let spans = [
            span(start: 0, end: 2, label: alice), span(start: 2, end: 4, label: alice),
            span(start: 4, end: 6, label: alice),
            span(start: 6, end: 8, label: session), span(start: 8, end: 10, label: session),
            span(start: 10, end: 12, label: session),
        ]

        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: spans, audioURL: url, library: library, meetingID: UUID(), embed: { self.fakeEmbed($0) })

        let aliceVoice = library.voices.first { $0.name == alice }
        #expect(aliceVoice != nil, "the named speaker registered and was named")
        #expect(aliceVoice?.enrollmentClips.count == 3)
        #expect(library.voice(for: session)?.enrollmentClips.count == 3, "the session id registered under its id")
        #expect(report.speakers.map(\.label) == [alice, session])
        #expect(report.speakers.map(\.clipsFiled) == [3, 3])
        #expect(report.speakers.map(\.seconds) == [6, 6])
    }

    /// Fills `id`'s corpus with 24 x 2 s clips of other audio (amplitude 500).
    private func fillCorpus(_ id: String) {
        let clip = [Int16](repeating: 500, count: Int(2 * MeetingVAD.sampleRate))
        for _ in 0..<SpeakerEnrollment.maxClips { _ = library.enroll(clip, voiceID: id) }
    }

    private func expectRebuilt(voiceID: String, oldNames: [String], report: MeetingTranscriptSampleBuilder.Report) {
        let voice = library.voice(for: voiceID)
        #expect(voice?.enrollmentClips.count == 3)
        let newNames = voice?.enrollmentClips.map(\.fileName) ?? []
        #expect(Set(newNames).isDisjoint(with: oldNames))
        for name in oldNames {
            #expect(!FileManager.default.fileExists(atPath: library.clipURL(for: name).path), "old wav \(name) deleted")
        }
        for name in newNames {
            #expect(FileManager.default.fileExists(atPath: library.clipURL(for: name).path), "new wav \(name) exists")
        }
        #expect(voice?.embedding == [Float](repeating: 3_000, count: dims))
        #expect(report.speakers.map(\.clipsFiled) == [3])
        #expect(report.speakers.map(\.seconds) == [6])
    }

    @Test func rebuildReplacesAFullNamedCorpus() async throws {
        let alice = "Alice-" + UUID().uuidString.prefix(6)
        let voice = library.registerVoice(embedding: [Float](repeating: 500, count: dims), clipSamples: nil, meetingID: UUID())
        library.rename(id: voice.id, to: alice)
        defer { library.delete(id: voice.id) }
        fillCorpus(voice.id)
        let oldNames = library.voice(for: voice.id)?.enrollmentClips.map(\.fileName) ?? []
        #expect(oldNames.count == SpeakerEnrollment.maxClips)

        let url = try makeNote(turns: [(0, 2, 3_000), (2, 4, 3_000), (4, 6, 3_000)])
        defer { try? FileManager.default.removeItem(at: url) }
        let spans = [
            span(start: 0, end: 2, label: alice), span(start: 2, end: 4, label: alice),
            span(start: 4, end: 6, label: alice),
        ]
        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: spans, audioURL: url, library: library, meetingID: UUID(), embed: { self.fakeEmbed($0) })
        expectRebuilt(voiceID: voice.id, oldNames: oldNames, report: report)
    }

    @Test func rebuildReplacesAFullMeCorpus() async throws {
        let priorMeID = library.voices.first(where: \.isMe)?.id
        let me = library.registerVoice(embedding: [Float](repeating: 500, count: dims), clipSamples: nil, meetingID: UUID())
        library.setIsMe(id: me.id, isMe: true)
        defer {
            if let priorMeID { library.setIsMe(id: priorMeID, isMe: true) } else { library.setIsMe(id: me.id, isMe: false) }
            library.delete(id: me.id)
        }
        fillCorpus(me.id)
        let oldNames = library.voice(for: me.id)?.enrollmentClips.map(\.fileName) ?? []
        #expect(oldNames.count == SpeakerEnrollment.maxClips)

        let url = try makeNote(turns: [(0, 2, 3_000), (2, 4, 3_000), (4, 6, 3_000)])
        defer { try? FileManager.default.removeItem(at: url) }
        let spans = [
            span(start: 0, end: 2, label: "Me"), span(start: 2, end: 4, label: "Me"),
            span(start: 4, end: 6, label: "Me"),
        ]
        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: spans, audioURL: url, library: library, meetingID: UUID(), embed: { self.fakeEmbed($0) })
        expectRebuilt(voiceID: me.id, oldNames: oldNames, report: report)
    }

    @Test func missingAudioYieldsAnEmptyReport() async {
        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: [span(start: 0, end: 2, label: "Me")], audioURL: nil, library: library, meetingID: UUID(),
            embed: { _ in nil })
        #expect(report.speakers.isEmpty)
        #expect(report.failure == .audioUnreadable)
    }

    @Test func shortTurnsLeaveTheVoiceUntouchedAndReportNoTurnLongEnough() async throws {
        let alice = "Alice-" + UUID().uuidString.prefix(6)
        let voice = library.registerVoice(embedding: [Float](repeating: 500, count: dims), clipSamples: nil, meetingID: UUID())
        library.rename(id: voice.id, to: alice)
        defer { library.delete(id: voice.id) }
        fillCorpus(voice.id)
        let before = library.voice(for: voice.id)?.enrollmentClips

        let url = try makeNote(turns: [(0, 1, 3_000), (1, 2, 3_000)])
        defer { try? FileManager.default.removeItem(at: url) }
        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: [span(start: 0, end: 1, label: alice), span(start: 1, end: 2, label: alice)], audioURL: url,
            library: library, meetingID: UUID(), embed: { self.fakeEmbed($0) })
        #expect(report.speakers.isEmpty)
        #expect(report.failure == .noTurnLongEnough)
        #expect(library.voice(for: voice.id)?.enrollmentClips == before)
    }

    @Test func aNewLabelWithoutAnEmbeddingReportsEmbedderUnavailable() async throws {
        let alice = "Alice-" + UUID().uuidString.prefix(6)
        defer { for voice in library.voices where voice.name == alice { library.delete(id: voice.id) } }
        let url = try makeNote(turns: [(0, 2, 3_000)])
        defer { try? FileManager.default.removeItem(at: url) }
        let report = await MeetingTranscriptSampleBuilder.buildSamples(
            spans: [span(start: 0, end: 2, label: alice)], audioURL: url, library: library, meetingID: UUID(),
            embed: { _ in nil })
        #expect(report.speakers.isEmpty)
        #expect(report.failure == .embedderUnavailable)
    }
}
}

struct BuildStampTests {
    @Test func stampFormatting() {
        #expect(BuildStamp.normalize(nil) == nil)
        #expect(BuildStamp.normalize("") == nil)
        #expect(BuildStamp.normalize("$(BUILD_STAMP)") == nil)
        #expect(BuildStamp.decorate("LOCAL 2.2.1", stamp: "main55") == "LOCAL 2.2.1 (main55)")
        #expect(BuildStamp.decorate("LOCAL 2.2.1", stamp: "") == "LOCAL 2.2.1")
    }
}
