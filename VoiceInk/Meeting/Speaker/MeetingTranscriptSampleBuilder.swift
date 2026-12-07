import Foundation
import os

/// "Build Samples From This Transcript": slices every speaker's turns straight out of the note's
/// audio (via the persisted turn spans) and files them as that speaker's library voice's
/// enrollment samples - the one action that rebuilds a clean corpus from a CORRECTED transcript
/// (an annotated interview becomes the voice's sample soundbites). Every distinct span label
/// routes to exactly one voice:
/// - the "Me" label -> the library's `isMe` voice (registered and flagged when absent),
/// - a named label -> the voice carrying that name (registered and named when absent),
/// - a raw `spk-` id label -> the voice with that id (registered under it when absent).
/// The action is a REBUILD: each speaker's best clips (intake floor + keep-score, within the
/// per-voice budget) REPLACE the voice's enrollment set, and the voice is re-embedded from them. Channel handling matches the correction path: a span's own channel, with a
/// mic-silent slice falling back to the system channel (imported audio keeps the mic silent).
@MainActor
enum MeetingTranscriptSampleBuilder {
    /// Per-speaker tally for the result line: how many of that speaker's turns became enrollment
    /// samples and how much audio they hold.
    struct SpeakerReport: Equatable {
        let label: String
        let voiceID: String
        let clipsFiled: Int
        let seconds: Double
    }

    /// Why a build produced no speakers.
    enum Failure: Equatable {
        case audioUnreadable
        case noTurnLongEnough
        case embedderUnavailable
    }

    struct Report: Equatable {
        var speakers: [SpeakerReport] = []
        var failure: Failure?
    }

    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "MeetingSpeakerIdentifier")

    static func buildSamples(
        spans: [TurnSpan], audioURL: URL?, library: SpeakerLibraryStore, meetingID: UUID,
        embed: @escaping ([Int16]) async -> [Float]? = { await MeetingSpeakerEmbedder.shared.embedding(for: $0) }
    ) async -> Report {
        guard let audioURL else {
            logger.notice("Build samples: no audio file - audioUnreadable")
            return Report(failure: .audioUnreadable)
        }
        var tempURL: URL?
        defer { if let tempURL { try? FileManager.default.removeItem(at: tempURL) } }
        let channels: (mic: [Int16], system: [Int16])
        if let native = try? MeetingRecordingWriter.readChannels(from: audioURL) {
            channels = native
        } else if let decoded = try? MeetingRecordingTranscriber.systemOnlyStereoWAV(from: audioURL) {
            tempURL = decoded
            guard let imported = try? MeetingRecordingWriter.readChannels(from: decoded) else {
                logger.notice("Build samples: decoded audio unreadable - audioUnreadable")
                return Report(failure: .audioUnreadable)
            }
            channels = imported
        } else {
            logger.notice("Build samples: audio unreadable - audioUnreadable")
            return Report(failure: .audioUnreadable)
        }

        // Group the spans by label, first-seen order preserved (the report reads in transcript order).
        var order: [String] = []
        var byLabel: [String: [TurnSpan]] = [:]
        for span in spans {
            if byLabel[span.speakerLabel] == nil { order.append(span.speakerLabel) }
            byLabel[span.speakerLabel, default: []].append(span)
        }

        let base = Date()
        var report: [SpeakerReport] = []
        var unresolved = false
        for label in order {
            var candidates: [(samples: [Int16], recordedAt: Date)] = []
            var cut = 0
            for span in byLabel[label] ?? [] {
                guard let clip = slice(span, channels: channels) else { continue }
                cut += 1
                if SpeakerEnrollment.meetsIntakeFloor(clip) {
                    candidates.append((clip, base.addingTimeInterval(span.startSeconds)))
                }
            }
            guard !candidates.isEmpty else {
                logger.notice("Build samples \(label, privacy: .public): cut \(cut, privacy: .public), passed floor 0, filed 0")
                continue
            }
            // Best clips within the budget by the standard keep-score; the placeholder file name
            // maps each kept metadata entry back to its samples.
            let metadata = candidates.enumerated().map { offset, candidate in
                SpeakerVoice.EnrollmentClip(
                    fileName: "c\(offset)", sampleCount: candidate.samples.count,
                    rms: SpeakerEnrollment.rms(candidate.samples), recordedAt: candidate.recordedAt)
            }
            let kept = SpeakerEnrollment.enforceBudget(on: metadata).kept
            let selected = kept.compactMap { meta in Int(meta.fileName.dropFirst()).map { candidates[$0] } }
            guard let first = selected.first else { continue }
            let (voiceID, _) = await resolveVoice(
                label: label, clip: first.samples, library: library, meetingID: meetingID, embed: embed)
            guard let voiceID else {
                unresolved = true
                logger.notice(
                    "Build samples \(label, privacy: .public): cut \(cut, privacy: .public), passed floor \(candidates.count, privacy: .public), filed 0 (no voice - embedder unavailable)")
                continue
            }
            guard library.replaceEnrollment(voiceID: voiceID, clips: selected) != nil else {
                logger.notice(
                    "Build samples \(label, privacy: .public): cut \(cut, privacy: .public), passed floor \(candidates.count, privacy: .public), filed 0 (write failed)")
                continue
            }
            await library.reembed(id: voiceID, embed: embed)
            let samples = selected.reduce(0) { $0 + $1.samples.count }
            logger.notice(
                "Build samples \(label, privacy: .public): cut \(cut, privacy: .public), passed floor \(candidates.count, privacy: .public), filed \(selected.count, privacy: .public)")
            report.append(
                SpeakerReport(
                    label: label, voiceID: voiceID, clipsFiled: selected.count,
                    seconds: Double(samples) / Double(MeetingVAD.sampleRate)))
        }
        if report.isEmpty {
            let failure: Failure = unresolved ? .embedderUnavailable : .noTurnLongEnough
            logger.notice("Build samples: no speakers filed - \(String(describing: failure), privacy: .public)")
            return Report(failure: failure)
        }
        return Report(speakers: report)
    }

    /// The voice `label`'s samples file into (see the enum doc for the routing rules). Uses the
    /// FIRST clip to register a missing voice (registering IS its first sample); returns
    /// `registeredFresh` for a voice it just registered - that clip is already filed, so the
    /// caller must not enroll it again. `(nil, false)` when no voice exists and even that clip
    /// cannot produce an embedding to register from.
    private static func resolveVoice(
        label: String, clip: [Int16], library: SpeakerLibraryStore, meetingID: UUID,
        embed: ([Int16]) async -> [Float]?
    ) async -> (id: String?, registeredFresh: Bool) {
        let meLabel = MeetingSpeakerTranscriptRenderer.meLabel
        if label == meLabel, let me = library.meVoice { return (me.id, false) }
        if label != meLabel, let named = library.voices.first(where: { $0.name == label }) { return (named.id, false) }
        if TurnSpanLocator.isUnnamedSpeakerID(label), library.voice(for: label) != nil { return (label, false) }

        guard let embedding = await embed(clip) else { return (nil, false) }
        let voice = library.registerVoice(
            embedding: embedding, clipSamples: clip, meetingID: meetingID,
            preferredID: TurnSpanLocator.isUnnamedSpeakerID(label) ? label : nil)
        if label == meLabel {
            library.setIsMe(id: voice.id, isMe: true)
        } else if !TurnSpanLocator.isUnnamedSpeakerID(label) {
            library.rename(id: voice.id, to: label)
        }
        return (voice.id, true)
    }

    /// One span's audio out of the preloaded stereo channels: the span's own channel (per its
    /// tag), capped at the enrollment per-clip ceiling. A mic slice that is all zeros falls back
    /// to the system channel - imported audio keeps the mic channel silent. nil when the span
    /// addresses nothing usable.
    private static func slice(
        _ span: TurnSpan, channels: (mic: [Int16], system: [Int16])
    ) -> [Int16]? {
        let start = Int((span.startSeconds * MeetingVAD.sampleRate).rounded())
        let end = Int((span.endSeconds * MeetingVAD.sampleRate).rounded())
        func cut(_ channel: [Int16]) -> [Int16]? {
            guard start >= 0, start < end else { return nil }
            let upper = min(min(end, channel.count), start + SpeakerEnrollment.maxClipSamples)
            guard start < upper else { return nil }
            return Array(channel[start..<upper])
        }
        guard var samples = cut(span.channel == "mic" ? channels.mic : channels.system) else { return nil }
        if span.channel == "mic", samples.allSatisfy({ $0 == 0 }) {
            samples = cut(channels.system) ?? []
        }
        return samples.isEmpty ? nil : samples
    }
}
