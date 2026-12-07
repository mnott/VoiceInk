import AVFoundation
import Foundation
import SwiftData
import Testing

@testable import VoiceInk

extension SharedSpeakerLibrarySuites {
/// Speaker identification for ANY imported file, not just native meeting recordings: the mono
/// downmix entry (`MeetingRecordingTranscriber.systemOnlyStereoWAV`) must decode formats
/// `MeetingRecordingWriter.ChannelReader` cannot read (m4a/aac, mono wav) into the writer's own
/// stereo layout - silent mic, downmix on the system channel - and the "Identify Speakers" gate
/// must offer the action on any History entry with audio, exactly when the diarization model is
/// on disk. The full end-to-end run over a real mixed-room recording is env-gated
/// (`MEETING_ANY=1`, `MEETING_ANY_IN` pointing at the file, `MEETING_OUT` for the transcript)
/// and exempt from the 60 s per-test cap, like `MeetingWAVReaderTests`' `MEETING_FULL`.
@MainActor
struct MeetingImportedAudioTests {
    /// A short AAC/m4a: 48 kHz mono, 220 Hz sine - written via `AVAudioFile`, no repo binaries.
    private static func writeTestM4A() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("imported-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        let samples = buffer.floatChannelData![0]
        for i in 0..<Int(buffer.frameCapacity) {
            samples[i] = Float(0.25 * sin(2.0 * .pi * 220.0 * Double(i) / 48_000.0))
        }
        buffer.frameLength = buffer.frameCapacity
        for _ in 0..<3 { try file.write(from: buffer) }  // 3 s
        return url
    }

    /// A plain mono 16 kHz PCM wav with known Int16 values (no resampling needed on decode).
    private static func writeTestMonoWAV(samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("imported-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        let out = buffer.floatChannelData![0]
        for (i, sample) in samples.enumerated() { out[i] = Float(sample) / 32768.0 }
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
        return url
    }

    @Test func m4aDecodesToSystemChannelWithSilentMic() throws {
        let source = try Self.writeTestM4A()
        defer { try? FileManager.default.removeItem(at: source) }

        let stereo = try MeetingRecordingTranscriber.systemOnlyStereoWAV(from: source)
        defer { try? FileManager.default.removeItem(at: stereo) }

        let layout = try MeetingRecordingWriter.parseWAVLayout(from: stereo)
        let channels = try MeetingRecordingWriter.readChannels(from: stereo)
        #expect(channels.system.count == layout.dataByteCount / 4)
        // AAC priming/padding shifts length a few hundred samples either way.
        #expect(abs(channels.system.count - 3 * 16_000) < 2_000, "3 s at 48 kHz must land near 3 s at 16 kHz")

        let systemRMS = MeetingVAD.rms(channels.system[...])
        #expect(systemRMS > MeetingVAD.absoluteFloor, "the sine must survive the decode")
        #expect(MeetingVAD.rms(channels.mic[...]) == 0, "the mic channel must stay the silent one")
        #expect(MeetingVAD.regions(for: channels.system).count >= 1, "the decoded channel must be VAD-usable")
    }

    @Test func monoWAVDecodesSampleAccurately() throws {
        let original: [Int16] = (0..<4_000).map { Int16((Int16($0) % 800) - 400) }  // ~0.25 s sweep-ish ramp
        let source = try Self.writeTestMonoWAV(samples: original)
        defer { try? FileManager.default.removeItem(at: source) }

        let stereo = try MeetingRecordingTranscriber.systemOnlyStereoWAV(from: source)
        defer { try? FileManager.default.removeItem(at: stereo) }

        let channels = try MeetingRecordingWriter.readChannels(from: stereo)
        #expect(channels.system.count == original.count, "16 kHz to 16 kHz must not lose or add frames")
        #expect(channels.mic.allSatisfy { $0 == 0 })
        let maxDelta = zip(channels.system, original).map { abs($0 - $1) }.max() ?? Int16.max
        #expect(maxDelta <= 2, "float roundtrip must stay sample-exact (max delta \(maxDelta))")
    }

    @Test func canReuseExistingTurns() {
        #expect(!AudioTranscriptionService.canReuseExistingTurns(nil))
        #expect(!AudioTranscriptionService.canReuseExistingTurns([]))

        let undiarized = MeetingTurnRecord(isMe: false, diarizedSlot: nil, speakerID: nil, start: 0, end: 100, text: "hi")
        #expect(!AudioTranscriptionService.canReuseExistingTurns([undiarized]))

        let diarized = MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: "spk-abcd", start: 0, end: 100, text: "hi")
        #expect(AudioTranscriptionService.canReuseExistingTurns([undiarized, diarized]))
    }

    @Test func strippingStaleSpeakerIDsClearsNonMeIDsOnly() {
        let stale = MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: "spk-abcd", start: 0, end: 100, text: "hi")
        let me = MeetingTurnRecord(isMe: true, diarizedSlot: nil, speakerID: "spk-me", start: 100, end: 200, text: "hey")
        let alreadyNil = MeetingTurnRecord(isMe: false, diarizedSlot: 1, speakerID: nil, start: 200, end: 300, text: "yo")

        let cleared = AudioTranscriptionService.strippingStaleSpeakerIDs([stale, me, alreadyNil])

        #expect(cleared[0].speakerID == nil)
        #expect(cleared[0].text == stale.text)
        #expect(cleared[0].diarizedKey == stale.diarizedKey)
        #expect(cleared[1].speakerID == "spk-me", "isMe turns keep their id")
        #expect(cleared[1].text == me.text)
        #expect(cleared[2].speakerID == nil)
    }

    @Test func identifySpeakersGateRequiresAudioFileAndModel() throws {
        let existing = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString).wav")
        FileManager.default.createFile(atPath: existing.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: existing) }

        #expect(!isIdentifySpeakersAvailable(audioFileExists: false), "no audio file - never offered")
        #expect(
            isIdentifySpeakersAvailable(audioFileExists: true) == MeetingDiarizationModels.isDownloaded,
            "audio file - offered exactly when the diarization model is on disk")
    }

    // MARK: - Full end-to-end over a real recording (env MEETING_ANY=1, MEETING_ANY_IN, MEETING_OUT)

    /// The production imported-file path (`AudioTranscriptionService.identifySpeakersInImportedAudio`:
    /// mono downmix -> `MeetingRecordingTranscriber` -> `MeetingSpeakerIdentifier` -> renderer) run
    /// over a real mixed-room recording. Minutes of real ASR - run with its own long timeout.
    @Test func importedFileRendersSpeakerLabelledTranscript() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MEETING_ANY"] == "1",
            let path = env["MEETING_ANY_IN"],
            FileManager.default.fileExists(atPath: path)
        else {
            try? "MEETING_ANY=\(env["MEETING_ANY"] ?? "nil") MEETING_ANY_IN=\(env["MEETING_ANY_IN"] ?? "nil")"
                .write(toFile: "/tmp/vi-any-skip.txt", atomically: true, encoding: .utf8)
            return
        }

        func trace(_ s: String) {
            print(s)
            let old = (try? String(contentsOfFile: "/tmp/vi-any-trace.txt", encoding: .utf8)) ?? ""
            try? (old + s + "\n").write(toFile: "/tmp/vi-any-trace.txt", atomically: true, encoding: .utf8)
        }
        try? "".write(toFile: "/tmp/vi-any-trace.txt", atomically: true, encoding: .utf8)
        trace("imported e2e started: \(path)")

        guard MeetingDiarizationModels.isDownloaded else {
            trace("SKIP: diarization model not downloaded - graceful, not a failure")
            return
        }

        let modelsDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.prakashjoshipax.VoiceInk")
            .appendingPathComponent("WhisperModels", isDirectory: true)
        let provider = WhisperModelManager(modelsDirectory: modelsDirectory)
        provider.loadAvailableModels()
        guard let modelFile = provider.availableModels.first else {
            trace("SKIP: no downloaded whisper model")
            return
        }
        let model = WhisperModel(
            name: modelFile.name, displayName: modelFile.name, size: "",
            supportedLanguages: ["de": "German", "en": "English"], description: "", speed: 0, accuracy: 0, ramUsage: 0)

        let modelContext = ModelContext(
            try ModelContainer(for: Transcription.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let registry = TranscriptionServiceRegistry(
            modelProvider: provider, modelsDirectory: modelsDirectory, modelContext: modelContext)
        let service = AudioTranscriptionService(
            modelContext: modelContext, serviceRegistry: registry, enhancementService: nil)

        let url = URL(fileURLWithPath: path)
        let labelled = try await service.identifySpeakersInImportedAudio(
            from: url, using: model, meetingID: UUID(), library: SpeakerLibraryStore.shared)
        let transcript = MeetingSpeakerTranscriptRenderer.render(labelled) { SpeakerLibraryStore.shared.name(for: $0) }

        let speakers = Set(labelled.compactMap(\.speakerID))
        let named = Set(labelled.compactMap(\.speakerID)).map { SpeakerLibraryStore.shared.name(for: $0) ?? $0 }
        trace("turns: \(labelled.count), distinct speaker ids: \(speakers.count) \(named.sorted())")
        for turn in labelled.prefix(3) {
            let name = turn.speakerID.flatMap { SpeakerLibraryStore.shared.name(for: $0) } ?? turn.speakerID ?? "Others"
            trace("turn: [\(name)] \(turn.text.prefix(120))")
        }

        let outPath = env["MEETING_OUT"] ?? "/tmp/vi-imported-transcript.txt"
        try transcript.write(toFile: outPath, atomically: true, encoding: .utf8)
        try """
            turns: \(labelled.count)
            speakers: \(speakers.count) \(named.sorted())
            model: \(modelFile.name)
            """
            .write(toFile: outPath + ".report", atomically: true, encoding: .utf8)

        #expect(!labelled.isEmpty, "the recording must produce turns")
        #expect(!transcript.isEmpty, "the recording must produce a transcript")
        #expect(speakers.count >= 2, "a mixed-room recording must yield at least 2 distinct speakers")

        // Re-running "Identify Speakers" on an already-diarized note must reuse `labelled` as-is
        // (no re-transcription): identical text, same turn count, speaker ids still assigned.
        trace("reuse pass starting")
        let reused = try await service.identifySpeakersInImportedAudio(
            from: url, using: model, previousTurns: labelled, meetingID: UUID(), library: SpeakerLibraryStore.shared)
        #expect(reused.count == labelled.count, "reuse must not add or drop turns")
        #expect(
            reused.map(\.text) == labelled.map(\.text),
            "reuse must preserve the original text exactly - no re-ASR")
        #expect(!reused.compactMap(\.speakerID).isEmpty, "reuse must still assign speaker ids")
        trace("reuse pass: turns \(reused.count), speaker ids \(Set(reused.compactMap(\.speakerID)).count)")
    }
}
}
