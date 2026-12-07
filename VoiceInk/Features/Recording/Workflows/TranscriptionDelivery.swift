import AppKit
import Foundation
import os

@MainActor
final class TranscriptionDelivery {
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "TranscriptionDelivery")

    struct Request {
        let transcription: Transcription
        let text: String?
        let output: OutputRuntimeConfiguration
        let responseConfig: EnhancementRuntimeConfiguration?
        let responseError: String?
        let isAssistantFollowUp: Bool
        let sendAfterPaste: Bool
        let playsFeedbackSound: Bool
    }

    struct Actions {
        let setState: (RecordingState) -> Void
        let dismiss: () async -> Void
        let sendFollowUp: (String, Transcription) async -> Void
        let showResponse: (String, String?) async -> Void
        let failResponse: (String) async -> Void
    }

    /// Returns the app the text was delivered to, or nil when it stayed in VoiceInk.
    @discardableResult
    func deliver(_ request: Request, actions: Actions) async -> SessionMetricRecorder.TargetApp? {
        guard request.transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue else {
            await actions.dismiss()
            return nil
        }

        if PinnedDestinationManager.shared.pinned != nil {
            await deliverToPinnedDestination(request, actions: actions)
            return nil
        }

        if request.isAssistantFollowUp {
            await deliverFollowUp(request, actions: actions)
            return nil
        }

        if request.output.outputMode == .respond,
            request.responseConfig != nil || request.responseError != nil
        {
            await deliverResponse(request, actions: actions)
            return nil
        }

        if request.output.outputMode == .customCommand {
            return await deliverCustomCommand(request, actions: actions)
        }

        if let text = request.text {
            var sendKey = request.sendAfterPaste ? FinishAndSendSettings.selectedKey : request.output.autoSendKey
            // Fork: global fallback, send Return unless the active mode already picked a key.
            if sendKey == .none, request.output.outputMode == .paste,
                UserDefaults.standard.bool(forKey: "AutoEnterAfterTranscription")
            {
                sendKey = .enter
            }
            return await paste(text, sendKey: sendKey, explicitSendKey: request.sendAfterPaste, playsFeedbackSound: request.playsFeedbackSound, actions: actions)
        } else {
            await actions.dismiss()
            return nil
        }
    }

    /// Every delivery path funnels its stop sound through here so meeting-capture
    /// deliveries (`Request.playsFeedbackSound == false`) stay silent everywhere.
    private func playFeedbackSound(_ enabled: Bool) {
        guard enabled else { return }
        SoundManager.shared.playStopSound()
    }

    /// Routes delivery to the pinned destination instead of `CursorPaster`, which
    /// pastes into whatever is frontmost - the opposite of what a pin is for, since
    /// the pin exists precisely so the user can look elsewhere while dictating.
    private func deliverToPinnedDestination(_ item: Request, actions: Actions) async {
        guard let text = item.text else {
            playFeedbackSound(item.playsFeedbackSound)
            await actions.dismiss()
            return
        }

        let textToDeliver = deliverableText(from: text)
        playFeedbackSound(item.playsFeedbackSound)
        await actions.dismiss()

        guard Self.hasDeliverableText(text) else { return }
        await PinnedDestinationManager.shared.deliver(text: textToDeliver, playSound: item.playsFeedbackSound)
    }

    private func deliverFollowUp(_ item: Request, actions: Actions) async {
        playFeedbackSound(item.playsFeedbackSound)

        guard let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return
        }

        actions.setState(.enhancing)
        await actions.sendFollowUp(text, item.transcription)
    }

    private func deliverResponse(_ item: Request, actions: Actions) async {
        playFeedbackSound(item.playsFeedbackSound)

        if let responseError = item.responseError {
            await actions.failResponse(String(format: String(localized: "Enhancement failed: %@"), responseError))
        } else if let text = item.text,
            item.responseConfig != nil
        {
            await actions.showResponse(text, item.transcription.aiRequestSystemMessage)
        } else {
            await actions.failResponse(String(localized: "No response was generated."))
        }
    }

    private func deliverCustomCommand(_ item: Request, actions: Actions) async -> SessionMetricRecorder.TargetApp? {
        guard let text = item.text else {
            notifyCustomCommandFailure(CustomCommandDeliveryError.noTextToDeliver)
            playFeedbackSound(item.playsFeedbackSound)
            await actions.dismiss()
            return nil
        }

        guard let customCommand = item.output.customCommand,
            let command = customCommand.trimmedCommand
        else {
            notifyCustomCommandFailure(CustomCommandDeliveryError.commandNotConfigured)
            playFeedbackSound(item.playsFeedbackSound)
            await actions.dismiss()
            return nil
        }

        // Fork: captured before the panel is dismissed, since focus moves during that. An explicit
        // per-app rule wins outright over the mode's auto-send key and the app-wide preferences.
        let rule = item.sendAfterPaste ? nil : frontmostRule()
        let rawCommandText = deliverableText(from: text)
        var finishAndSendKey: FinishAndSendKey = item.sendAfterPaste ? FinishAndSendSettings.selectedKey : item.output.autoSendKey
        if finishAndSendKey == .none, rule == nil, !item.sendAfterPaste,
            UserDefaults.standard.bool(forKey: "AutoEnterAfterTranscription")
        {
            finishAndSendKey = .enter
        }
        let commandText: String
        var sendInsertPrefix = false
        if let rule {
            commandText = PinnedDestinationEnterRuleStore.deliveredText(
                rawCommandText, appendReturn: rule.appendReturn, appendSpace: rule.appendSpace)
            finishAndSendKey = rule.appendReturn ? .enter : .none
            sendInsertPrefix = rule.sendInsertPrefix
        } else {
            commandText = rawCommandText
        }
        playFeedbackSound(item.playsFeedbackSound)
        await actions.dismiss()

        if sendInsertPrefix {
            CursorPaster.performInsertModePrefix()
            try? await Task.sleep(nanoseconds: UInt64(Self.insertModeSettleDelaySeconds * 1_000_000_000))
        }

        // Same as paste: credit the app in front.
        let targetApp = Self.frontmostTargetApp()
        Task {
            _ = await runCustomCommand(command: command, commandText: commandText, finishAndSendKey: finishAndSendKey)
        }
        return targetApp
    }

    /// Settle delay between the insert-mode prefix and the text delivery that follows it.
    private static let insertModeSettleDelaySeconds: Double = 0.1

    /// The per-app rule for whatever is frontmost right now. Must be called before dismissing
    /// the panel: the rule has to reflect the app the user was looking at when dictation finished.
    private func frontmostRule() -> PinnedDestinationEnterRule? {
        guard let bundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return nil
        }
        return PinnedDestinationEnterRuleStore.rule(
            forBundleIdentifier: bundleIdentifier, rules: PinnedDestinationEnterRulesManager.shared.rules)
    }

    private func runCustomCommand(command: String, commandText: String, finishAndSendKey: FinishAndSendKey) async -> Bool {
        let startTime = Date()
        logger.notice("Custom command started")

        do {
            let result = try await CustomCommandDeliveryRunner.run(
                command: command,
                timeout: 10,
                context: CustomCommandDeliveryContext(transcript: commandText)
            )

            let duration = Date().timeIntervalSince(startTime)
            let stdoutBytes = result.stdout.utf8.count
            let stderrBytes = result.stderr.utf8.count

            if !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                logger.notice(
                    "Custom command stdout bytes=\(stdoutBytes, privacy: .public): \(result.stdout, privacy: .public)")
            }

            if !result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                logger.notice(
                    "Custom command succeeded with stderr duration=\(Self.formattedDuration(duration), privacy: .public)s stdoutBytes=\(stdoutBytes, privacy: .public) stderrBytes=\(stderrBytes, privacy: .public): \(result.stderr, privacy: .public)"
                )
            } else {
                logger.notice(
                    "Custom command succeeded duration=\(Self.formattedDuration(duration), privacy: .public)s stdoutBytes=\(stdoutBytes, privacy: .public) stderrBytes=\(stderrBytes, privacy: .public)"
                )
            }

            if finishAndSendKey.isEnabled {
                // Let the target app finish pasting before sending.
                try await Task.sleep(nanoseconds: 150_000_000)
                CursorPaster.performSendKey(finishAndSendKey)
            }
            return true
        } catch {
            notifyCustomCommandFailure(error, duration: Date().timeIntervalSince(startTime))
            return false
        }
    }

    private func notifyCustomCommandFailure(_ error: Error, duration: TimeInterval? = nil) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if let duration {
            logger.error(
                "Custom command failed duration=\(Self.formattedDuration(duration), privacy: .public)s: \(message, privacy: .public)"
            )
        } else {
            logger.error("Custom command failed: \(message, privacy: .public)")
        }
    }

    private static func formattedDuration(_ duration: TimeInterval) -> String {
        String(format: "%.3f", duration)
    }

    private func paste(
        _ text: String, sendKey requestedSendKey: FinishAndSendKey, explicitSendKey: Bool, playsFeedbackSound: Bool,
        actions: Actions
    ) async -> SessionMetricRecorder.TargetApp? {
        // Fork: captured before the panel is dismissed; see `deliverCustomCommand`.
        let rule = explicitSendKey ? nil : frontmostRule()
        var sendKey = requestedSendKey
        actions.setState(.idle)
        playFeedbackSound(playsFeedbackSound)
        await actions.dismiss()

        guard Self.hasDeliverableText(text) else { return nil }

        let textToPaste = deliverableText(from: text)
        let decision = PinnedDestinationEnterRuleStore.deliveryDecision(
            forRule: rule,
            modeAutoSendKeyIsNone: requestedSendKey == .none,
            globalAutoEnterAfterTranscription: UserDefaults.standard.bool(forKey: "AutoEnterAfterTranscription"),
            globalAppendTrailingSpace: UserDefaults.standard.bool(forKey: "AppendTrailingSpace")
        )
        if rule != nil { sendKey = decision.submit ? .enter : .none }
        let pastedText = textToPaste + (decision.appendSpace ? " " : "")
        if decision.sendInsertPrefix {
            CursorPaster.performInsertModePrefix()
            try? await Task.sleep(nanoseconds: UInt64(Self.insertModeSettleDelaySeconds * 1_000_000_000))
        }

        // Read once, right before pasting: the app in front is the one receiving the text.
        let targetApp = Self.frontmostTargetApp()
        let pasteTask = CursorPaster.startPasteAtCursor(pastedText, sendKey: sendKey)

        Task { @MainActor in
            let pasteOutcome = await pasteTask.value

            if sendKey.isEnabled && pasteOutcome.result.didPostPasteCommand {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if let generation = pasteOutcome.autoLearnGeneration {
                    await AutoLearnService.shared.cancelForAutoSend(generation: generation)
                }
                CursorPaster.performSendKey(sendKey)
            }
        }

        return targetApp
    }

    /// The app in front, unless it is VoiceInk itself. Needs no permission and never blocks.
    private static func frontmostTargetApp() -> SessionMetricRecorder.TargetApp? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            let bundleID = app.bundleIdentifier,
            !bundleID.isEmpty,
            bundleID != Bundle.main.bundleIdentifier
        else {
            return nil
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SessionMetricRecorder.TargetApp(bundleID: bundleID, name: name.isEmpty ? bundleID : name)
    }

    /// False for empty or whitespace-only text, which must never be pasted or submitted.
    nonisolated static func hasDeliverableText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func deliverableText(from text: String) -> String {
        var textToDeliver = text
        if let restrictionMessage = LicenseViewModel.shared.usageRestrictionMessage {
            textToDeliver = """
                \(restrictionMessage)
                \n\(textToDeliver)
                """
        }

        return textToDeliver
    }
}
