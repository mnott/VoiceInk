import AppKit
import Foundation
import os
import UniformTypeIdentifiers

/// The speaker library's OWN backup format - model-independent and clip-carrying, deliberately
/// separate from the settings backup (whose speaker section is now export-side gone; imports of
/// it stay tolerated - see `SpeakerLibraryStore.mergeImported`). One export is a SINGLE archive,
/// `VoiceInk-SpeakerLibrary-YYYY-MM-dd_HH-mm.zip`, written where the user chose: `library.json`
/// (the voices plus the embedding-model stamp) plus `clips/` with the raw 16 kHz enrollment .wav
/// files, packed with /usr/bin/zip. If zip is somehow unavailable, the pre-archive fallback pair
/// - `<stem>.voices.json` plus a sibling `<stem>.clips/` folder - is written instead (logged with
/// a .notice). Import accepts both shapes: the archive (extracted with /usr/bin/unzip) and the
/// legacy json + sidecar folder; missing clip files import the voice embedding-only, never
/// crashing.
enum SpeakerLibraryBackup {
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "SpeakerLibraryBackup")

    static let formatID = "voiceink-speaker-library"
    static let version = 1
    private static let jsonSuffix = ".voices.json"
    private static let clipsSuffix = ".clips"
    static let zipTool = "/usr/bin/zip"
    static let unzipTool = "/usr/bin/unzip"

    enum BackupError: LocalizedError {
        case toolUnavailable(String)
        case toolFailed(String, exitCode: Int32)

        var errorDescription: String? {
            switch self {
            case .toolUnavailable(let tool):
                String(format: String(localized: "%@ is not available on this Mac."), tool)
            case .toolFailed(let tool, let exitCode):
                String(format: String(localized: "%@ failed with exit code %d."), tool, Int(exitCode))
            }
        }
    }

    /// One voice as carried in the export: embeddings plus the NAMES of its enrollment clips
    /// (the .wav bytes live inside the archive's `clips/` folder).
    struct Voice: Codable {
        let id: String
        let name: String?
        let isMe: Bool
        let embedding: [Float]
        let embeddingCount: Int
        let firstHeard: Date
        let lastHeard: Date
        let enrollmentClipFileNames: [String]

        init(
            id: String, name: String?, isMe: Bool, embedding: [Float], embeddingCount: Int, firstHeard: Date,
            lastHeard: Date, enrollmentClipFileNames: [String]
        ) {
            self.id = id
            self.name = name
            self.isMe = isMe
            self.embedding = embedding
            self.embeddingCount = embeddingCount
            self.firstHeard = firstHeard
            self.lastHeard = lastHeard
            self.enrollmentClipFileNames = enrollmentClipFileNames
        }

        init(voice: SpeakerVoice) {
            self.id = voice.id
            self.name = voice.name
            self.isMe = voice.isMe
            self.embedding = voice.embedding
            self.embeddingCount = voice.embeddingCount
            self.firstHeard = voice.firstHeard
            self.lastHeard = voice.lastHeard
            self.enrollmentClipFileNames = voice.enrollmentClipFileNames
        }
    }

    struct File: Codable {
        let format: String
        let version: Int
        let embeddingModel: String?
        let voices: [Voice]
    }

    /// The clips folder a LEGACY `jsonURL` belongs to: "X.voices.json" -> sibling "X.clips". A
    /// renamed .json falls back to "<file name minus .json>.clips", so the sidecar stays findable
    /// as long as the pair travelled together.
    static func clipsDirectory(forJSON jsonURL: URL) -> URL {
        let name = jsonURL.lastPathComponent
        let stem =
            name.hasSuffix(jsonSuffix)
            ? String(name.dropLast(jsonSuffix.count))
            : String(name.dropLast(".json".count))
        return jsonURL.deletingLastPathComponent().appendingPathComponent(stem + clipsSuffix, isDirectory: true)
    }

    /// The archive name an export suggests: "VoiceInk-SpeakerLibrary-YYYY-MM-dd_HH-mm.zip".
    static func suggestedArchiveName(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return "VoiceInk-SpeakerLibrary-\(formatter.string(from: now)).zip"
    }

    // MARK: - Export

    @MainActor
    static func exportLibrary(_ library: SpeakerLibraryStore) {
        let voiceCount = library.voices.count
        guard voiceCount > 0 else {
            alert(title: String(localized: "Nothing to Export"), message: String(localized: "No voices identified yet."))
            return
        }

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [UTType.zip]
        savePanel.nameFieldStringValue = suggestedArchiveName()
        savePanel.title = String(localized: "Export Speaker Library")
        savePanel.message = String(
            localized: "Choose a location for the archive. It contains the library and the raw enrollment audio.")

        DispatchQueue.main.async {
            guard savePanel.runModal() == .OK, let url = savePanel.url else { return }
            do {
                let (clips, zipped) = try exportPayload(library, to: url)
                logger.notice(
                    "Exported speaker library: \(voiceCount, privacy: .public) voice(s), \(clips, privacy: .public) clip(s) to \(url.lastPathComponent, privacy: .public)\(zipped ? "" : " (legacy pair, zip unavailable)")")
                alert(
                    title: String(localized: "Export Successful"),
                    message: String(
                        format: String(localized: "Exported %d voice(s) and %d enrollment clip(s)."),
                        voiceCount, clips))
            } catch {
                logger.error("Speaker library export failed: \(error, privacy: .public)")
                alert(
                    title: String(localized: "Export Error"),
                    message: String(
                        format: String(localized: "Could not export the speaker library: %@"),
                        error.localizedDescription))
            }
        }
    }

    /// The export work behind `exportLibrary`'s save panel - and the view-facing entry the tests
    /// drive (same function, minus the panel). Writes the single zip archive at `url`, or the
    /// legacy `<stem>.voices.json` + `<stem>.clips` pair when /usr/bin/zip is genuinely unusable
    /// from this process (see `toolAvailable`). Returns the packed clip count and whether a zip
    /// was produced.
    @discardableResult
    @MainActor
    static func exportPayload(_ library: SpeakerLibraryStore, to url: URL) throws -> (clips: Int, zipped: Bool) {
        // Voices enrolled before the clip store existed otherwise export zero clips (see
        // `SpeakerLibraryStore.adoptLegacyPreviewClips`); idempotent.
        library.adoptLegacyPreviewClips()
        let file = File(
            format: formatID, version: version, embeddingModel: library.embeddingModel,
            voices: library.voices.map(Voice.init))
        guard toolAvailable(zipTool) else {
            // Not a stock-macOS situation; degrade to the pair the old builds wrote.
            logger.notice("zip unavailable - falling back to the legacy .voices.json + .clips pair.")
            let copied = try writeLegacyPair(
                to: url.deletingPathExtension().appendingPathExtension("voices.json"), file: file,
                clipsSource: SpeakerLibraryStore.clipsDirectory)
            return (copied, false)
        }
        let packed = try writeArchive(to: url, file: file, clipsSource: SpeakerLibraryStore.clipsDirectory)
        return (packed, true)
    }

    /// Availability decided by EXECUTING the tool rather than trusting a stat: `zip -v` prints
    /// its version and exits 0, so a spawn failure or any other exit means the tool is unusable
    /// from this process - absent, or restricted in ways `isExecutableFile` cannot see (which is
    /// how an app-context export once degraded to the legacy pair despite the binary being
    /// there). Absolute path in, no PATH lookup.
    static func toolAvailable(_ tool: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: tool) else { return false }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: tool)
        probe.arguments = ["-v"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { return false }
        probe.waitUntilExit()
        return probe.terminationStatus == 0
    }

    /// Packs `file` (as `library.json`) plus the .wav clips it names - resolved from
    /// `clipsSource` - into a single zip archive at `zipURL`, via /usr/bin/zip. Returns the
    /// number of clips packed. Dangling clip names are skipped, never crashed on.
    static func writeArchive(to zipURL: URL, file: File, clipsSource: URL) throws -> Int {
        guard FileManager.default.isExecutableFile(atPath: zipTool) else {
            throw BackupError.toolUnavailable(zipTool)
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(
            "voiceink-export-\(UUID().uuidString)", isDirectory: true)
        let clipsDestination = staging.appendingPathComponent("clips", isDirectory: true)
        try FileManager.default.createDirectory(at: clipsDestination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        var packed = 0
        for voice in file.voices {
            for fileName in voice.enrollmentClipFileNames {
                let source = clipsSource.appendingPathComponent(fileName)
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                try FileManager.default.copyItem(at: source, to: clipsDestination.appendingPathComponent(fileName))
                packed += 1
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        try encoder.encode(file).write(to: staging.appendingPathComponent("library.json"))

        if FileManager.default.fileExists(atPath: zipURL.path) {
            try FileManager.default.removeItem(at: zipURL)
        }
        try runTool(zipTool, ["-r", zipURL.path, "library.json", "clips"], workingDirectory: staging)
        return packed
    }

    /// The pre-archive fallback: `<stem>.voices.json` plus a sibling `<stem>.clips/` folder -
    /// the pair the first export format wrote. Only reachable when /usr/bin/zip is unavailable.
    static func writeLegacyPair(to jsonURL: URL, file: File, clipsSource: URL) throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        try encoder.encode(file).write(to: jsonURL)
        let clipsDestination = clipsDirectory(forJSON: jsonURL)
        try FileManager.default.createDirectory(at: clipsDestination, withIntermediateDirectories: true)
        var copied = 0
        for voice in file.voices {
            for fileName in voice.enrollmentClipFileNames {
                let source = clipsSource.appendingPathComponent(fileName)
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                try FileManager.default.copyItem(at: source, to: clipsDestination.appendingPathComponent(fileName))
                copied += 1
            }
        }
        return copied
    }

    // MARK: - Import

    @MainActor
    static func importLibrary(_ library: SpeakerLibraryStore) {
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [UTType.zip, UTType.json]
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.title = String(localized: "Import Speaker Library")
        openPanel.message = String(
            localized: "Choose a VoiceInk-SpeakerLibrary archive (.zip); legacy .voices.json exports are still accepted.")

        guard openPanel.runModal() == .OK, let url = openPanel.url else { return }

        do {
            let (file, clipsDirectory, extracted) = try readPayload(at: url)
            if let extracted { defer { try? FileManager.default.removeItem(at: extracted) } }
            guard file.format == formatID else {
                alert(
                    title: String(localized: "Import Error"),
                    message: String(localized: "This file is not a VoiceInk speaker library export."))
                return
            }
            // Explicit choice: Merge keeps everything local and only adds (the old semantics);
            // Replace wipes the library and imports exactly what the archive contains - the
            // faithful round-trip. Cancel aborts without touching anything.
            guard let replaceLibrary = importModeAlert() else { return }
            let (voices, clips) =
                replaceLibrary
                ? replace(file: file, clipsDirectory: clipsDirectory, into: library)
                : merge(file: file, clipsDirectory: clipsDirectory, into: library)
            logger.notice(
                "Imported speaker library: \(voices, privacy: .public) voice(s), \(clips, privacy: .public) clip(s) from \(url.lastPathComponent, privacy: .public)")
            alert(
                title: String(localized: "Import Successful"),
                message: String(
                    format: String(localized: "Imported %d voice(s) and %d enrollment clip(s)."), voices, clips))

            // A library exported under a DIFFERENT embedding model arrives with fingerprints this
            // app's model can't keep - regenerate from the imported clips, exactly like the
            // load-time pass.
            if library.needsReenrollment(to: MeetingSpeakerEmbeddingModels.embeddingModelID) {
                let store = library
                Task {
                    await store.reenrollEmbeddings(to: MeetingSpeakerEmbeddingModels.embeddingModelID) {
                        await MeetingSpeakerEmbedder.shared.embedding(for: $0)
                    }
                }
            } else if library.embeddingModel == nil, file.embeddingModel != nil {
                library.setEmbeddingModel(MeetingSpeakerEmbeddingModels.embeddingModelID)
            }
        } catch {
            logger.error("Speaker library import failed: \(error, privacy: .public)")
            alert(
                title: String(localized: "Import Error"),
                message: String(
                    format: String(localized: "Could not import the speaker library: %@"),
                    error.localizedDescription))
        }
    }

    /// The payload at `url`: the single zip archive (`library.json` + `clips/*.wav`, extracted
    /// with /usr/bin/unzip into a fresh temp directory the CALLER removes - `extracted`) or the
    /// legacy `.voices.json` with its optional sibling `.clips` folder (`extracted == nil`).
    /// Returns the decoded file plus the directory its clip names resolve against.
    static func readPayload(at url: URL) throws -> (file: File, clipsDirectory: URL?, extracted: URL?) {
        if url.pathExtension.lowercased() == "zip" {
            guard toolAvailable(unzipTool) else {
                throw BackupError.toolUnavailable(unzipTool)
            }
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(
                "voiceink-import-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try runTool(unzipTool, ["-o", url.path, "-d", destination.path])
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: destination.appendingPathComponent("library.json")))
            return (file, destination.appendingPathComponent("clips", isDirectory: true), destination)
        }
        // Legacy shape: the json plus, if it travelled along, its sibling clips folder - merge
        // skips missing/absent clips on its own.
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        return (file, clipsDirectory(forJSON: url), nil)
    }

    /// The import-mode dialog behind the import panel: `true` = Replace Library, `false` =
    /// Merge, `nil` = Cancel. Merge is the default button (Return keeps the library); the
    /// destructive Replace needs a deliberate click.
    @MainActor
    private static func importModeAlert() -> Bool? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Import Speaker Library")
        alert.informativeText = String(
            localized:
                "Merge adds the archive's voices to the existing library. Replace deletes every voice and enrollment sample already stored, then imports exactly what the archive contains."
        )
        alert.addButton(withTitle: String(localized: "Merge"))
        alert.addButton(withTitle: String(localized: "Replace Library")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return false
        case .alertSecondButtonReturn: return true
        default: return nil
        }
    }

    /// The Replace path: wipes the library - voices and their clip files, see
    /// `SpeakerLibraryStore.deleteAll` - then merges the archive into the emptied store, so the
    /// library ends up holding exactly what the zip contains. The round-trip guarantee for a
    /// library that drifted (crossed samples, stale voices). Returns `merge`'s counts.
    @MainActor
    static func replace(file: File, clipsDirectory: URL?, into library: SpeakerLibraryStore) -> (
        voices: Int, clips: Int
    ) {
        library.deleteAll()
        return merge(file: file, clipsDirectory: clipsDirectory, into: library)
    }

    // MARK: - Shared helpers

    /// Runs `tool` with `arguments` (optionally rooted at `workingDirectory`), capturing its
    /// combined output; a non-zero exit throws with that output.
    private static func runTool(_ tool: String, _ arguments: [String], workingDirectory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            logger.error(
                "\(tool, privacy: .public) \(arguments.joined(separator: " "), privacy: .public) failed: \(String(data: output, encoding: .utf8) ?? "", privacy: .public)")
            throw BackupError.toolFailed(tool, exitCode: process.terminationStatus)
        }
    }

    @MainActor
    private static func alert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    /// Merges an imported library file into the store: a voice whose id exists locally stays
    /// local (only a missing name / "me" flag is adopted - the same rule as
    /// `SpeakerLibraryStore.mergeImported`); anything else registers as a new voice with its
    /// enrollment clips COPIED in from `clipsDirectory` (missing files import embedding-only).
    /// Clip metadata (length/RMS, for the budget policy) is computed from the copied audio.
    /// Returns (imported voice count, copied clip count).
    @MainActor
    static func merge(file: File, clipsDirectory: URL?, into library: SpeakerLibraryStore) -> (
        voices: Int, clips: Int
    ) {
        var copiedClips = 0
        var importedVoices = 0
        for backup in file.voices {
            if library.voice(for: backup.id) != nil {
                if library.name(for: backup.id) == nil { library.rename(id: backup.id, to: backup.name) }
                if backup.isMe { library.setIsMe(id: backup.id, isMe: true) }
                continue
            }

            // A NEW id under an EXISTING voice's name: registering it would mint a same-named
            // duplicate - exactly how the library ends up with crossed samples (the Identify
            // sheet groups rows by name, so the duplicate's clips play under the other voice's
            // row, and a later round-trip bakes the confusion in). Merge into the same-named
            // voice instead - the same rule the correction path and the sheet's commit apply:
            // the local embedding is kept, a missing name and the "me" flag are adopted, and the
            // backed-up clips are filed into the EXISTING voice's enrollment budget under ITS id
            // (`SpeakerLibraryStore.enroll` mints id-namespaced file names), so the archive's
            // cross-id clip names never attach verbatim to another voice's metadata.
            if let backupName = backup.name,
                let existing = library.voices.first(where: {
                    $0.name?.caseInsensitiveCompare(backupName) == .orderedSame
                })
            {
                var filed = 0
                if let clipsDirectory {
                    for fileName in backup.enrollmentClipFileNames {
                        guard
                            let samples = SpeakerLibraryStore.readClipSamples(
                                at: clipsDirectory.appendingPathComponent(fileName))
                        else { continue }
                        let before = library.voice(for: existing.id)?.enrollmentClips.count ?? 0
                        library.enroll(samples, voiceID: existing.id)
                        let after = library.voice(for: existing.id)?.enrollmentClips.count ?? 0
                        filed += max(0, after - before)
                    }
                }
                if library.name(for: existing.id) == nil { library.rename(id: existing.id, to: backupName) }
                if backup.isMe { library.setIsMe(id: existing.id, isMe: true) }
                copiedClips += filed
                logger.notice(
                    "Imported \(filed, privacy: .public) clip(s) into the existing same-named voice \(existing.id, privacy: .public).")
                continue
            }

            var enrollmentClips: [SpeakerVoice.EnrollmentClip] = []
            if let clipsDirectory {
                for fileName in backup.enrollmentClipFileNames {
                    let source = clipsDirectory.appendingPathComponent(fileName)
                    guard let samples = SpeakerLibraryStore.readClipSamples(at: source), !samples.isEmpty else {
                        continue
                    }
                    do {
                        try FileManager.default.createDirectory(
                            at: SpeakerLibraryStore.clipsDirectory, withIntermediateDirectories: true)
                        try FileManager.default.copyItem(
                            at: source, to: SpeakerLibraryStore.clipsDirectory.appendingPathComponent(fileName))
                    } catch {
                        logger.error("Failed to copy enrollment clip \(fileName, privacy: .public): \(error, privacy: .public)")
                        continue
                    }
                    enrollmentClips.append(
                        SpeakerVoice.EnrollmentClip(
                            fileName: fileName, sampleCount: samples.count, rms: SpeakerEnrollment.rms(samples),
                            recordedAt: backup.lastHeard))
                    copiedClips += 1
                }
            }

            library.registerImported(
                SpeakerVoice(
                    id: backup.id, name: backup.name, embedding: backup.embedding,
                    embeddingCount: backup.embeddingCount, sampleClipFileNames: [], firstHeard: backup.firstHeard,
                    lastHeard: backup.lastHeard, meetingIDs: [], isMe: backup.isMe,
                    enrollmentClips: enrollmentClips))
            importedVoices += 1
        }
        return (importedVoices, copiedClips)
    }
}
