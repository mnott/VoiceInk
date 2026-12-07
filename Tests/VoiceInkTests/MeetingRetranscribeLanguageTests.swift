import Foundation
import Testing

@testable import VoiceInk

/// Re-transcription language context, builder-level proof (no ASR run). The normal (non-meeting)
/// path (`AudioTranscriptionService.retranscribeAudio`) builds its `TranscriptionRequestContext`
/// from the same dictation language source as every other path - the active mode's
/// `selectedLanguage`, validated for the model (`ModeRuntimeResolver`'s rule) - instead of the raw
/// `UserDefaults "SelectedLanguage"`/`"auto"` fallback it used before. The meeting path always
/// autodetects: `meetingRetranscriptionRequestContext` pins language `nil` no matter what the
/// dictation mode says, since an imported recording's speakers may mix languages.
@MainActor
struct MeetingRetranscribeLanguageTests {
    private let parakeet = FluidAudioModel(
        name: "parakeet-eow-ml", displayName: "Parakeet", description: "test", size: "s", speed: 1, accuracy: 1,
        ramUsage: 1, supportedLanguages: LanguageDictionary.forProvider(isMultilingual: true, provider: .fluidAudio))

    @Test func normalRetranscriptionCarriesDictationLanguage() {
        let mode = ModeConfig(name: "Meetings", isAIEnhancementEnabled: false, selectedLanguage: "de")
        let context = AudioTranscriptionService.retranscriptionRequestContext(for: parakeet, mode: mode)

        #expect(context.language == "de", "the normal re-transcription must carry the dictation language, not autodetect")
        #expect(context.prompt == nil, "only Whisper models carry the transcription prompt")
    }

    @Test func languageSurvivesWhenModeOmitsIt() {
        // No usable mode language: the same builder must still yield the model-compatible
        // fallback ("auto" for multilingual Parakeet), never nil and never a mismatched language.
        let mode = ModeConfig(name: "Plain", isAIEnhancementEnabled: false, selectedLanguage: "xx-Invalid")
        let context = AudioTranscriptionService.retranscriptionRequestContext(for: parakeet, mode: mode)
        #expect(context.language == "auto")
    }

    @Test func whisperRetranscriptionKeepsPrompt() {
        let whisper = WhisperModel(
            name: "test-model", displayName: "test", size: "s",
            supportedLanguages: LanguageDictionary.forProvider(isMultilingual: true, provider: .whisper),
            description: "test", speed: 1, accuracy: 1, ramUsage: 1)
        let mode = ModeConfig(name: "Dictation", isAIEnhancementEnabled: false, selectedLanguage: "de")
        let previous = UserDefaults.standard.object(forKey: "CustomLanguagePrompts")
        UserDefaults.standard.set(["de": "prompt-text"], forKey: "CustomLanguagePrompts")
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: "CustomLanguagePrompts")
            } else {
                UserDefaults.standard.removeObject(forKey: "CustomLanguagePrompts")
            }
        }

        let context = AudioTranscriptionService.retranscriptionRequestContext(for: whisper, mode: mode)
        #expect(context.language == "de")
        #expect(context.prompt == "prompt-text")
    }

    @Test func meetingRetranscriptionAlwaysAutodetects() {
        let context = AudioTranscriptionService.meetingRetranscriptionRequestContext(for: parakeet)
        #expect(context.language == nil, "the meeting re-transcribe path must autodetect per clip, never pin a language")
        #expect(context.prompt == nil, "only Whisper models carry the transcription prompt")
    }

    @Test func meetingRetranscriptionIgnoresDictationModeForLanguage() {
        // The mode's language is simply not consulted - with autodetect-only language and a
        // Whisper model, only the prompt survives.
        let whisper = WhisperModel(
            name: "test-model", displayName: "test", size: "s",
            supportedLanguages: LanguageDictionary.forProvider(isMultilingual: true, provider: .whisper),
            description: "test", speed: 1, accuracy: 1, ramUsage: 1)
        UserDefaults.standard.set("prompt-text", forKey: "TranscriptionPrompt")
        defer { UserDefaults.standard.removeObject(forKey: "TranscriptionPrompt") }

        let context = AudioTranscriptionService.meetingRetranscriptionRequestContext(for: whisper)
        #expect(context.language == nil)
        #expect(context.prompt == "prompt-text")
    }
}
