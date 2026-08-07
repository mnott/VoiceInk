import Foundation

enum CleanupSettingsKeys {
    static let isTranscriptionCleanupEnabled = "IsTranscriptionCleanupEnabled"
    static let transcriptionRetentionMinutes = "TranscriptionRetentionMinutes"
    static let isAudioCleanupEnabled = "IsAudioCleanupEnabled"
    static let audioRetentionPeriod = "AudioRetentionPeriod"
    static let lastAutomaticAudioCleanupDate = "AudioCleanupLastAutomaticCleanupDate"
}

enum RecorderDisplaySettingsKeys {
    static let showLiveTranscript = "ShowLiveTranscript"
}

enum CloudTranscriptionSettings {
    static let timeoutKey = "CloudTranscriptionTimeout"
    static let defaultTimeout = 30

    static var timeout: TimeInterval {
        let stored = UserDefaults.standard.integer(forKey: timeoutKey)
        return TimeInterval(stored > 0 ? stored : defaultTimeout)
    }
}

enum OnboardingSettings {
    static let completedV2Key = "hasCompletedOnboardingV2"
    static let preparedV2Key = "hasPreparedOnboardingV2"
}

enum PinnedDestinationSettingsKeys {
    /// Whether a pinned iTerm2 session gets its background tinted while pinned - see
    /// `PinnedDestinationManager`'s "iTerm2 session marking" section for the full mechanism.
    /// Defaults to off (see `AppDefaults.registerDefaults` below): this changes the user's
    /// terminal color scheme for as long as the pin lasts, which an app should never start
    /// doing without an explicit opt-in.
    static let highlightPinnedITermSession = "HighlightPinnedITermSession"
}

enum AppDefaults {
    /// Key the pinned-session marker used before it tinted the background: it set an iTerm2
    /// badge variable instead, which only ever showed anything if the user had already wired
    /// that variable into their profile's Badge Text. Kept solely to carry a prior opt-in
    /// across - see `migratePinnedITermMarkerPreference`.
    private static let legacyPinnedITermBadgeKey = "MarkPinnedITermSessionWithBadge"

    /// Carries a user who had already opted into marking the pinned session over to the key
    /// that replaced it. Without this the toggle silently reverts to off on upgrade, and the
    /// feature reads as broken rather than as switched off - which is exactly how it was
    /// reported. Runs once: it only writes when the new key has no value of its own.
    private static func migratePinnedITermMarkerPreference() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: PinnedDestinationSettingsKeys.highlightPinnedITermSession) == nil,
            defaults.object(forKey: legacyPinnedITermBadgeKey) != nil
        else {
            return
        }

        defaults.set(
            defaults.bool(forKey: legacyPinnedITermBadgeKey),
            forKey: PinnedDestinationSettingsKeys.highlightPinnedITermSession
        )
        defaults.removeObject(forKey: legacyPinnedITermBadgeKey)
    }

    static func registerDefaults() {
        AutoLearnSettings.registerDefaults()
        migratePinnedITermMarkerPreference()

        UserDefaults.standard.register(defaults: [
            // Onboarding & General
            OnboardingSettings.completedV2Key: false,
            OnboardingSettings.preparedV2Key: false,
            "enableAnnouncements": true,

            // Clipboard
            "restoreClipboardAfterPaste": true,
            "clipboardRestoreDelay": 2.0,
            SmartPunctuation.settingsKey: false,
            "useAppleScriptPaste": false,

            // Audio & Media
            "isSystemMuteEnabled": true,
            "audioResumptionDelay": 0.0,
            "isPauseMediaEnabled": false,
            CustomSoundManager.SoundType.start.builtInSoundKey: CustomSoundManager.SoundType.start.defaultBuiltInSound
                .rawValue,
            CustomSoundManager.SoundType.stop.builtInSoundKey: CustomSoundManager.SoundType.stop.defaultBuiltInSound
                .rawValue,

            // Recording & Transcription
            "IsTextFormattingEnabled": true,
            "IsVADEnabled": true,
            "SelectedLanguage": "en",
            "AppendTrailingSpace": true,
            "AutoEnterAfterTranscription": false,
            "RecorderType": "mini",
            RecorderDisplaySettingsKeys.showLiveTranscript: true,
            CloudTranscriptionSettings.timeoutKey: CloudTranscriptionSettings.defaultTimeout,

            // Cleanup
            CleanupSettingsKeys.isTranscriptionCleanupEnabled: false,
            CleanupSettingsKeys.transcriptionRetentionMinutes: 1440,
            CleanupSettingsKeys.isAudioCleanupEnabled: false,
            CleanupSettingsKeys.audioRetentionPeriod: 7,

            // Pinned Destination
            PinnedDestinationSettingsKeys.highlightPinnedITermSession: false,

            // UI & Behavior
            "IsMenuBarOnly": false,
            AppAppearancePreference.userDefaultsKey: AppAppearancePreference.system.rawValue,
            AppLanguagePreference.userDefaultsKey: AppLanguagePreference.systemValue,
            // Enhancement
            "SkipShortEnhancement": false,
            "ShortEnhancementWordThreshold": 3,
            EnhancementRequestSettings.timeoutKey: EnhancementRequestSettings.defaultTimeoutSeconds,
            EnhancementRequestSettings.retryOnTimeoutKey: EnhancementRequestSettings.defaultRetryOnTimeout,

            // Model
            "PrewarmModelOnWake": true,

        ])

        PasteMethod.migrateLegacyUserDefaultIfNeeded()
    }
}
