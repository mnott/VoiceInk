import Foundation
import SwiftData
import os

/// Handles the full post-recording pipeline:
/// transcribe → filter → vocabulary-correct → format → word-replace → AI enhance → deliver → save
@MainActor
class TranscriptionPipeline {
    struct AssistantHooks {
        let isFollowUp: Bool
        let sendFollowUp: (String, Transcription) async -> Void
        let startResponse: (String, EnhancementRuntimeConfiguration) async -> Void
        let showResponse: (String, String?) async -> Void
        let failResponse: (String) async -> Void

        static let inactive = AssistantHooks(
            isFollowUp: false,
            sendFollowUp: { _, _ in },
            startResponse: { _, _ in },
            showResponse: { _, _ in },
            failResponse: { _ in }
        )
    }

    private let modelContext: ModelContext
    private let serviceRegistry: TranscriptionServiceRegistry
    private let enhancementService: AIEnhancementService?
    private let delivery = TranscriptionDelivery()
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "TranscriptionPipeline")

    init(
        modelContext: ModelContext,
        serviceRegistry: TranscriptionServiceRegistry,
        enhancementService: AIEnhancementService?
    ) {
        self.modelContext = modelContext
        self.serviceRegistry = serviceRegistry
        self.enhancementService = enhancementService
    }

    /// Run the full pipeline for a given transcription record.
    /// - Parameters:
    ///   - transcription: The pending Transcription SwiftData object to populate and save.
    ///   - audioURL: The recorded audio file.
    ///   - transcriptionConfiguration: Mode-resolved transcription engine settings for this phase.
    ///   - session: An active streaming session if one was prepared, otherwise nil.
    ///   - vocabularyPreparation: Saved vocabulary plus any screen names ready by transcription completion.
    ///   - pretranscribedText: When set, skips transcribing `audioURL` (and the hallucination
    ///     filter that only makes sense on raw model output) and runs the rest of the pipeline
    ///     (format, word replacement, enhancement, delivery, History save) on this text instead -
    ///     used by meeting capture, which transcribes its mic and system tracks separately and
    ///     hands in their already-filtered, speaker-labelled ("[Me:] ...") combined text; running
    ///     the hallucination filter's `\[.*?\]` bracket-stripping on it here would silently erase
    ///     every speaker label.
    ///   - saveToHistory: When false, `transcription` is filtered/formatted/enhanced/delivered
    ///     exactly as usual but never saved or posted as a History event - used by meeting-chunk
    ///     deliveries, which are paste-only; the meeting's one History record is created
    ///     separately once, at Toggle Meeting Capture stop.
    ///   - onStateChange: Called when the pipeline moves to a new recording state (e.g. `.enhancing`).
    ///   - shouldCancel: Returns true if the user requested cancellation.
    ///   - onCancel: Called when cancellation is detected to cancel active session state.
    ///   - onDismiss: Called when delivery should close the recorder panel.
    func run(
        transcription: Transcription,
        audioURL: URL,
        transcriptionConfiguration: TranscriptionRuntimeConfiguration,
        formattingConfiguration resolveFormattingConfiguration: @escaping () -> TranscriptionFormattingConfiguration,
        session: TranscriptionSession?,
        pretranscribedText: String? = nil,
        triggerWordModeSelection: @escaping (String) -> String? = { _ in nil },
        enhancementConfiguration: @escaping () -> EnhancementRuntimeConfiguration?,
        vocabularyPreparation: RecordingVocabularyPreparation,
        recordingContextSnapshot: () -> RecordingContextSnapshot? = { nil },
        cancelContextCapture: () -> Void = {},
        outputConfiguration: @escaping () -> OutputRuntimeConfiguration,
        sendAfterPaste: Bool = false,
        onStateChange: @escaping (RecordingState) -> Void,
        shouldCancel: () -> Bool,
        onCancel: @escaping () async -> Void,
        onDismiss: @escaping () async -> Void,
        assistant: AssistantHooks = .inactive,
        playsFeedbackSound: Bool = true,
        saveToHistory: Bool = true
    ) async {
        defer {
            cancelContextCapture()
            vocabularyPreparation.finish()
        }
        let model = transcriptionConfiguration.model
        var finalText: String?
        var responseError: String?
        var outputForDelivery: OutputRuntimeConfiguration?
        var responseConfig: EnhancementRuntimeConfiguration?

        func finishCanceledTranscription() async {
            vocabularyPreparation.finish()
            await onCancel()

            let canceledDuration: TimeInterval?
            if transcription.duration > 0 {
                canceledDuration = nil
            } else {
                let duration = await AudioFileMetadata.duration(for: audioURL)
                canceledDuration = duration > 0 ? duration : nil
            }

            transcription.markAsCanceledTranscription(
                duration: canceledDuration,
                modelName: transcription.transcriptionModelName ?? model.displayName
            )
            SessionMetricRecorder.recordOutcome(of: transcription, in: modelContext)

            guard saveToHistory else { return }
            do {
                try modelContext.save()
                DashboardStatsCache.statsDidChange()
            } catch {
                logger.error("Failed to save canceled transcription: \(error, privacy: .public)")
            }
        }

        if shouldCancel() {
            await finishCanceledTranscription()
            return
        }

        do {
            let transcriptionVocabulary = vocabularyPreparation.current
            let transcriptionStart = Date()
            var text: String
            if let pretranscribedText {
                text = pretranscribedText
            } else if let session {
                text = try await session.transcribe(audioURL: audioURL, vocabulary: transcriptionVocabulary)
            } else {
                text = try await serviceRegistry.transcribe(
                    audioURL: audioURL,
                    model: model,
                    context: transcriptionConfiguration.requestContext.withVocabulary(transcriptionVocabulary)
                )
            }
            let vocabulary = vocabularyPreparation.finish()
            let modelOutput = text
            text = Self.postTranscriptionText(
                pretranscribedText: pretranscribedText, transcribedText: text,
                language: transcriptionConfiguration.language)
            let transcriptionDuration = Date().timeIntervalSince(transcriptionStart)

            if shouldCancel() {
                await finishCanceledTranscription()
                return
            }

            text = text.trimmingCharacters(in: .whitespacesAndNewlines)

            if !assistant.isFollowUp,
                let processedText = triggerWordModeSelection(text)
            {
                text = processedText
            }

            text = try await vocabulary.correctTranscription(text)
            if shouldCancel() {
                await finishCanceledTranscription()
                return
            }

            let formattingConfiguration = resolveFormattingConfiguration()
            let resolvedEnhancementConfiguration = enhancementConfiguration()
            let resolvedOutputConfiguration = outputConfiguration()
            let modeMetadata = metadata(
                for: formattingConfiguration.mode ?? resolvedEnhancementConfiguration?.mode
                    ?? resolvedOutputConfiguration.mode ?? transcriptionConfiguration.mode
            )

            if formattingConfiguration.isTextFormattingEnabled {
                text = ParagraphFormatter.format(text)
            }

            text = WordReplacementService.shared.applyReplacements(to: text, using: modelContext)
            let cleanedText = text

            let actualDuration = await AudioFileMetadata.duration(for: audioURL)

            transcription.text = cleanedText
            transcription.rawText = Transcription.storedRawText(modelOutput, processedText: cleanedText)
            transcription.duration = actualDuration
            transcription.transcriptionModelName = model.displayName
            transcription.transcriptionDuration = transcriptionDuration
            transcription.modeName = modeMetadata.name
            transcription.modeEmoji = modeMetadata.emoji
            finalText = cleanedText

            if !assistant.isFollowUp {
                let shouldRespondInRecorder =
                    resolvedOutputConfiguration.outputMode == .respond
                    && resolvedEnhancementConfiguration?.isEnabled == true
                    && resolvedEnhancementConfiguration.map { configuration in
                        enhancementService?.isConfigured(for: configuration) == true
                    } == true
                outputForDelivery = resolvedOutputConfiguration
                responseConfig = shouldRespondInRecorder ? resolvedEnhancementConfiguration : nil

                let isSkipShortEnhancementEnabled = UserDefaults.standard.bool(forKey: "SkipShortEnhancement")
                let savedThreshold = UserDefaults.standard.integer(forKey: "ShortEnhancementWordThreshold")
                let shortEnhancementWordThreshold = savedThreshold > 0 ? savedThreshold : 3
                let shouldSkipEnhancement =
                    !shouldRespondInRecorder && isSkipShortEnhancementEnabled
                    && WordCounter.count(in: text) <= shortEnhancementWordThreshold

                if let enhancementService,
                    let resolvedEnhancementConfiguration,
                    resolvedEnhancementConfiguration.isEnabled,
                    enhancementService.isConfigured(for: resolvedEnhancementConfiguration),
                    !shouldSkipEnhancement
                {
                    if shouldCancel() {
                        await finishCanceledTranscription()
                        return
                    }

                    onStateChange(.enhancing)
                    let textForAI = text
                    do {
                        defer { cancelContextCapture() }
                        if Task.isCancelled || shouldCancel() {
                            await finishCanceledTranscription()
                            return
                        }
                        let selectedText = await SelectedTextService.fetchSelectedText(
                            isEnabled: resolvedEnhancementConfiguration.useSelectedTextContext
                        )
                        if Task.isCancelled || shouldCancel() {
                            await finishCanceledTranscription()
                            return
                        }
                        if shouldRespondInRecorder {
                            await assistant.startResponse(textForAI, resolvedEnhancementConfiguration)
                        }
                        if Task.isCancelled || shouldCancel() {
                            await finishCanceledTranscription()
                            return
                        }
                        // Pick up OCR that finished during selection capture or response setup,
                        // without waiting for it. Clipboard text remains the recording-start snapshot.
                        var contextSnapshot = recordingContextSnapshot() ?? RecordingContextSnapshot()
                        contextSnapshot.selectedText = selectedText
                        transcription.aiEnhancementModelName =
                            resolvedEnhancementConfiguration.modelName
                            ?? resolvedEnhancementConfiguration.provider?.defaultModel
                        transcription.promptName = resolvedEnhancementConfiguration.prompt?.title
                        let enhancementResult = try await enhancementService.enhance(
                            textForAI,
                            configuration: resolvedEnhancementConfiguration,
                            contextSnapshot: contextSnapshot,
                            vocabulary: vocabulary
                        )
                        transcription.enhancedText = enhancementResult.text
                        transcription.promptName =
                            enhancementResult.promptName ?? resolvedEnhancementConfiguration.prompt?.title
                        transcription.enhancementDuration = enhancementResult.duration
                        transcription.aiRequestSystemMessage = enhancementResult.systemMessage
                        transcription.aiRequestUserMessage = enhancementResult.userMessage
                        finalText = enhancementResult.text
                    } catch {
                        let errorDescription = EnhancementFailureFormatter.description(for: error)
                        let failureMessage = EnhancementFailureFormatter.message(description: errorDescription)
                        transcription.enhancedText = failureMessage
                        responseError = errorDescription
                        await MainActor.run {
                            NotificationManager.shared.showNotification(
                                title: failureMessage,
                                type: .warning
                            )
                        }
                        if shouldCancel() {
                            await finishCanceledTranscription()
                            return
                        }
                    }
                }
            }

            transcription.transcriptionStatus = TranscriptionStatus.completed.rawValue
        } catch {
            vocabularyPreparation.finish()
            let errorDescription = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription

            if let nativeAppleError = error as? NativeAppleTranscriptionService.ServiceError,
                nativeAppleError.shouldShowNotification
            {
                await MainActor.run {
                    NotificationManager.shared.showNotification(
                        title: errorDescription,
                        type: .error,
                        duration: 5.0,
                        playSound: playsFeedbackSound
                    )
                }
            }

            transcription.text = String(format: String(localized: "Transcription Failed: %@"), errorDescription)
            transcription.rawText = nil
            transcription.transcriptionStatus = TranscriptionStatus.failed.rawValue
        }

        func saveTranscriptionAndPostCompletion(targetApp: SessionMetricRecorder.TargetApp?) {
            guard saveToHistory else { return }
            var didInsertSessionMetric = false

            if transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue {
                do {
                    didInsertSessionMetric = try SessionMetricRecorder.recordRecorderSession(
                        transcription: transcription,
                        model: model,
                        in: modelContext,
                        targetApp: targetApp
                    )
                } catch {
                    logger.error("Failed to record session metric: \(error, privacy: .public)")
                }
            } else {
                SessionMetricRecorder.recordOutcome(of: transcription, in: modelContext)
            }

            do {
                try modelContext.save()
                // Failed saves change the failure counts even without a session metric.
                if didInsertSessionMetric || transcription.transcriptionStatus != TranscriptionStatus.completed.rawValue {
                    DashboardStatsCache.statsDidChange()
                }
                NotificationCenter.default.post(name: .transcriptionCompleted, object: transcription)
            } catch {
                logger.error("Failed to save transcription: \(error, privacy: .public)")
            }
        }

        if shouldCancel() {
            await finishCanceledTranscription()
            return
        }

        // Every recorder dictation routes through here; an empty one (no speech) is not History
        // material. Failed/canceled ones returned or carry a non-completed status above.
        if saveToHistory, pretranscribedText == nil,
            transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue,
            (finalText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            discardEmptyDictation(transcription, audioURL: audioURL)
            if !assistant.isFollowUp { await onDismiss() }
            return
        }

        let targetApp = await delivery.deliver(
            TranscriptionDelivery.Request(
                transcription: transcription,
                text: finalText,
                output: outputForDelivery ?? outputConfiguration(),
                responseConfig: responseConfig,
                responseError: responseError,
                isAssistantFollowUp: assistant.isFollowUp,
                sendAfterPaste: sendAfterPaste,
                playsFeedbackSound: playsFeedbackSound
            ),
            actions: TranscriptionDelivery.Actions(
                setState: onStateChange,
                dismiss: onDismiss,
                sendFollowUp: assistant.sendFollowUp,
                showResponse: assistant.showResponse,
                failResponse: assistant.failResponse
            )
        )

        saveTranscriptionAndPostCompletion(targetApp: targetApp)
    }

    /// Drops the pending History row of an empty dictation: removes it from the context (the
    /// History list refreshes on `.transcriptionDeleted`) and deletes its audio file.
    func discardEmptyDictation(_ transcription: Transcription, audioURL: URL) {
        modelContext.delete(transcription)
        do {
            try modelContext.save()
        } catch {
            logger.error("Failed to discard empty dictation: \(error, privacy: .public)")
        }
        try? FileManager.default.removeItem(at: audioURL)
        NotificationCenter.default.post(name: .transcriptionDeleted, object: nil)
    }

    /// Raw model output gets the Whisper hallucination filter (strips junk like `[BLANK_AUDIO]`
    /// via its bracket-stripping `\[.*?\]` pattern); `pretranscribedText` must not, since meeting
    /// capture's already-filtered, speaker-labelled text ("[Me:] ...", "[spk-0001:] ..." - see
    /// `MeetingTurnTranscriptRenderer`) would have every one of those labels erased by that same
    /// bracket-stripping otherwise.
    static func postTranscriptionText(
        pretranscribedText: String?, transcribedText: String, language: String? = nil
    ) -> String {
        pretranscribedText == nil
            ? TranscriptionOutputFilter.filter(transcribedText, language: language) : transcribedText
    }

    private func metadata(for mode: ModeConfig?) -> (name: String?, emoji: String?) {
        guard let mode, mode.isEnabled else {
            return (nil, nil)
        }

        return (mode.name, mode.icon.value)
    }
}
