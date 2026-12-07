import Foundation

/// One remembered voice in the local speaker library (see `Notes/speaker-library-spec.md`).
/// `embedding` is a running average over every confirmed match, `embeddingCount` its sample count
/// - see `SpeakerMatching.averaging`. `sampleClipFileNames` are relative to
/// `SpeakerLibraryStore.clipsDirectory`. `enrollmentClips` are the raw model-independent samples
/// the voice's fingerprint can be REGENERATED from (see `SpeakerEnrollment`'s budget and
/// `SpeakerLibraryStore.reenrollEmbeddings`) - deliberately kept separate from the preview clips,
/// which are for human ears only.
struct SpeakerVoice: Codable, Identifiable, Equatable {
    /// One enrollment sample: the file plus the metadata the eviction policy scores without
    /// re-reading audio (see `SpeakerEnrollment.enforceBudget`).
    struct EnrollmentClip: Codable, Equatable {
        let fileName: String
        let sampleCount: Int
        let rms: Float
        let recordedAt: Date
    }

    var id: String
    var name: String?
    var embedding: [Float]
    var embeddingCount: Int
    var sampleClipFileNames: [String]
    var firstHeard: Date
    var lastHeard: Date
    var meetingIDs: [UUID]
    /// Raw 16 kHz mono samples kept under `SpeakerLibraryStore.clipsDirectory`, bounded by
    /// `SpeakerEnrollment` (max 24 clips / 10 min per voice) - the source a re-embedding pass
    /// averages when the embedding model changes.
    var enrollmentClips: [EnrollmentClip]
    /// Whether this voice is flagged as the user's own - set once, from Settings -> Speakers or
    /// Identify Speakers ("This is me"), so Meeting Capture's in-person mode can tell which
    /// diarized mic speaker is the user instead of guessing from who talks most (see
    /// `MeetingMicSpeakerMapper`). At most one voice is ever flagged - see
    /// `SpeakerLibraryStore.setIsMe`.
    var isMe: Bool
    /// Rolling window of at most 5 most-recent match distances (`1 - similarity`, see
    /// `SpeakerMatching.bestMatch`) - lets the Speakers pane flag a voice whose recent matches sit
    /// increasingly far from its stored fingerprint (see `isDrifting`) without over-reacting to a
    /// single weak match. `nil` for a voice with fewer than one recorded match, or right after its
    /// fingerprint is rebuilt (`SpeakerLibraryStore.reembed`/`reenrollEmbeddings` reset it to nil -
    /// a rebuilt fingerprint starts its drift history over).
    var recentMatchDistances: [Float]?

    var meetingsCount: Int { meetingIDs.count }

    /// True once at least 3 recent match distances (see `recentMatchDistances`) average at or
    /// above 80% of `SpeakerMatching.matchThreshold` (0.55) - i.e. recent matches are consistently
    /// close to the cutoff that would have registered a brand-new voice instead, a signal this
    /// voice's stored fingerprint may no longer represent it well.
    var isDrifting: Bool {
        guard let recentMatchDistances, recentMatchDistances.count >= 3 else { return false }
        let mean = recentMatchDistances.reduce(0, +) / Float(recentMatchDistances.count)
        return mean >= 0.8 * SpeakerMatching.matchThreshold
    }

    /// Appends one match distance to the rolling window, keeping only the last 5.
    mutating func recordMatchDistance(_ distance: Float) {
        var distances = recentMatchDistances ?? []
        distances.append(distance)
        if distances.count > 5 { distances.removeFirst(distances.count - 5) }
        recentMatchDistances = distances
    }

    /// The enrollment samples' file names - the shape a speaker-library export carries (see
    /// `SpeakerLibraryBackup`).
    var enrollmentClipFileNames: [String] { enrollmentClips.map(\.fileName) }

    /// The Speakers pane's play buttons render this: enrollment clips ARE the corpus, previews
    /// only cover the legacy capture path, so previews only add file names the corpus lacks.
    var playableClipFileNames: [String] {
        let enrollmentNames = enrollmentClipFileNames
        let enrollmentSet = Set(enrollmentNames)
        return enrollmentNames + sampleClipFileNames.filter { !enrollmentSet.contains($0) }
    }

    /// Total duration of the enrollment corpus - previews carry no sample-count metadata so they
    /// are excluded, matching `SpeakerEnrollment.sampleRate` (16 kHz).
    var enrollmentSeconds: Double {
        Double(enrollmentClips.reduce(0) { $0 + $1.sampleCount }) / Double(SpeakerEnrollment.sampleRate)
    }

    init(
        id: String, name: String?, embedding: [Float], embeddingCount: Int, sampleClipFileNames: [String],
        firstHeard: Date, lastHeard: Date, meetingIDs: [UUID], isMe: Bool = false,
        enrollmentClips: [EnrollmentClip] = [], recentMatchDistances: [Float]? = nil
    ) {
        self.id = id
        self.name = name
        self.embedding = embedding
        self.embeddingCount = embeddingCount
        self.sampleClipFileNames = sampleClipFileNames
        self.firstHeard = firstHeard
        self.lastHeard = lastHeard
        self.meetingIDs = meetingIDs
        self.isMe = isMe
        self.enrollmentClips = enrollmentClips
        self.recentMatchDistances = recentMatchDistances
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, embedding, embeddingCount, sampleClipFileNames, firstHeard, lastHeard, meetingIDs, isMe,
            enrollmentClips, recentMatchDistances
    }

    /// Custom decoding only to default `isMe` to `false` for a library saved before this flag
    /// existed - synthesized `Decodable` would otherwise fail on the missing key.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        embedding = try container.decode([Float].self, forKey: .embedding)
        embeddingCount = try container.decode(Int.self, forKey: .embeddingCount)
        sampleClipFileNames = try container.decode([String].self, forKey: .sampleClipFileNames)
        firstHeard = try container.decode(Date.self, forKey: .firstHeard)
        lastHeard = try container.decode(Date.self, forKey: .lastHeard)
        meetingIDs = try container.decode([UUID].self, forKey: .meetingIDs)
        isMe = try container.decodeIfPresent(Bool.self, forKey: .isMe) ?? false
        enrollmentClips = try container.decodeIfPresent([EnrollmentClip].self, forKey: .enrollmentClips) ?? []
        recentMatchDistances = try container.decodeIfPresent([Float].self, forKey: .recentMatchDistances)
    }
}

/// Pure (no file I/O) matching/merge/id-generation logic - the part of the speaker library that is
/// unit-testable with synthetic embeddings.
enum SpeakerMatching {
    /// Cosine similarity above which a new embedding is considered the same voice rather than a
    /// new one. Chosen conservatively (favouring a spurious new voice over silently merging two
    /// different people) since a wrong merge is much more disruptive to fix than an extra unnamed
    /// entry - ponytail: not yet tuned against real recordings; expose as a Settings slider if the
    /// fixed value proves wrong for some voices/hardware in practice.
    static let matchThreshold: Float = 0.55

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        guard normA > 0, normB > 0 else { return 0 }
        return dot / (normA.squareRoot() * normB.squareRoot())
    }

    /// The library voice whose embedding is most similar to `embedding`, if any clears
    /// `threshold` - otherwise `nil`, meaning "register a new voice".
    static func bestMatch(for embedding: [Float], in voices: [SpeakerVoice], threshold: Float = matchThreshold) -> (
        id: String, similarity: Float
    )? {
        let scored = voices.map { (id: $0.id, similarity: cosineSimilarity(embedding, $0.embedding)) }
        guard let best = scored.max(by: { $0.similarity < $1.similarity }), best.similarity >= threshold else {
            return nil
        }
        return best
    }

    /// Running average of a voice's embedding after one more confirmed-match sample.
    static func averaging(existing: [Float], count: Int, new: [Float]) -> [Float] {
        guard count > 0, existing.count == new.count else { return new }
        let total = Float(count + 1)
        return zip(existing, new).map { ($0 * Float(count) + $1) / total }
    }

    /// A new `spk-` id, 4 hex chars (extended to 5-6 only if that space is already exhausted -
    /// astronomically unlikely for a local per-user library, but checked rather than assumed).
    static func generateID(excluding existingIDs: Set<String>) -> String {
        for length in 4...6 {
            for _ in 0..<64 {
                let id = "spk-" + randomHex(length: length)
                if !existingIDs.contains(id) { return id }
            }
        }
        return "spk-" + UUID().uuidString.prefix(6).lowercased()
    }

    private static func randomHex(length: Int) -> String {
        let digits = Array("0123456789abcdef")
        return String((0..<length).map { _ in digits.randomElement()! })
    }

    /// Merges `source` into `target`, averaging their embeddings weighted by sample count and
    /// unioning their clips/meetings; `target.id`/`target.name` (falling back to `source.name` if
    /// `target` has none) survive. Callers still need to remap every turn's `speakerID` from
    /// `source.id` to `target.id` across stored meeting records - this only merges the library
    /// entries themselves.
    static func merge(source: SpeakerVoice, into target: SpeakerVoice) -> SpeakerVoice {
        let totalCount = target.embeddingCount + source.embeddingCount
        let mergedEmbedding: [Float]
        if totalCount > 0, target.embedding.count == source.embedding.count {
            mergedEmbedding = zip(target.embedding, source.embedding).map {
                ($0 * Float(target.embeddingCount) + $1 * Float(source.embeddingCount)) / Float(totalCount)
            }
        } else {
            mergedEmbedding = target.embedding
        }

        return SpeakerVoice(
            id: target.id,
            name: target.name ?? source.name,
            embedding: mergedEmbedding,
            embeddingCount: totalCount,
            sampleClipFileNames: Array((target.sampleClipFileNames + source.sampleClipFileNames).prefix(3)),
            firstHeard: min(target.firstHeard, source.firstHeard),
            lastHeard: max(target.lastHeard, source.lastHeard),
            meetingIDs: Array(Set(target.meetingIDs + source.meetingIDs)),
            isMe: target.isMe || source.isMe,
            // Raw union - the store's merge runs `SpeakerEnrollment.enforceBudget` on it and
            // deletes the files the budget evicts.
            enrollmentClips: target.enrollmentClips + source.enrollmentClips
        )
    }
}

/// The enrollment-sample budget and its eviction policy - pure, so it is unit-testable without
/// any file I/O. A voice keeps at most `maxClips` raw samples totalling `maxTotalSamples`
/// (10 minutes): when a new clip (or a merge) overflows the budget, the clip with the LOWEST keep-score
/// is evicted - shorter, quieter (RMS), and time-redundant (close to another clip's recording
/// time) clips go first - and the voice's only clip is never evicted (an over-budget single clip
/// simply stays; a voice with no samples can't regenerate its embedding).
enum SpeakerEnrollment {
    /// The generous corpus shape (24 clips / 10 min per voice): the store doubles as the
    /// operator's training corpus for a future speaker model, so samples are kept, not evicted,
    /// whenever the budget can hold them. The keep-score decides WHICH samples stay, the budget
    /// only how many.
    static let maxClips = 24
    static let sampleRate = 16_000
    static let maxTotalSamples = 600 * sampleRate
    /// One clip is saved with at most this many samples (10 s - same ceiling
    /// `MeetingSpeakerIdentifier.maxSampleClipSamples` uses), so a lone clip can never overflow
    /// the 10-minute budget on its own.
    static let maxClipSamples = 10 * sampleRate
    /// Intake floor: a clip must be at least 1.5 s (24 000 samples @16 kHz) AND non-silent
    /// (rms above 200 - the same scale as `MeetingVAD.marginAboveNoiseFloor`) to be filed as an
    /// enrollment sample. Shorter clips are interjections, quieter ones near-silence; neither
    /// carries enough voice to be worth an embedding, so they are simply not filed.
    static let minClipSamples = 24_000
    static let minClipRMS: Float = 200

    /// Whether `samples` clear the intake floor (length AND loudness - see `minClipSamples`).
    static func meetsIntakeFloor(_ samples: [Int16]) -> Bool {
        samples.count >= minClipSamples && rms(samples) > minClipRMS
    }

    /// Root-mean-square amplitude of raw PCM samples - the "clarity" half of the keep-score.
    static func rms(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + Float($1) * Float($1) }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// Higher is more worth keeping: 0.5 length + 0.3 clarity (RMS) + 0.2 time-spread (distance
    /// in recording time to the NEAREST other clip - an isolated clip covers acoustic conditions
    /// its neighbours don't). Scores are only ever compared within one candidate list.
    static func keepScore(_ clip: SpeakerVoice.EnrollmentClip, in clips: [SpeakerVoice.EnrollmentClip]) -> Float {
        let lengthN = min(1.0, Float(clip.sampleCount) / Float(maxClipSamples))
        let clarityN = min(1.0, clip.rms / 2000.0)
        let gaps = clips.filter { $0 != clip }
            .map { abs(clip.recordedAt.timeIntervalSince($0.recordedAt)) }
        let spreadN = gaps.map { min(1.0, Float($0) / 300.0) }.min() ?? 1.0
        return 0.5 * lengthN + 0.3 * clarityN + 0.2 * spreadN
    }

    /// Enforces the budget on any candidate list (a voice's clips plus one new admission, or the
    /// union a merge produced): evicts lowest-scored clips until the list fits, never below one
    /// clip. Returns the kept list and the clips whose .wav files the caller must delete.
    static func enforceBudget(on clips: [SpeakerVoice.EnrollmentClip]) -> (
        kept: [SpeakerVoice.EnrollmentClip], evicted: [SpeakerVoice.EnrollmentClip]
    ) {
        guard clips.count > 1 else { return (clips, []) }
        var kept = clips
        var evicted: [SpeakerVoice.EnrollmentClip] = []
        func totalSamples(_ list: [SpeakerVoice.EnrollmentClip]) -> Int {
            list.reduce(0) { $0 + $1.sampleCount }
        }
        while kept.count > maxClips || (totalSamples(kept) > maxTotalSamples && kept.count > 1) {
            guard
                let worst = kept.min(by: { keepScore($0, in: kept) < keepScore($1, in: kept) })
            else { break }
            kept.removeAll { $0 == worst }
            evicted.append(worst)
        }
        return (kept, evicted)
    }
}
