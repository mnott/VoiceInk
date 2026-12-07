import AVFoundation
import Foundation
import SwiftData
import SwiftUI
import os

struct AudioRetranscriptionResult {
    let transcription: Transcription
    let enhancementFailure: String?
}

@MainActor
class AudioTranscriptionService: ObservableObject {
    @Published var isTranscribing = false
    @Published var currentError: TranscriptionError?

    private let modelContext: ModelContext
    private let enhancementService: AIEnhancementService?
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "AudioTranscriptionService")
    private let serviceRegistry: TranscriptionServiceRegistry

    enum TranscriptionError: Error {
        case noAudioFile
        case transcriptionFailed
        case modelNotLoaded
        case invalidAudioFormat
    }

    init(modelContext: ModelContext, engine: VoiceInkEngine) {
        self.modelContext = modelContext
        self.enhancementService = engine.enhancementService
        self.serviceRegistry = TranscriptionServiceRegistry(
            modelProvider: engine.whisperModelManager, modelsDirectory: engine.whisperModelManager.modelsDirectory,
            modelContext: modelContext)
    }

    init(
        modelContext: ModelContext, serviceRegistry: TranscriptionServiceRegistry,
        enhancementService: AIEnhancementService?
    ) {
        self.modelContext = modelContext
        self.enhancementService = enhancementService
        self.serviceRegistry = serviceRegistry
    }

    /// The language/prompt context the normal (non-meeting) re-transcription path uses, built
    /// from the same source dictation uses (`ModeRuntimeResolver.transcriptionConfiguration`):
    /// the active mode's `selectedLanguage`, validated for the model. The meeting path used to
    /// read `TranscriptionRequestContext.currentDefaults` instead - the raw `UserDefaults
    /// "SelectedLanguage"` string with an `"auto"` fallback - so a fixed-language meeting
    /// re-transcribed with autodetect, its short noisy head coming out in random languages.
    static func retranscriptionRequestContext(
        for model: any TranscriptionModel, mode: ModeConfig?, vocabulary: RecordingVocabulary? = nil
    ) -> TranscriptionRequestContext {
        let language = TranscriptionLanguageSupport.validLanguageOrFallback(
            mode?.selectedLanguage,
            for: model,
            realtimeEnabled: mode?.isRealtimeTranscriptionEnabled
        )
        return TranscriptionRequestContext(
            language: language,
            prompt: model.provider == .whisper ? WhisperPrompt.resolvedPrompt(for: language) : nil,
            vocabulary: vocabulary,
            zoomTextPolishingEnabled: mode?.zoomTextPolishingEnabled ?? false
        )
    }

    /// The meeting re-transcribe path always autodetects (`language: nil` - TranscriptionLanguage
    /// Support/FluidAudio then autodetect per clip): an imported recording's speakers may mix
    /// languages, and pinning the dictation mode's language onto it was the wrong default. Only
    /// Whisper keeps the transcription prompt, exactly like the other path.
    static func meetingRetranscriptionRequestContext(for model: any TranscriptionModel) -> TranscriptionRequestContext {
        TranscriptionRequestContext(
            language: nil,
            prompt: model.provider == .whisper ? UserDefaults.standard.string(forKey: "TranscriptionPrompt") : nil
        )
    }

    /// Re-transcribes a meeting's continuous stereo recording using the same two-channel,
    /// speaker-labelled treatment as when the meeting's History record was first created
    /// (`MeetingRecordingTranscriber`), instead of downmixing it like a normal recording. AI
    /// enhancement is not applied - like the original meeting record, this is a diarized
    /// transcript, not free text a prompt should rewrite.
    func retranscribeMeetingAudio(from url: URL, using model: any TranscriptionModel, previousTurns: [MeetingTurnRecord]? = nil)
        async throws -> AudioRetranscriptionResult
    {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionError.noAudioFile
        }

        await MainActor.run { isTranscribing = true }

        let requestContext = Self.meetingRetranscriptionRequestContext(for: model)
        var turns = await MeetingRecordingTranscriber.transcribe(
            stereoURL: url,
            model: model,
            requestContext: requestContext,
            serviceRegistry: serviceRegistry
        )
        for index in turns.indices {
            turns[index].text = WordReplacementService.shared.applyReplacements(to: turns[index].text, using: modelContext)
        }
        if let previousTurns {
            turns = MeetingSpeakerIdentifier.carryForwardSpeakerIDs(to: turns, from: previousTurns)
        }

        let audioAsset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(try await audioAsset.load(.duration))
        let recordingsDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.prakashjoshipax.VoiceInk")
            .appendingPathComponent("Recordings")
        let permanentURL = recordingsDirectory.appendingPathComponent("meeting-\(UUID().uuidString).wav")

        do {
            try FileManager.default.copyItem(at: url, to: permanentURL)
        } catch {
            logger.error("❌ Failed to create permanent copy of meeting audio: \(error, privacy: .public)")
            await MainActor.run { isTranscribing = false }
            throw error
        }

        let hasSpeech = turns.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let newTranscription = Transcription(
            text: hasSpeech ? "" : String(localized: "(no speech detected)"),
            duration: duration,
            audioFileURL: permanentURL.absoluteString,
            transcriptionModelName: model.displayName,
            transcriptionStatus: .completed,
            isMeetingRecording: true
        )

        if hasSpeech {
            let library = SpeakerLibraryStore.shared
            let channels = (try? MeetingRecordingWriter.readChannels(from: url)) ?? (mic: [], system: [])
            turns = await MeetingSpeakerIdentifier.assignSpeakers(
                to: turns, systemChannel: channels.system, micChannel: channels.mic,
                meetingID: newTranscription.id, library: library)
            newTranscription.setMeetingTurns(
                turns, nameForSpeakerID: { library.name(for: $0) }, meName: library.meVoice?.name)
        }

        modelContext.insert(newTranscription)
        do {
            try modelContext.save()
            NotificationCenter.default.post(name: .transcriptionCreated, object: newTranscription)
            NotificationCenter.default.post(name: .transcriptionCompleted, object: newTranscription)
        } catch {
            logger.error("❌ Failed to save meeting retranscription: \(error, privacy: .public)")
        }

        await MainActor.run { isTranscribing = false }
        return AudioRetranscriptionResult(transcription: newTranscription, enhancementFailure: nil)
    }

    /// Speaker-identifies a plain imported recording (any format `AVAudioFile` reads - m4a/aac,
    /// mp3, a mono wav, ...) that was not captured by Meeting Capture: decodes it to 16 kHz mono
    /// via `MeetingRecordingTranscriber.systemOnlyStereoWAV` (the downmix lands on the meeting
    /// pipeline's system/"Others" channel with a silent mic channel) and runs the exact same
    /// chunked/VAD'd/diarized pipeline as a native meeting. Returns the labelled turns for the
    /// caller to render via `MeetingSpeakerTranscriptRenderer` into its own record - unlike
    /// `retranscribeMeetingAudio` nothing new is inserted. Language is always autodetect (see
    /// `meetingRetranscriptionRequestContext`).
    ///
    /// An explicit "Identify Speakers" click is intent enough to diarize even when the Meeting
    /// Capture setting is off, so the diarizer is passed straight through (which skips
    /// `transcribe(stereoURL:...)`'s setting gate) - `nil` silently degrades to single-"Others"
    /// labels, like every other caller.
    ///
    /// `previousTurns` already diarized (see `canReuseExistingTurns`) are reused as-is instead of
    /// re-transcribing: re-running ASR only to throw its text away and carry the old text forward
    /// (the old behavior) wastes CPU and, on any turn where the fresh pass returns no text,
    /// silently degrades a good note.
    func identifySpeakersInImportedAudio(
        from url: URL, using model: any TranscriptionModel, previousTurns: [MeetingTurnRecord]? = nil,
        meetingID: UUID, library: SpeakerLibraryStore
    ) async throws -> [MeetingTurnRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionError.noAudioFile
        }

        let stereoURL = try MeetingRecordingTranscriber.systemOnlyStereoWAV(from: url)
        defer { try? FileManager.default.removeItem(at: stereoURL) }
        let channels = (try? MeetingRecordingWriter.readChannels(from: stereoURL)) ?? (mic: [], system: [])

        if Self.canReuseExistingTurns(previousTurns) {
            let staleCleared = Self.strippingStaleSpeakerIDs(previousTurns!)
            logger.notice("Identify: re-identifying \(staleCleared.count, privacy: .public) turns (stale ids cleared)")
            return await MeetingSpeakerIdentifier.assignSpeakers(
                to: staleCleared, systemChannel: channels.system, micChannel: channels.mic,
                meetingID: meetingID, library: library)
        }

        // Same fallback as a meeting re-transcribed without a live session: the offline-profile
        // diarizer, plain "[Others:]" labels when the model is unavailable.
        let diarizer = await MeetingDiarizer.makeIfAvailable(config: MeetingDiarizationModels.offlineConfig)
        var turns = await MeetingRecordingTranscriber.transcribe(
            stereoURL: stereoURL, model: model,
            requestContext: Self.meetingRetranscriptionRequestContext(for: model),
            serviceRegistry: serviceRegistry, existingDiarizer: diarizer)
        logger.notice("Identify: full pipeline (\(turns.count, privacy: .public) turns)")
        for index in turns.indices {
            turns[index].text = WordReplacementService.shared.applyReplacements(to: turns[index].text, using: modelContext)
        }
        if let previousTurns {
            turns = MeetingSpeakerIdentifier.carryForwardSpeakerIDs(to: turns, from: previousTurns)
        }

        return await MeetingSpeakerIdentifier.assignSpeakers(
            to: turns, systemChannel: channels.system, micChannel: channels.mic,
            meetingID: meetingID, library: library)
    }

    /// Whether `previousTurns` are a good enough prior pass to reuse outright instead of
    /// re-transcribing: non-empty, and at least one turn already carries a `diarizedKey` (ran
    /// through diarization before) - the signal that this is a real diarized transcript, not an
    /// undiarized/plain-downmix note where every turn is one big "Others" run and reusing it would
    /// gain nothing over a fresh pass.
    static func canReuseExistingTurns(_ turns: [MeetingTurnRecord]?) -> Bool {
        guard let turns, !turns.isEmpty else { return false }
        return turns.contains { $0.diarizedKey != nil }
    }

    /// Clears `speakerID` on every non-`isMe` turn so a reused prior pass re-enters
    /// `assignSpeakers`' slot-building instead of being skipped by its no-op guard (a slot is only
    /// rebuilt from turns with `speakerID == nil`) - without this, ids left over from a previous
    /// identify run (including unmatched newborns or raw session ids) could never be re-matched
    /// against the current library. `isMe` turns keep their id: `assignSpeakers` never touches them.
    static func strippingStaleSpeakerIDs(_ turns: [MeetingTurnRecord]) -> [MeetingTurnRecord] {
        turns.map { turn in
            guard !turn.isMe else { return turn }
            var cleared = turn
            cleared.speakerID = nil
            return cleared
        }
    }

    func retranscribeAudio(from url: URL, using model: any TranscriptionModel, mode: ModeConfig? = nil) async throws
        -> AudioRetranscriptionResult
    {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionError.noAudioFile
        }

        await MainActor.run {
            isTranscribing = true
        }

        do {
            let mode = mode ?? ModeManager.shared.currentEffectiveConfiguration
            let language = TranscriptionLanguageSupport.validLanguageOrFallback(
                mode?.selectedLanguage,
                for: model,
                realtimeEnabled: mode?.isRealtimeTranscriptionEnabled
            )
            let vocabulary = CustomVocabularyService.shared.loadSavedVocabulary(from: modelContext)
            let requestContext = TranscriptionRequestContext(
                language: language,
                prompt: model.provider == .whisper ? WhisperPrompt.resolvedPrompt(for: language) : nil,
                vocabulary: vocabulary,
                zoomTextPolishingEnabled: mode?.zoomTextPolishingEnabled ?? false
            )
            let modeName = (mode?.isEnabled == true) ? mode?.name : nil
            let modeEmoji = (mode?.isEnabled == true) ? mode?.icon.value : nil

            let transcriptionStart = Date()
            var text = try await serviceRegistry.transcribe(audioURL: url, model: model, context: requestContext)
            let transcriptionDuration = Date().timeIntervalSince(transcriptionStart)
            let modelOutput = text
            text = TranscriptionOutputFilter.filter(text, language: language)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = try await vocabulary.correctTranscription(text)
            let formattingConfiguration = ModeRuntimeResolver.transcriptionFormattingConfiguration(mode: mode)

            if formattingConfiguration.isTextFormattingEnabled {
                text = ParagraphFormatter.format(text)
            }

            text = WordReplacementService.shared.applyReplacements(to: text, using: modelContext)
            let cleanedText = text

            let audioAsset = AVURLAsset(url: url)
            let duration = CMTimeGetSeconds(try await audioAsset.load(.duration))
            let recordingsDirectory = AppDirectories.recordings

            let fileName = "retranscribed_\(UUID().uuidString).wav"
            let permanentURL = recordingsDirectory.appendingPathComponent(fileName)

            do {
                try FileManager.default.copyItem(at: url, to: permanentURL)
            } catch {
                logger.error("❌ Failed to create permanent copy of audio: \(error, privacy: .public)")
                isTranscribing = false
                throw error
            }

            let permanentURLString = permanentURL.absoluteString

            let originalText = cleanedText
            let enhancementConfiguration =
                enhancementService
                .flatMap { service in
                    service.getAIService().map { aiService in
                        ModeRuntimeResolver.currentEnhancementConfiguration(
                            mode: mode,
                            enhancementService: service,
                            aiService: aiService
                        )
                    }
                }

            // Apply AI enhancement if enabled
            if let enhancementService = enhancementService,
                let enhancementConfiguration,
                enhancementConfiguration.isEnabled,
                enhancementService.isConfigured(for: enhancementConfiguration)
            {
                do {
                    let enhancementResult = try await enhancementService.enhance(
                        text,
                        configuration: enhancementConfiguration,
                        vocabulary: vocabulary
                    )
                    let newTranscription = Transcription(
                        text: originalText,
                        rawText: modelOutput,
                        duration: duration,
                        enhancedText: enhancementResult.text,
                        audioFileURL: permanentURLString,
                        transcriptionModelName: model.displayName,
                        aiEnhancementModelName: enhancementConfiguration.modelName
                            ?? enhancementConfiguration.provider?.defaultModel,
                        promptName: enhancementResult.promptName
                            ?? enhancementConfiguration.prompt?.title,
                        transcriptionDuration: transcriptionDuration,
                        enhancementDuration: enhancementResult.duration,
                        aiRequestSystemMessage: enhancementResult.systemMessage,
                        aiRequestUserMessage: enhancementResult.userMessage,
                        modeName: modeName,
                        modeEmoji: modeEmoji,
                        transcriptionStatus: .completed
                    )
                    modelContext.insert(newTranscription)
                    do {
                        try modelContext.save()
                        NotificationCenter.default.post(name: .transcriptionCreated, object: newTranscription)
                        NotificationCenter.default.post(name: .transcriptionCompleted, object: newTranscription)
                    } catch {
                        logger.error("❌ Failed to save transcription: \(error, privacy: .public)")
                    }
                    await MainActor.run {
                        isTranscribing = false
                    }

                    return AudioRetranscriptionResult(
                        transcription: newTranscription,
                        enhancementFailure: nil
                    )
                } catch {
                    let failureDescription = EnhancementFailureFormatter.description(for: error)
                    let failureMessage = EnhancementFailureFormatter.message(description: failureDescription)
                    let newTranscription = Transcription(
                        text: originalText,
                        rawText: modelOutput,
                        duration: duration,
                        enhancedText: failureMessage,
                        audioFileURL: permanentURLString,
                        transcriptionModelName: model.displayName,
                        aiEnhancementModelName: enhancementConfiguration.modelName
                            ?? enhancementConfiguration.provider?.defaultModel,
                        promptName: enhancementConfiguration.prompt?.title,
                        transcriptionDuration: transcriptionDuration,
                        modeName: modeName,
                        modeEmoji: modeEmoji,
                        transcriptionStatus: .completed
                    )
                    modelContext.insert(newTranscription)
                    do {
                        try modelContext.save()
                        NotificationCenter.default.post(name: .transcriptionCreated, object: newTranscription)
                        NotificationCenter.default.post(name: .transcriptionCompleted, object: newTranscription)
                    } catch {
                        logger.error("❌ Failed to save transcription: \(error, privacy: .public)")
                    }

                    await MainActor.run {
                        isTranscribing = false
                    }

                    return AudioRetranscriptionResult(
                        transcription: newTranscription,
                        enhancementFailure: failureDescription
                    )
                }
            } else {
                let newTranscription = Transcription(
                    text: originalText,
                    rawText: modelOutput,
                    duration: duration,
                    audioFileURL: permanentURLString,
                    transcriptionModelName: model.displayName,
                    promptName: nil,
                    transcriptionDuration: transcriptionDuration,
                    modeName: modeName,
                    modeEmoji: modeEmoji,
                    transcriptionStatus: .completed
                )
                modelContext.insert(newTranscription)
                do {
                    try modelContext.save()
                    NotificationCenter.default.post(name: .transcriptionCompleted, object: newTranscription)
                } catch {
                    logger.error("❌ Failed to save transcription: \(error, privacy: .public)")
                }

                await MainActor.run {
                    isTranscribing = false
                }

                return AudioRetranscriptionResult(
                    transcription: newTranscription,
                    enhancementFailure: nil
                )
            }
        } catch {
            logger.error("❌ Transcription failed: \(error, privacy: .public)")
            currentError = .transcriptionFailed
            isTranscribing = false
            throw error
        }
    }
}
