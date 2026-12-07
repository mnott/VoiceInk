import Foundation
import Testing

@testable import VoiceInk

extension SharedSpeakerLibrarySuites {
/// Speaker fingerprints in the Settings Export/Import: `SpeakerVoiceBackup` round-trips through
/// `BackupFile` JSON (embeddings, not .wav clips), backups written before the section existed
/// still decode, and the import MERGES into `SpeakerLibraryStore` instead of replacing it - a
/// backed-up id that already exists locally keeps the local embedding and only adopts a missing
/// name / "me" flag (see `SpeakerLibraryStore.mergeImported`). Runs against
/// `SpeakerLibraryStore.shared` (its init is private) like the other library suites; every voice
/// a test touches carries a per-run unique id and is deleted again, and a displaced "me" flag is
/// restored, so the developer's real library is left as it was.
@MainActor
struct MeetingSpeakerBackupTests {
    private func backupVoice(
        id: String, name: String?, embedding: [Float], isMe: Bool = false, count: Int = 1
    ) -> SpeakerVoiceBackup {
        SpeakerVoiceBackup(
            voice: SpeakerVoice(
                id: id, name: name, embedding: embedding, embeddingCount: count, sampleClipFileNames: [],
                firstHeard: Date(timeIntervalSince1970: 1000), lastHeard: Date(timeIntervalSince1970: 2000),
                meetingIDs: [UUID()], isMe: isMe))
    }

    private func backupFile(speakerLibrary: [SpeakerVoiceBackup]) -> BackupFile {
        BackupFile(
            version: "2.2.1", customPrompts: [], modeConfigs: [], modeShortcuts: nil, vocabularyWords: nil,
            wordReplacements: nil, generalSettings: nil, customEmojis: nil, customCloudModels: nil,
            speakerLibrary: speakerLibrary)
    }

    private func uniqueID() -> String { "spk-" + UUID().uuidString.prefix(6) }

    @Test func backupFileRoundTripsTwoVoicesThroughJSON() throws {
        let file = backupFile(speakerLibrary: [
            backupVoice(id: "spk-aaaa", name: "Anna", embedding: [0.25, -0.5, 1], count: 3),
            backupVoice(id: "spk-bbbb", name: nil, embedding: [1, 0, 0], isMe: true),
        ])

        let data = try JSONEncoder().encode(file)
        let decoded = try JSONDecoder().decode(BackupFile.self, from: data)

        let voices = decoded.speakerLibrary
        #expect(voices?.count == 2)
        #expect(voices?[0].id == "spk-aaaa")
        #expect(voices?[0].name == "Anna")
        #expect(voices?[0].embedding == [0.25, -0.5, 1])
        #expect(voices?[0].embeddingCount == 3)
        #expect(voices?[0].isMe == false)
        #expect(voices?[1].isMe == true, "the me flag survives the round trip")
        #expect(voices?[1].name == nil)
        #expect(voices?[1].lastHeard == Date(timeIntervalSince1970: 2000))
    }

    @Test func backupWrittenBeforeTheSectionExistedDecodesWithNilSpeakerLibrary() throws {
        // Mirrors a v2.1.2-era backup: no `speakerLibrary` key at all.
        let legacyJSON = """
            {
                "version": "2.1.2",
                "customPrompts": [],
                "modeConfigs": []
            }
            """
        let decoded = try JSONDecoder().decode(BackupFile.self, from: Data(legacyJSON.utf8))
        #expect(decoded.speakerLibrary == nil)
    }

    @Test func importingAnEmptySectionChangesNothing() {
        let library = SpeakerLibraryStore.shared
        let before = library.voices
        library.mergeImported(voices: [])
        #expect(library.voices == before, "an empty/absent section is a no-op")
    }

    @Test func importingUnknownIDsRegistersCliplessMeetinglessVoices() {
        let library = SpeakerLibraryStore.shared
        let id = uniqueID()
        defer { library.delete(id: id) }

        library.mergeImported(voices: [backupVoice(id: id, name: "Anna", embedding: [0.5, 0.5, 0.5], count: 7)])

        let voice = library.voice(for: id)
        #expect(voice?.name == "Anna")
        #expect(voice?.embedding == [0.5, 0.5, 0.5])
        #expect(voice?.embeddingCount == 7)
        #expect(voice?.sampleClipFileNames.isEmpty == true, "backups carry no .wav clips")
        #expect(voice?.meetingIDs.isEmpty == true, "meeting membership belongs to the exporting machine")
    }

    @Test func idCollisionKeepsTheLocalVoiceAndAdoptsOnlyMissingNameAndMeFlag() {
        let library = SpeakerLibraryStore.shared
        let localID = uniqueID()
        let priorMeID = library.voices.first(where: \.isMe)?.id
        defer {
            library.delete(id: localID)
            if let priorMeID {
                library.setIsMe(id: priorMeID, isMe: true)
            } else if let me = library.voices.first(where: \.isMe) {
                library.setIsMe(id: me.id, isMe: false)
            }
        }

        library.mergeImported(voices: [backupVoice(id: localID, name: nil, embedding: [1, 0, 0])])
        let localBefore = library.voice(for: localID)
        library.setIsMe(id: localID, isMe: false)

        // Same id, but the backup's embedding differs and its name/flag are set.
        library.mergeImported(voices: [backupVoice(id: localID, name: "Anna", embedding: [0, 1, 0], isMe: true)])

        let merged = library.voice(for: localID)
        #expect(merged?.embedding == localBefore?.embedding, "the local embedding is NEVER overwritten")
        #expect(merged?.embeddingCount == localBefore?.embeddingCount)
        #expect(merged?.name == "Anna", "a missing name is adopted")
        #expect(merged?.isMe == true, "a backed-up me flag adopts onto the local voice")
        #expect(library.voices.filter(\.isMe).map(\.id) == [localID], "single-isMe holds after the merge")
    }

    @Test func anImportedMeVoiceClearsThePreviousOne() {
        let library = SpeakerLibraryStore.shared
        let importedID = uniqueID()
        let priorMeID = library.voices.first(where: \.isMe)?.id
        defer {
            library.delete(id: importedID)
            if let priorMeID {
                library.setIsMe(id: priorMeID, isMe: true)
            } else if let me = library.voices.first(where: \.isMe) {
                library.setIsMe(id: me.id, isMe: false)
            }
        }

        library.mergeImported(voices: [backupVoice(id: importedID, name: nil, embedding: [1, 1, 0], isMe: true)])

        #expect(library.voice(for: importedID)?.isMe == true)
        #expect(library.voices.filter(\.isMe).map(\.id) == [importedID], "exactly one me voice after import")
    }
}
}
