import AVFoundation
import Foundation

/// Turns a whole-meeting stereo recording (`MeetingRecordingWriter`'s output) into a turn-ordered,
/// speaker-labelled transcript. Used both right after `toggleMeetingCapture()` stops and by
/// re-transcription from History, so a meeting record always gets the same two-channel treatment
/// instead of a downmix.
///
/// Reads the file in small blocks and accumulates them into a super-block only cut where both
/// channels are currently silent (never mid-utterance, so a turn or an interjection never spans
/// two super-blocks); `MeetingTurnTranscriber` then runs on each super-block exactly as it does
/// on a chunk-hotkey cut. This bounds memory to a few minutes of audio at a time instead of
/// holding a whole (possibly hour-long) meeting in memory at once.
enum MeetingRecordingTranscriber {
    private static let sampleRate = MeetingVAD.sampleRate
    private static let readBlockFrames = Int(2 * sampleRate)
    private static let minSuperBlockFrames = Int(120 * sampleRate)
    // ponytail: a hard ceiling so continuous, pause-free speech still bounds memory - the rare
    // super-block cut this forces can split a turn mid-speech; raise if that shows up in practice.
    private static let maxSuperBlockFrames = Int(300 * sampleRate)
    // Comfortably above MeetingTurnBuilder's 2 s interjection tolerance and MeetingVAD's 500 ms
    // hangover, so a cut here can never land inside an in-progress region or interjection.
    private static let mutualSilenceTailFrames = Int(3 * sampleRate)

    enum ImportError: Error {
        case cannotDecode
    }

    /// Decodes any recording `AVAudioFile` can read (m4a/aac, mp3, a plain mono wav, ...) into a
    /// temporary stereo 16 kHz Int16 WAV shaped exactly like `MeetingRecordingWriter`'s output,
    /// with the recording's 16 kHz mono downmix on the system ("Others") channel and a silent
    /// mic channel - so an imported file can go through the unmodified `transcribe(stereoURL:...)`
    /// pipeline below instead of a second transcriber. The same mixdown target as
    /// `MeetingAudioCapture`'s taps (16 kHz Int16 mono); the source is decoded in ~1 s blocks
    /// (AVAudioFile + AVAudioConverter) so memory stays bounded no matter the file's length.
    ///
    /// The caller deletes the returned file when done with it (it also feeds
    /// `MeetingRecordingWriter.readChannels` for speaker-clip extraction).
    static func systemOnlyStereoWAV(from url: URL) throws -> URL {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw ImportError.cannotDecode
        }
        let source = file.processingFormat
        guard
            let mono16k = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Double(MeetingRecordingWriter.sampleRate), channels: 1,
                interleaved: true),
            let converter = AVAudioConverter(from: source, to: mono16k),
            let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 48_000),  // ~1 s at 48 kHz source rate
            // Output capacity for one full input block, resampled, with headroom.
            let output = AVAudioPCMBuffer(
                pcmFormat: mono16k,
                frameCapacity: AVAudioFrameCount((Double(input.frameCapacity) * 16000.0 / source.sampleRate).rounded(.up) + 64))
        else {
            throw ImportError.cannotDecode
        }

        let stereoURL = FileManager.default.temporaryDirectory.appendingPathComponent("imported-\(UUID().uuidString).wav")
        do {
            let writer = try MeetingRecordingWriter(url: stereoURL)
            var reachedEnd = false
            while !reachedEnd {
                // Reads the next source block on demand; AVAudioConverter may call this more than
                // once per `convert` - every block must be handed over exactly once, so the end
                // flag is set inside the block the moment a read comes up short or fails.
                let supply: AVAudioConverterInputBlock = { _, outStatus in
                    if reachedEnd { outStatus.pointee = .endOfStream; return nil }
                    input.frameLength = 0
                    do { try file.read(into: input) } catch { reachedEnd = true; outStatus.pointee = .endOfStream; return nil }
                    if input.frameLength == 0 { reachedEnd = true; outStatus.pointee = .endOfStream; return nil }
                    outStatus.pointee = .haveData
                    return input
                }
                output.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError, withInputFrom: supply)
                guard status != .error, conversionError == nil else { throw ImportError.cannotDecode }

                if output.frameLength > 0 {
                    let count = Int(output.frameLength)
                    let mono = output.int16ChannelData![0].withMemoryRebound(to: Int16.self, capacity: count) {
                        [Int16](UnsafeBufferPointer(start: $0, count: count))
                    }
                    try writer.append(mic: [Int16](repeating: 0, count: count), system: mono)
                }
                if status == .endOfStream { reachedEnd = true }
            }
            try writer.finish()
        } catch {
            try? FileManager.default.removeItem(at: stereoURL)
            throw error
        }
        return stereoURL
    }

    /// Transcribes the whole recording and returns its turns as meeting-global-sample-offset
    /// `MeetingTurnRecord`s (diarized slot set where diarization ran, `speakerID` always `nil` -
    /// see `MeetingSpeakerIdentifier` for that step). Callers render `text` themselves via
    /// `MeetingSpeakerTranscriptRenderer` once speaker identification has run.
    ///
    /// - Parameters:
    ///   - existingDiarizer: The live session's own (already-finished) system-channel diarizer,
    ///     when this is the note written right after `toggleMeetingCapture()` stops - reused
    ///     instead of a second offline-profile pass over the same audio, since the session already
    ///     ran the streaming profile continuously over the whole system channel in the same global
    ///     sample coordinates as this recording (`MeetingAudioCapture.absorbAndWrite` appends the
    ///     identical `system` samples, in the identical order, to both). `nil` for History
    ///     re-transcribe / an imported meeting file, which has no live session to reuse and falls
    ///     back to a fresh offline-profile pass, per this file's proof
    ///     (`MeetingDiarizationOfflineProofTests`) showing it labels at least as well as streaming.
    ///   - existingMicDiarizer: Same idea as `existingDiarizer` but for the mic channel, when the
    ///     live session ran in-person mode (see `MeetingCaptureMode`). `nil` otherwise.
    static func transcribe(
        stereoURL: URL,
        model: any TranscriptionModel,
        requestContext: TranscriptionRequestContext,
        serviceRegistry: TranscriptionServiceRegistry,
        existingDiarizer: MeetingDiarizer? = nil,
        existingMicDiarizer: MeetingDiarizer? = nil
    ) async -> [MeetingTurnRecord] {
        guard let reader = MeetingRecordingWriter.ChannelReader(url: stereoURL) else { return [] }
        defer { reader.close() }

        let diarizer: MeetingDiarizer?
        if let existingDiarizer {
            // Already fed every sample live and `finish()`ed by `MeetingAudioCapture.stop()` -
            // further `append`/`finish` calls below are no-ops (see `MeetingDiarizer.append`'s
            // guard). Only the attribution watermark needs resetting, since the live session's
            // own per-chunk delivery already advanced it through the whole recording.
            existingDiarizer.resetAttributionWatermark()
            diarizer = existingDiarizer
        } else {
            // One continuous offline-profile session for the whole recording (see `MeetingDiarizer`'s
            // doc comment) - `nil` (silent fallback to the single "Others" label) unless the setting
            // is on and the model is downloaded; never triggers a download itself.
            diarizer =
                UserDefaults.standard.bool(forKey: PinnedDestinationSettingsKeys.identifyRemoteSpeakers)
                ? await MeetingDiarizer.makeIfAvailable(config: MeetingDiarizationModels.offlineConfig)
                : nil
        }

        let micDiarizer: MeetingDiarizer?
        if let existingMicDiarizer {
            existingMicDiarizer.resetAttributionWatermark()
            micDiarizer = existingMicDiarizer
        } else {
            micDiarizer = nil
        }

        var allTurns: [MeetingTurnRecord] = []
        var micAcc: [Int16] = []
        var systemAcc: [Int16] = []
        // 0 until the first super-block establishes it - later super-blocks seed from it instead of
        // starting over at 0, since only the very first one is guaranteed to start in genuine silence.
        var micNoiseFloor: Double = 0
        var systemNoiseFloor: Double = 0
        var systemGlobalOffset = 0

        // `alreadyAppended` lets the final call below hand its trailing audio to the diarizer
        // itself, ahead of `finish()`, without this appending it a second time.
        func flush(alreadyAppended: Bool = false) async {
            guard !micAcc.isEmpty else { return }

            var diarization: MeetingAudioCapture.SystemDiarization? = nil
            if let diarizer {
                if !alreadyAppended {
                    diarizer.append(systemAcc)
                }
                diarization = diarizer.attribute(
                    chunkStartGlobal: systemGlobalOffset, chunkEndGlobal: systemGlobalOffset + systemAcc.count)
            }
            var micDiarization: MeetingAudioCapture.MicDiarization? = nil
            if let micDiarizer {
                if !alreadyAppended {
                    micDiarizer.append(micAcc)
                }
                // Mic and system are read in lockstep (see below), so `systemGlobalOffset` is this
                // super-block's start in either channel's own global sample coordinates.
                micDiarization = micDiarizer.attribute(
                    chunkStartGlobal: systemGlobalOffset, chunkEndGlobal: systemGlobalOffset + micAcc.count)
            }

            let result = await MeetingTurnTranscriber.transcribe(
                mic: micAcc, system: systemAcc, model: model, requestContext: requestContext,
                serviceRegistry: serviceRegistry, micNoiseFloor: micNoiseFloor, systemNoiseFloor: systemNoiseFloor,
                systemDiarization: diarization, micDiarization: micDiarization)
            // Mic and system are read in lockstep from the same stereo file, so one running offset
            // (this super-block's start, in samples since the meeting began) applies to both
            // channels' turns - see `MeetingTurnRecord.init(_:globalOffset:)`.
            allTurns.append(contentsOf: result.turns.map { MeetingTurnRecord($0, globalOffset: systemGlobalOffset) })
            micNoiseFloor = result.micNoiseFloor
            systemNoiseFloor = result.systemNoiseFloor
            systemGlobalOffset += systemAcc.count
            micAcc.removeAll()
            systemAcc.removeAll()
        }

        while let block = reader.nextBlock(frameCount: readBlockFrames) {
            micAcc.append(contentsOf: block.mic)
            systemAcc.append(contentsOf: block.system)

            let readyToCut = micAcc.count >= minSuperBlockFrames && bothChannelsSilentAtTail(mic: micAcc, system: systemAcc)
            if micAcc.count >= maxSuperBlockFrames || readyToCut {
                await flush()
            }
        }
        // The last super-block's audio must reach the diarizer (`append`) before `finish()` -
        // `Nemotron3Diarizer.appendAudio` traps once the stream is finished. `finish()` then
        // flushes the trailing partial chunk so the final `flush()`'s `attribute()` call (which
        // must skip re-appending what was just appended here) sees it, instead of losing the
        // whole recording's last few seconds of "Others" speech.
        if let diarizer, !systemAcc.isEmpty {
            diarizer.append(systemAcc)
        }
        if let micDiarizer, !micAcc.isEmpty {
            micDiarizer.append(micAcc)
        }
        diarizer?.finish()
        micDiarizer?.finish()
        await flush(alreadyAppended: true)

        return allTurns
    }

    private static func bothChannelsSilentAtTail(mic: [Int16], system: [Int16]) -> Bool {
        guard mic.count >= mutualSilenceTailFrames else { return false }
        let micTail = mic.suffix(mutualSilenceTailFrames)
        let systemTail = system.suffix(mutualSilenceTailFrames)
        return MeetingVAD.rms(micTail) < MeetingVAD.absoluteFloor && MeetingVAD.rms(systemTail) < MeetingVAD.absoluteFloor
    }
}
