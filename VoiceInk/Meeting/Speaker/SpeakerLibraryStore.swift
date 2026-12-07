import AVFoundation
import Foundation
import os

/// The on-disk `speakers.json`: the voices plus the stamp of the embedding model their
/// fingerprints came from (see `SpeakerLibraryStore.reenrollEmbeddings`). Also decodes the older
/// bare `[SpeakerVoice]` array - libraries written before the stamp existed - as
/// `embeddingModel == nil`.
struct SpeakerLibraryFile: Codable {
    let embeddingModel: String?
    let voices: [SpeakerVoice]

    init(embeddingModel: String?, voices: [SpeakerVoice]) {
        self.embeddingModel = embeddingModel
        self.voices = voices
    }

    private enum CodingKeys: String, CodingKey { case embeddingModel, voices }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(embeddingModel, forKey: .embeddingModel)
        try container.encode(voices, forKey: .voices)
    }

    /// Also accepts the older bare `[SpeakerVoice]` array - libraries written before the stamp
    /// existed - as `embeddingModel == nil`.
    init(from decoder: Decoder) throws {
        if let legacy = try? decoder.singleValueContainer().decode([SpeakerVoice].self) {
            embeddingModel = nil
            voices = legacy
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        embeddingModel = try container.decodeIfPresent(String.self, forKey: .embeddingModel)
        voices = try container.decode([SpeakerVoice].self, forKey: .voices)
    }
}

/// Local, persistent store for the speaker library: one JSON file for every `SpeakerVoice`
/// (without its clips) plus a `Clips` subdirectory of short WAV samples, both in Application
/// Support - the same base directory `MeetingDiarizationModels` uses for its model cache. Loaded
/// once and kept in memory; every mutation re-serializes the whole (small - one entry per distinct
/// voice ever heard) list to disk.
@MainActor
final class SpeakerLibraryStore: ObservableObject {
    static let shared = SpeakerLibraryStore()

    @Published private(set) var voices: [SpeakerVoice] = []

    /// The embedding model the current fingerprints were extracted with
    /// (`MeetingSpeakerEmbeddingModels.embeddingModelID`). `nil` = a library written before the
    /// stamp existed; `load()` adopts the current model for it WITHOUT regenerating - every
    /// library so far was built by this same model, and a mass first-launch re-embed from empty
    /// enrollment sets could only produce warnings anyway.
    @Published private(set) var embeddingModel: String?

    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "SpeakerLibraryStore")

    /// Under XCTest the app-hosted tests must never touch the user's real library: one fresh
    /// temporary directory per test process.
    private static let testDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("VoiceInkTests-SpeakerLibrary-\(UUID().uuidString)", isDirectory: true)

    static var directory: URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return testDirectory }
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return base.appendingPathComponent("com.prakashjoshipax.VoiceInk").appendingPathComponent(
            "SpeakerLibrary", isDirectory: true)
    }

    static var clipsDirectory: URL { directory.appendingPathComponent("Clips", isDirectory: true) }
    private static var indexURL: URL { directory.appendingPathComponent("speakers.json") }

    private init() {
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.indexURL) else { return }
        let decoder = JSONDecoder()
        guard let file = try? decoder.decode(SpeakerLibraryFile.self, from: data) else { return }
        voices = file.voices
        embeddingModel = file.embeddingModel
        purgeUndersizedEnrollmentClips()
        adoptLegacyPreviewClips()
        purgeHuskVoices()

        let current = MeetingSpeakerEmbeddingModels.embeddingModelID
        if embeddingModel == nil {
            embeddingModel = current
            save()
        } else if embeddingModel != current {
            // A different embedding model than the fingerprints were built with: regenerate them
            // from the raw enrollment clips, off the main path. Not stamping until the pass
            // succeeds keeps the retry alive across launches.
            let library = self
            Task {
                await library.reenrollEmbeddings(to: current) {
                    await MeetingSpeakerEmbedder.shared.embedding(for: $0)
                }
            }
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(SpeakerLibraryFile(embeddingModel: embeddingModel, voices: voices))
            try data.write(to: Self.indexURL, options: .atomic)
        } catch {
            logger.error("Failed to save speaker library: \(error, privacy: .public)")
        }
    }

    /// One-time migration for voices enrolled before the enrollment-clip store existed: they
    /// carry legacy preview clips (`sampleClipFileNames`, human-ears only) but an EMPTY
    /// `enrollmentClips`, so a library export would write zero clips and a model change could
    /// never regenerate their fingerprints. Files each such voice's existing preview .wavs into
    /// the enrollment budget (see `SpeakerEnrollment`) by REFERENCE - the files themselves stay
    /// put, since the preview list still points at them. Runs on library load and before an
    /// export; idempotent (a voice with any enrollment clips is never touched), persisting once.
    /// Internal so tests can drive it against the shared store.
    func adoptLegacyPreviewClips() {
        var changed = false
        for index in voices.indices
        where !voices[index].sampleClipFileNames.isEmpty && voices[index].enrollmentClips.isEmpty {
            let voice = voices[index]
            let candidates: [SpeakerVoice.EnrollmentClip] = voice.sampleClipFileNames.compactMap { fileName in
                guard let samples = Self.readClipSamples(at: clipURL(for: fileName)), !samples.isEmpty,
                    SpeakerEnrollment.meetsIntakeFloor(samples)
                else { return nil }
                return SpeakerVoice.EnrollmentClip(
                    fileName: fileName, sampleCount: samples.count, rms: SpeakerEnrollment.rms(samples),
                    recordedAt: voice.firstHeard)
            }
            guard !candidates.isEmpty else { continue }
            // The budget caps a legacy set at the policy's shape (never below one clip); nothing
            // is deleted even for evicted entries - the wavs are still the previews.
            voices[index].enrollmentClips = SpeakerEnrollment.enforceBudget(on: candidates).kept
            changed = true
            logger.notice(
                "Adopted \(candidates.count, privacy: .public) legacy preview clip(s) as enrollment clips for voice \(voice.id, privacy: .public).")
        }
        if changed { save() }
    }

    /// One-time cleanup on library load (idempotent): enrollment clips whose on-disk wav is
    /// shorter than the intake floor - the 0.25 s interjections enrolled before
    /// `SpeakerEnrollment.minClipSamples` existed - are dropped: wav deleted, metadata removed
    /// (preview entries pointing at the same file too). The voice itself is kept even when this
    /// empties its clip set entirely - whether it then still deserves to exist is
    /// `purgeHuskVoices`' call. Internal so tests can drive it against the shared store.
    func purgeUndersizedEnrollmentClips() {
        var changed = false
        for index in voices.indices {
            let dropped = voices[index].enrollmentClips.filter {
                (Self.clipSampleCount(at: clipURL(for: $0.fileName)) ?? 0) < SpeakerEnrollment.minClipSamples
            }
            guard !dropped.isEmpty else { continue }
            let names = Set(dropped.map(\.fileName))
            voices[index].enrollmentClips.removeAll { names.contains($0.fileName) }
            voices[index].sampleClipFileNames.removeAll { names.contains($0) }
            for fileName in names {
                try? FileManager.default.removeItem(at: clipURL(for: fileName))
            }
            changed = true
            let voiceID = voices[index].id
            logger.notice(
                "Purged \(names.count, privacy: .public) undersized enrollment clip(s) from voice \(voiceID, privacy: .public).")
        }
        if changed { save() }
    }

    /// One-time cleanup on library load (idempotent), after the clip purge: a voice left with
    /// nothing but a single weak embedding - no name, not flagged "me", no enrollment clips left
    /// (everything undersized was purged above, nothing adoptable remained) - can be neither
    /// identified nor re-enrolled, so it is deleted together with its leftover preview .wavs.
    /// Any name, the "me" flag, one surviving enrollment clip or a second embedding keeps the
    /// voice. Internal so tests can drive it against the shared store.
    func purgeHuskVoices() {
        let huskIDs = Set(
            voices.filter {
                $0.name == nil && !$0.isMe && $0.enrollmentClips.isEmpty && $0.embeddingCount <= 1
            }.map(\.id))
        guard !huskIDs.isEmpty else { return }
        for voice in voices where huskIDs.contains(voice.id) {
            deletePreviewClips(for: voice)
            logger.notice(
                "Purged husk voice \(voice.id, privacy: .public): no name, no clips, a single embedding.")
        }
        voices.removeAll { huskIDs.contains($0.id) }
        save()
    }

    /// A clip wav's sample count without decoding it (`AVAudioFile.length`); nil when unreadable -
    /// which purges the entry just like a zero-length file would.
    private static func clipSampleCount(at url: URL) -> Int? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        return Int(file.length)
    }

    func voice(for id: String) -> SpeakerVoice? { voices.first { $0.id == id } }

    func name(for id: String) -> String? { voice(for: id)?.name }

    /// The one voice flagged as the user's own (see `setIsMe`'s exclusivity) - its name is what
    /// that voice's turns render as everywhere (see `meDisplayName`).
    var meVoice: SpeakerVoice? { voices.first { $0.isMe } }

    /// ONE source of truth for the user's own display name, live rendering (menu-bar label, live
    /// chunk text - see `MeetingMicSpeakerMapper`/`MeetingLiveSpeakerState.label`/
    /// `MeetingTurnTranscriptRenderer`) and the stored note (`MeetingSpeakerTranscriptRenderer`)
    /// alike: the me voice's non-empty name, else the generic "Me". The live types stay
    /// library-free - their engine call sites hand them this value.
    var meDisplayName: String {
        let name = meVoice?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? MeetingSpeakerTranscriptRenderer.meLabel : name
    }

    /// Whether the library's fingerprints come from a model other than `model` - the condition
    /// that schedules a `reenrollEmbeddings` pass (library load, library-file import). A `nil`
    /// stamp (pre-stamp library) never triggers one.
    func needsReenrollment(to model: String) -> Bool {
        guard let stored = embeddingModel else { return false }
        return stored != model
    }

    /// Test/restore hook for the stamp - production code sets it only through `save`-adjacent
    /// paths (`load`, `reenrollEmbeddings`).
    func setEmbeddingModel(_ model: String?) {
        embeddingModel = model
        save()
    }

    /// Registers a brand-new voice from its first embedding, returning its id - `preferredID`
    /// (when given and not already taken) is used as-is instead of generating a fresh one, so a
    /// slot that already had a session id (from the live speaker tracker, or "Name Speaker") keeps
    /// that same id once the library formally registers it - see `MeetingSpeakerIdentifier`.
    @discardableResult
    func registerVoice(embedding: [Float], clipSamples: [Int16]?, meetingID: UUID, preferredID: String? = nil) -> SpeakerVoice {
        let existingIDs = Set(voices.map(\.id))
        let id: String
        if let preferredID, !existingIDs.contains(preferredID) {
            id = preferredID
        } else {
            id = SpeakerMatching.generateID(excluding: existingIDs)
        }
        let now = Date()
        var voice = SpeakerVoice(
            id: id, name: nil, embedding: embedding, embeddingCount: 1, sampleClipFileNames: [], firstHeard: now,
            lastHeard: now, meetingIDs: [meetingID])
        if let clipSamples, SpeakerEnrollment.meetsIntakeFloor(clipSamples),
            let fileName = saveClip(clipSamples, voiceID: id, index: 0)
        {
            voice.sampleClipFileNames = [fileName]
        }
        voices.append(voice)
        if let clipSamples { voice.enrollmentClips = enroll(clipSamples, voiceID: id) }
        save()
        logger.notice(
            "Registered voice \(id, privacy: .public) (me=\(voice.isMe, privacy: .public), \(voice.enrollmentClips.count, privacy: .public) clip(s), \(clipSamples?.count ?? 0, privacy: .public) samples, preferred=\(preferredID ?? "nil", privacy: .public))")
        return voice
    }

    /// Records a passive (label-only) match: `lastHeard` and meeting membership, nothing else -
    /// no embedding averaging, no clip filed. This is what a bare RECOGNITION of an already-known
    /// voice writes (offline "Identify Speakers", live capture matching); it must never feed back
    /// into a curated library the same way a deliberate enrollment (`recordMatch`, "Name Speaker",
    /// "Use As Sample", "Build Samples From This Transcript") does.
    func recordEncounter(id: String, distance: Float, meetingID: UUID) {
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        voices[index].lastHeard = Date()
        if !voices[index].meetingIDs.contains(meetingID) { voices[index].meetingIDs.append(meetingID) }
        voices[index].recordMatchDistance(distance)
        save()
    }

    /// Clears a voice's drift badge (see `SpeakerVoice.isDrifting`) - the Speakers pane's dismiss
    /// action on the warning icon.
    func clearDrift(id: String) {
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        voices[index].recentMatchDistances = nil
        save()
    }

    /// Updates a matched voice's running-average embedding, `lastHeard`, meeting membership, its
    /// clip set, and files the clip into the enrollment budget (see `SpeakerEnrollment`).
    func recordMatch(id: String, embedding: [Float], clipSamples: [Int16]?, meetingID: UUID) {
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        voices[index].embedding = SpeakerMatching.averaging(
            existing: voices[index].embedding, count: voices[index].embeddingCount, new: embedding)
        voices[index].embeddingCount += 1
        voices[index].lastHeard = Date()
        if !voices[index].meetingIDs.contains(meetingID) { voices[index].meetingIDs.append(meetingID) }
        if voices[index].sampleClipFileNames.count < 3, let clipSamples,
            SpeakerEnrollment.meetsIntakeFloor(clipSamples),
            let fileName = saveClip(clipSamples, voiceID: id, index: voices[index].sampleClipFileNames.count)
        {
            voices[index].sampleClipFileNames.append(fileName)
        }
        if let clipSamples { voices[index].enrollmentClips = enroll(clipSamples, voiceID: id) }
        save()
    }

    /// Files `samples` into `voiceID`'s enrollment budget: writes the .wav, runs
    /// `SpeakerEnrollment.enforceBudget`, deletes evicted files, and returns the kept list.
    /// Sub-floor clips (see `SpeakerEnrollment.meetsIntakeFloor`) are simply not filed. Internal
    /// (not private) so "Use As Sample" can enroll a clip even when no embedding could be
    /// extracted for it.
    func enroll(_ samples: [Int16], voiceID: String) -> [SpeakerVoice.EnrollmentClip] {
        guard let index = voices.firstIndex(where: { $0.id == voiceID }) else { return [] }
        guard SpeakerEnrollment.meetsIntakeFloor(samples) else {
            logIntakeFloorRejection(samples, voiceID: voiceID)
            return voices[index].enrollmentClips
        }
        let voice = voices[index]
        if (voice.name != nil || voice.isMe), voice.enrollmentClips.count >= SpeakerEnrollment.maxClips {
            // Named voices are curated - nothing here may evict a clip the user could have
            // reviewed. An unnamed voice stays self-managing (eviction below): it has no curation
            // to lose.
            logger.notice(
                "Corpus full for named voice \(voiceID, privacy: .public) - audit the list to make room; new clip not filed.")
            return voice.enrollmentClips
        }
        // Mint a file name no SURVIVING clip already owns: once the budget is full the count
        // stops growing, so "-e\(count)" would overwrite a clip that is still listed - and its
        // later eviction would take the shared file down with it.
        var sequence = voices[index].enrollmentClips.count
        while FileManager.default.fileExists(atPath: clipURL(for: "\(voiceID)-e\(sequence).wav").path) {
            sequence += 1
        }
        let candidate = SpeakerVoice.EnrollmentClip(
            fileName: "\(voiceID)-e\(sequence).wav", sampleCount: samples.count,
            rms: SpeakerEnrollment.rms(samples), recordedAt: Date())
        do {
            try FileManager.default.createDirectory(at: Self.clipsDirectory, withIntermediateDirectories: true)
            try MeetingAudioCapture.writeWAV(samples, to: clipURL(for: candidate.fileName))
        } catch {
            logger.error("Failed to save enrollment clip: \(error, privacy: .public)")
            return voices[index].enrollmentClips
        }
        let (kept, evicted) = SpeakerEnrollment.enforceBudget(on: voices[index].enrollmentClips + [candidate])
        for clip in evicted {
            try? FileManager.default.removeItem(at: clipURL(for: clip.fileName))
        }
        voices[index].enrollmentClips = kept
        save()
        return kept
    }

    /// Replaces `voiceID`'s whole enrollment clip set with `clips` (the "Build Samples From This
    /// Transcript" rebuild). The new wavs are written under fresh unique names FIRST; if any write
    /// fails the new files are deleted and the voice is left untouched. Only then are the old
    /// enrollment wavs and their metadata (also their `sampleClipFileNames` entries) dropped, and
    /// the library saved once. Returns the new clip set, or nil when nothing was replaced.
    @discardableResult
    func replaceEnrollment(
        voiceID: String, clips: [(samples: [Int16], recordedAt: Date)]
    ) -> [SpeakerVoice.EnrollmentClip]? {
        guard let index = voices.firstIndex(where: { $0.id == voiceID }), !clips.isEmpty else { return nil }
        var written: [SpeakerVoice.EnrollmentClip] = []
        do {
            try FileManager.default.createDirectory(at: Self.clipsDirectory, withIntermediateDirectories: true)
            let token = UUID().uuidString.prefix(8).lowercased()
            for (offset, clip) in clips.enumerated() {
                let fileName = "\(voiceID)-r\(token)-\(offset).wav"
                try MeetingAudioCapture.writeWAV(clip.samples, to: clipURL(for: fileName))
                written.append(
                    SpeakerVoice.EnrollmentClip(
                        fileName: fileName, sampleCount: clip.samples.count,
                        rms: SpeakerEnrollment.rms(clip.samples), recordedAt: clip.recordedAt))
            }
        } catch {
            logger.error("Failed to write replacement enrollment clips: \(error, privacy: .public)")
            for clip in written { try? FileManager.default.removeItem(at: clipURL(for: clip.fileName)) }
            return nil
        }
        let old = voices[index].enrollmentClips.map(\.fileName)
        for name in old { try? FileManager.default.removeItem(at: clipURL(for: name)) }
        voices[index].sampleClipFileNames.removeAll { old.contains($0) }
        voices[index].enrollmentClips = written
        save()
        logger.notice(
            "Replaced enrollment of voice \(voiceID, privacy: .public): \(old.count, privacy: .public) old clip(s) -> \(written.count, privacy: .public) new")
        return written
    }

    /// Rebuilds every (or, when `ids` is given, only those) voice's `embedding` by re-embedding
    /// its raw enrollment clips and averaging the results - scheduled when the stored
    /// `embeddingModel` differs from `currentModel` (library load, library-file import). A no-op
    /// when the stamp already matches or is unset. A voice WITHOUT enrollment clips keeps its
    /// stale fingerprint (with a warning) - nothing else can regenerate it. If the embedder is
    /// unavailable, nothing is written and the stamp is left alone, so the pass retries next
    /// launch.
    func reenrollEmbeddings(
        to currentModel: String, only ids: [String]? = nil,
        embed: @escaping ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async {
        guard needsReenrollment(to: currentModel) else { return }
        let targets = voices.filter { !$0.enrollmentClips.isEmpty && (ids?.contains($0.id) ?? true) }
        for id in ids ?? [] where voice(for: id)?.enrollmentClips.isEmpty != false {
            logger.warning(
                "Re-enrollment: voice \(id, privacy: .public) has no enrollment clips - keeping its existing embedding (cannot regenerate).")
        }
        guard !targets.isEmpty else {
            embeddingModel = currentModel
            save()
            return
        }

        var reembedded = 0
        for voice in targets {
            var embeddings: [[Float]] = []
            for clip in voice.enrollmentClips {
                guard let samples = Self.readClipSamples(at: clipURL(for: clip.fileName)), !samples.isEmpty,
                    let vector = await embed(samples)
                else { continue }
                embeddings.append(vector)
            }
            guard !embeddings.isEmpty else {
                logger.warning(
                    "Re-enrollment: voice \(voice.id, privacy: .public) could not be re-embedded - keeping its existing embedding.")
                continue
            }
            var averaged: [Float] = []
            for (count, vector) in embeddings.enumerated() {
                averaged = SpeakerMatching.averaging(existing: averaged, count: count, new: vector)
            }
            guard let index = voices.firstIndex(where: { $0.id == voice.id }) else { continue }
            voices[index].embedding = averaged
            voices[index].recentMatchDistances = nil
            reembedded += 1
            logger.notice("Re-enrollment: regenerated embedding for voice \(voice.id, privacy: .public) from \(embeddings.count, privacy: .public) clip(s).")
        }

        // Stamp only when every clip-carrying voice made it through - otherwise (embedder
        // unavailable, clips unreadable) leave the old stamp so the pass retries next launch.
        guard reembedded == targets.count else {
            logger.warning(
                "Re-enrollment incomplete: \(reembedded, privacy: .public) of \(targets.count, privacy: .public) voice(s) regenerated - will retry.")
            return
        }
        embeddingModel = currentModel
        save()
        logger.notice(
            "Re-enrollment complete: \(reembedded, privacy: .public) voice(s) regenerated for model \(currentModel, privacy: .public).")
    }

    /// Rebuilds ONE voice's embedding from its raw enrollment clips (the same running average
    /// `reenrollEmbeddings`' per-voice pass produces) WITHOUT touching the model stamp - the
    /// final step of "Build Samples From This Transcript", where fresh clips just landed and the
    /// fingerprint should reflect all of them. A no-op when the voice has no clips or none of
    /// them yields an embedding.
    func reembed(
        id: String,
        embed: @escaping ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async {
        guard let index = voices.firstIndex(where: { $0.id == id }), !voices[index].enrollmentClips.isEmpty else {
            return
        }
        var averaged: [Float] = []
        var count = 0
        for clip in voices[index].enrollmentClips {
            guard let samples = Self.readClipSamples(at: clipURL(for: clip.fileName)), !samples.isEmpty,
                let vector = await embed(samples)
            else { continue }
            averaged = SpeakerMatching.averaging(existing: averaged, count: count, new: vector)
            count += 1
        }
        guard count > 0 else { return }
        voices[index].embedding = averaged
        voices[index].embeddingCount = count
        voices[index].recentMatchDistances = nil
        save()
        logger.notice("Re-embedded voice \(id, privacy: .public) from \(count, privacy: .public) clip(s).")
    }

    func rename(id: String, to name: String?) {
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        voices[index].name = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        save()
    }

    /// Flags `id` as "this is me" - the mic speaker Meeting Capture's in-person mode renders under
    /// that voice's name ("Me" while it has none - see `meDisplayName`) instead of a
    /// name/session id (see `MeetingMicSpeakerMapper`). Exclusive: there is only one user, so
    /// flagging a voice clears the flag from every other one.
    func setIsMe(id: String, isMe: Bool) {
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        if isMe {
            for i in voices.indices { voices[i].isMe = voices[i].id == id }
        } else {
            voices[index].isMe = false
        }
        save()
    }

    /// Merges `sourceID` into `targetID` in the library only - callers (see
    /// `SpeakerLibraryService`) are responsible for remapping every meeting record's turns from
    /// `sourceID` to `targetID` and re-rendering their text.
    func merge(sourceID: String, intoTargetID targetID: String) {
        guard sourceID != targetID, let sourceIndex = voices.firstIndex(where: { $0.id == sourceID }),
            let targetIndex = voices.firstIndex(where: { $0.id == targetID })
        else { return }
        var merged = SpeakerMatching.merge(source: voices[sourceIndex], into: voices[targetIndex])
        // The union's budget overflow (and the source's losing side) translates into files to
        // delete: everything either side referenced that the enforced list no longer keeps.
        let (kept, _) = SpeakerEnrollment.enforceBudget(on: merged.enrollmentClips)
        let keptNames = Set(kept.map(\.fileName))
        let priorNames =
            Set(voices[targetIndex].enrollmentClips.map(\.fileName) + voices[sourceIndex].enrollmentClips.map(\.fileName))
        for fileName in priorNames.subtracting(keptNames) {
            try? FileManager.default.removeItem(at: clipURL(for: fileName))
        }
        merged.enrollmentClips = kept
        // The merge unioned the preview NAMES (`SpeakerMatching.merge`), so only the merged-away
        // voice's preview files the survivor's list no longer references are deleted here -
        // deleting them all used to leave the survivor listing dead file names (dangling sample
        // buttons, and an export/import cycle later "resurrecting" them under whoever claimed
        // the name next - one of the crossed-samples roots).
        let keptPreviewNames = Set(merged.sampleClipFileNames)
        for fileName in voices[sourceIndex].sampleClipFileNames where !keptPreviewNames.contains(fileName) {
            try? FileManager.default.removeItem(at: clipURL(for: fileName))
        }
        voices[targetIndex] = merged
        voices.remove(at: sourceIndex)
        save()
    }

    /// Drops one enrollment clip from the Speakers pane's per-clip audit (play, then keep or
    /// prune - leaving a clip in place IS the confirm, there is no separate flag): removes the
    /// entry from `enrollmentClips`, drops the name from `sampleClipFileNames` if it was also a
    /// preview, deletes the wav, then re-embeds the voice from whatever clips remain. A voice
    /// left with none keeps its stale embedding (see `reembed`'s no-op) - same as any other
    /// clip-less voice.
    func removeEnrollmentClip(
        fileName: String, voiceID: String,
        embed: @escaping ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async {
        guard let index = voices.firstIndex(where: { $0.id == voiceID }) else { return }
        voices[index].enrollmentClips.removeAll { $0.fileName == fileName }
        voices[index].sampleClipFileNames.removeAll { $0 == fileName }
        try? FileManager.default.removeItem(at: clipURL(for: fileName))
        save()
        logger.notice("Removed enrollment clip \(fileName, privacy: .public) from voice \(voiceID, privacy: .public).")
        await reembed(id: voiceID, embed: embed)
    }

    func delete(id: String) {
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        deleteClips(for: voices[index])
        voices.remove(at: index)
        save()
    }

    /// Bulk cleanup behind the Speakers pane's "Delete Unnamed" button: deletes EVERY voice with
    /// no name that is not flagged "me" (the husk purge's survivors - unnamed voices kept because
    /// they still carry clips or embeddings), together with its wavs; named voices and the "me"
    /// voice stay even when unnamed. Returns the deleted ids so the caller
    /// (`SpeakerLibraryService`) can remap meeting turns off them.
    @discardableResult
    func deleteUnnamed() -> [String] {
        let ids = voices.filter { $0.name == nil && !$0.isMe }.map(\.id)
        for id in ids { delete(id: id) }
        return ids
    }

    /// Merges voices from a settings backup (see `SpeakerVoiceBackup`) into the library: a voice
    /// whose id already exists here stays local - its embedding, clips and meeting history are
    /// kept, only a missing name is adopted, and a backed-up "me" flag adopts onto the local
    /// voice under `setIsMe`'s exclusivity; anything else registers as a new voice (no clips, no
    /// meetings - backups don't carry them). Import tolerance only: settings backups stopped
    /// CARRYING this section when the speaker library got its own export
    /// (see `SpeakerLibraryBackup`).
    func mergeImported(voices imported: [SpeakerVoiceBackup]) {
        guard !imported.isEmpty else { return }
        for backup in imported {
            if let index = voices.firstIndex(where: { $0.id == backup.id }) {
                if voices[index].name == nil { voices[index].name = backup.name }
                if backup.isMe, !voices[index].isMe { setIsMe(id: backup.id, isMe: true) }
            } else {
                voices.append(
                    SpeakerVoice(
                        id: backup.id, name: backup.name, embedding: backup.embedding,
                        embeddingCount: backup.embeddingCount, sampleClipFileNames: [],
                        firstHeard: backup.firstHeard, lastHeard: backup.lastHeard, meetingIDs: [],
                        isMe: backup.isMe))
                if backup.isMe {
                    for i in voices.indices where voices[i].id != backup.id { voices[i].isMe = false }
                }
            }
        }
        save()
    }

    func deleteAll() {
        for voice in voices { deleteClips(for: voice) }
        voices.removeAll()
        save()
    }

    /// Inserts a fully-formed voice arriving from a speaker-library import
    /// (see `SpeakerLibraryBackup.merge`), enforcing the enrollment budget on whatever clips it
    /// brought (files the budget evicts are deleted here).
    func registerImported(_ voice: SpeakerVoice) {
        var voice = voice
        let (kept, evicted) = SpeakerEnrollment.enforceBudget(on: voice.enrollmentClips)
        for clip in evicted {
            try? FileManager.default.removeItem(at: clipURL(for: clip.fileName))
        }
        voice.enrollmentClips = kept
        voices.removeAll { $0.id == voice.id }
        voices.append(voice)
        if voice.isMe {
            for i in voices.indices where voices[i].id != voice.id { voices[i].isMe = false }
        }
        save()
    }

    func clipURL(for fileName: String) -> URL { Self.clipsDirectory.appendingPathComponent(fileName) }

    /// Rejections are expected in bursts (a run of tiny interjections) - one .notice per session
    /// at most keeps the log readable.
    private static var didLogIntakeFloorRejection = false
    private func logIntakeFloorRejection(_ samples: [Int16], voiceID: String) {
        guard !Self.didLogIntakeFloorRejection else { return }
        Self.didLogIntakeFloorRejection = true
        logger.notice(
            "Skipped a \(samples.count, privacy: .public)-sample clip for voice \(voiceID, privacy: .public): below the enrollment intake floor.")
    }

    private func deleteClips(for voice: SpeakerVoice) {
        deletePreviewClips(for: voice)
        for clip in voice.enrollmentClips {
            try? FileManager.default.removeItem(at: clipURL(for: clip.fileName))
        }
    }

    private func deletePreviewClips(for voice: SpeakerVoice) {
        for fileName in voice.sampleClipFileNames {
            try? FileManager.default.removeItem(at: clipURL(for: fileName))
        }
    }

    private func saveClip(_ samples: [Int16], voiceID: String, index: Int) -> String? {
        let fileName = "\(voiceID)-\(index).wav"
        do {
            try FileManager.default.createDirectory(at: Self.clipsDirectory, withIntermediateDirectories: true)
            try MeetingAudioCapture.writeWAV(samples, to: clipURL(for: fileName))
            return fileName
        } catch {
            logger.error("Failed to save speaker sample clip: \(error, privacy: .public)")
            return nil
        }
    }

    /// Reads a saved clip's raw 16 kHz mono samples back - the re-enrollment pass's input.
    static func readClipSamples(at url: URL) -> [Int16]? {
        guard let file = try? AVAudioFile(forReading: url),
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { return nil }
        do { try file.read(into: buffer) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        return (0..<Int(buffer.frameLength)).map { Int16(clamping: lrintf(channel[$0] * 32_767)) }
    }
}
