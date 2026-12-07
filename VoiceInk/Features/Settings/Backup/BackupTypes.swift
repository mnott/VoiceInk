import Foundation

enum BackupCategory: String, CaseIterable, Hashable {
    case general
    case prompts
    case modes
    case dictionary
    case customModels
    case speakerLibrary

    var title: String {
        switch self {
        case .general:
            return String(localized: "General Settings")
        case .prompts:
            return String(localized: "Custom Prompts")
        case .modes:
            return String(localized: "Modes")
        case .dictionary:
            return String(localized: "Dictionary")
        case .customModels:
            return String(localized: "Custom Model Definitions")
        case .speakerLibrary:
            return String(localized: "Speaker Library")
        }
    }
}

struct CustomModelBackup: Codable {
    let id: UUID
    let name: String
    let displayName: String
    let description: String
    let apiEndpoint: String
    let modelName: String
    let isMultilingualModel: Bool
    let supportedLanguages: [String: String]
    let apiKey: String?

    init(model: CustomCloudModel) {
        self.id = model.id
        self.name = model.name
        self.displayName = model.displayName
        self.description = model.description
        self.apiEndpoint = model.apiEndpoint
        self.modelName = model.modelName
        self.isMultilingualModel = model.isMultilingualModel
        self.supportedLanguages = model.supportedLanguages
        self.apiKey = nil
    }

    func makeModel() -> CustomCloudModel {
        let model = CustomCloudModel(
            id: id,
            name: name,
            displayName: displayName,
            description: description,
            apiEndpoint: apiEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            modelName: modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            isMultilingual: isMultilingualModel,
            supportedLanguages: supportedLanguages
        )

        if let apiKey, !apiKey.isEmpty {
            APIKeyManager.shared.saveCustomModelAPIKey(apiKey, forModelId: id)
        }

        return model
    }
}

struct GeneralBackup: Codable {
    let primaryRecordingShortcut: ShortcutBackup?
    let secondaryRecordingShortcut: ShortcutBackup?
    let pasteLastTranscriptionShortcut: ShortcutBackup?
    let pasteLastEnhancementShortcut: ShortcutBackup?
    let retryLastTranscriptionShortcut: ShortcutBackup?
    let cancelRecorderShortcut: ShortcutBackup?
    let openHistoryWindowShortcut: ShortcutBackup?
    let quickAddToDictionaryShortcut: ShortcutBackup?
    let primaryRecordingShortcutRawValue: String?
    let secondaryRecordingShortcutRawValue: String?
    let primaryRecordingShortcutModeRawValue: String?
    let secondaryRecordingShortcutModeRawValue: String?
    let launchAtLoginEnabled: Bool?
    let isMenuBarOnly: Bool?
    let recorderType: String?
    let appAppearancePreference: String?
    let appLanguagePreference: String?
    let isTranscriptionCleanupEnabled: Bool?
    let transcriptionRetentionMinutes: Int?
    let isAudioCleanupEnabled: Bool?
    let audioRetentionPeriod: Int?

    let isSystemMuteEnabled: Bool?
    let isPauseMediaEnabled: Bool?
    let audioResumptionDelay: Double?
    let isTextFormattingEnabled: Bool?
    let autoEnterAfterTranscription: Bool?
    let appendTrailingSpace: Bool?
    let isExperimentalFeaturesEnabled: Bool?
    let restoreClipboardAfterPaste: Bool?
    let clipboardRestoreDelay: Double?
    let pasteMethod: String?
    let smartPunctuationEnabled: Bool?
    let finishAndSendKey: String?
    let isAutoLearnDictionaryEnabled: Bool?
    let autoLearnMinimumCorrections: Int?
    let autoLearnAIReviewMode: String?

    // Pinned destination, grouped together so the feature reads as one coherent block in
    // the backup file rather than being scattered across it. `pinnedDestinationEnterRules`
    // is exported as structured JSON (the type is already Codable) rather than as an opaque
    // blob, on the theory that a backup a human can read - and edit, if something needs
    // fixing by hand - is worth more than one they cannot.
    let pinDestinationShortcut: ShortcutBackup?
    let pinnedDestinationEnterRules: [PinnedDestinationEnterRule]?
    let highlightPinnedITermSession: Bool?
    let pinnedITermTintColorHex: String?

    let meetingCaptureShortcut: ShortcutBackup?
    let meetingChunkShortcut: ShortcutBackup?
    let nameSpeakerShortcut: ShortcutBackup?

    // All bindings (0..n) for the meeting actions - see `ShortcutStore`. The singular fields
    // above still carry the first binding for anything reading an older-format backup; these
    // carry the rest. All are optional so a backup written before multiple bindings (or before
    // `nameSpeaker` existed) still imports.
    let meetingCaptureShortcuts: [ShortcutBackup]?
    let meetingChunkShortcuts: [ShortcutBackup]?
    let nameSpeakerShortcuts: [ShortcutBackup]?

    let sendMeetingChunksAutomatically: Bool?
}

struct WordBackup: Codable {
    let word: String

    init(word: String) {
        self.word = word
    }
}

/// One remembered voice of the speaker library, as carried in a settings backup. Deliberately
/// WITHOUT the sample .wav clips (their bytes would dominate the file; the embedding alone is
/// what matching needs - see `SpeakerMatching`) and without `meetingIDs` (those belong to the
/// exporting machine's History). Import merges - see `SpeakerLibraryStore.mergeImported`.
struct SpeakerVoiceBackup: Codable {
    let id: String
    let name: String?
    let embedding: [Float]
    let embeddingCount: Int
    let isMe: Bool
    let firstHeard: Date
    let lastHeard: Date

    init(voice: SpeakerVoice) {
        self.id = voice.id
        self.name = voice.name
        self.embedding = voice.embedding
        self.embeddingCount = voice.embeddingCount
        self.isMe = voice.isMe
        self.firstHeard = voice.firstHeard
        self.lastHeard = voice.lastHeard
    }
}

struct BackupFile: Codable {
    let version: String
    let customPrompts: [CustomPrompt]
    let modeConfigs: [ModeConfig]
    let modeShortcuts: [String: ShortcutBackup]?
    let vocabularyWords: [WordBackup]?
    let wordReplacements: [String: String]?
    let generalSettings: GeneralBackup?
    let customEmojis: [String]?
    let customCloudModels: [CustomModelBackup]?
    let speakerLibrary: [SpeakerVoiceBackup]?

    private enum CodingKeys: String, CodingKey {
        case version, customPrompts, modeConfigs, modeShortcuts, vocabularyWords, wordReplacements, generalSettings,
            customEmojis, customCloudModels, speakerLibrary
        case legacyModeConfigs = "powerModeConfigs"
        case legacyModeShortcuts = "powerModeShortcuts"
    }

    init(
        version: String, customPrompts: [CustomPrompt], modeConfigs: [ModeConfig],
        modeShortcuts: [String: ShortcutBackup]?, vocabularyWords: [WordBackup]?, wordReplacements: [String: String]?,
        generalSettings: GeneralBackup?, customEmojis: [String]?, customCloudModels: [CustomModelBackup]?,
        speakerLibrary: [SpeakerVoiceBackup]? = nil
    ) {
        self.version = version
        self.customPrompts = customPrompts
        self.modeConfigs = modeConfigs
        self.modeShortcuts = modeShortcuts
        self.vocabularyWords = vocabularyWords
        self.wordReplacements = wordReplacements
        self.generalSettings = generalSettings
        self.customEmojis = customEmojis
        self.customCloudModels = customCloudModels
        self.speakerLibrary = speakerLibrary
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? "0.0.0"
        customPrompts = try container.decodeIfPresent([CustomPrompt].self, forKey: .customPrompts) ?? []
        modeConfigs =
            try container.decodeIfPresent([ModeConfig].self, forKey: .modeConfigs)
            ?? container.decodeIfPresent([ModeConfig].self, forKey: .legacyModeConfigs)
            ?? []
        modeShortcuts =
            try container.decodeIfPresent([String: ShortcutBackup].self, forKey: .modeShortcuts)
            ?? container.decodeIfPresent([String: ShortcutBackup].self, forKey: .legacyModeShortcuts)
        vocabularyWords = try container.decodeIfPresent([WordBackup].self, forKey: .vocabularyWords)
        wordReplacements = try container.decodeIfPresent([String: String].self, forKey: .wordReplacements)
        generalSettings = try container.decodeIfPresent(GeneralBackup.self, forKey: .generalSettings)
        customEmojis = try container.decodeIfPresent([String].self, forKey: .customEmojis)
        customCloudModels = try container.decodeIfPresent([CustomModelBackup].self, forKey: .customCloudModels)
        speakerLibrary = try container.decodeIfPresent([SpeakerVoiceBackup].self, forKey: .speakerLibrary)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(customPrompts, forKey: .customPrompts)
        try container.encode(modeConfigs, forKey: .modeConfigs)
        try container.encodeIfPresent(modeShortcuts, forKey: .modeShortcuts)
        try container.encodeIfPresent(vocabularyWords, forKey: .vocabularyWords)
        try container.encodeIfPresent(wordReplacements, forKey: .wordReplacements)
        try container.encodeIfPresent(generalSettings, forKey: .generalSettings)
        try container.encodeIfPresent(customEmojis, forKey: .customEmojis)
        try container.encodeIfPresent(customCloudModels, forKey: .customCloudModels)
        try container.encodeIfPresent(speakerLibrary, forKey: .speakerLibrary)
    }
}
