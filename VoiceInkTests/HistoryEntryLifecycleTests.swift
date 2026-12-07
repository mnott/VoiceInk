import Foundation
import SwiftData
import Testing

@testable import VoiceInk

@MainActor
private final class NoWhisperModelProvider: WhisperModelProvider {
    var isModelLoaded: Bool { false }
    var whisperContext: WhisperContext? { nil }
    var loadedWhisperModel: WhisperModelFile? { nil }
    var availableModels: [WhisperModelFile] { [] }
}

/// Meeting History entries are stamped with the stop time; empty dictations are discarded.
@MainActor
struct HistoryEntryLifecycleTests {
    @Test func meetingEntryIsStampedWithStopTimeNotStart() {
        let started = Date(timeIntervalSince1970: 1_000_000)
        let stopped = started.addingTimeInterval(47 * 60)
        let meetingID = UUID()
        let entry = VoiceInkEngine.makeMeetingTranscription(
            hasSpeech: true, duration: 47 * 60, recordingURL: URL(fileURLWithPath: "/tmp/meeting-test.wav"),
            modelName: "m", stoppedAt: stopped, meetingID: meetingID)

        #expect(entry.timestamp == stopped)
        #expect(entry.timestamp != started)
        #expect(entry.id == meetingID)
        #expect(entry.isMeetingRecording)
        // The start stays derivable from the stored duration for anything that needs it.
        #expect(entry.timestamp.addingTimeInterval(-entry.duration) == started)
    }

    @Test func emptyDictationIsRemovedWithItsAudio() throws {
        let context = ModelContext(
            try ModelContainer(for: Transcription.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let pipeline = TranscriptionPipeline(
            modelContext: context,
            serviceRegistry: TranscriptionServiceRegistry(
                modelProvider: NoWhisperModelProvider(), modelsDirectory: FileManager.default.temporaryDirectory,
                modelContext: context),
            enhancementService: nil)

        let emptyAudio = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID()).wav")
        let keptAudio = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID()).wav")
        try Data([0]).write(to: emptyAudio)
        try Data([0]).write(to: keptAudio)
        defer { try? FileManager.default.removeItem(at: keptAudio) }

        let empty = Transcription(text: "", duration: 9, audioFileURL: emptyAudio.absoluteString)
        let kept = Transcription(text: "hello", duration: 3, audioFileURL: keptAudio.absoluteString)
        context.insert(empty)
        context.insert(kept)
        try context.save()

        var deletedPosts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .transcriptionDeleted, object: nil, queue: nil
        ) { _ in deletedPosts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        pipeline.discardEmptyDictation(empty, audioURL: emptyAudio)

        let remaining = try context.fetch(FetchDescriptor<Transcription>())
        #expect(remaining.map(\.id) == [kept.id])
        #expect(!FileManager.default.fileExists(atPath: emptyAudio.path))
        #expect(FileManager.default.fileExists(atPath: keptAudio.path))
        #expect(deletedPosts == 1)
    }
}
