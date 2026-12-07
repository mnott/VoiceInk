import AVFoundation
import Foundation
import Testing

@testable import VoiceInk

/// `SpeakerClipPlayer`'s toggle/pause/resume/swap/finish state machine, shared by
/// `IdentifySpeakersSheet` and `SpeakerLibrarySettingsView`.
@MainActor
struct MeetingSpeakerClipPlayerTests {
    private func writeClip(named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try MeetingAudioCapture.writeWAV([Int16](repeating: 2_000, count: 1_600), to: url)
        return url
    }

    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    @Test func toggleStartsPlayingAndSetsTheFileName() async throws {
        try await withTempDirectory { directory in
            let clip = try writeClip(named: "a.wav", in: directory)
            let player = SpeakerClipPlayer()

            player.toggle(fileName: "a.wav", url: clip)

            #expect(player.isPlaying)
            #expect(player.playingFileName == "a.wav")
        }
    }

    @Test func toggleTheSameClipAgainPauses() async throws {
        try await withTempDirectory { directory in
            let clip = try writeClip(named: "a.wav", in: directory)
            let player = SpeakerClipPlayer()
            player.toggle(fileName: "a.wav", url: clip)

            player.toggle(fileName: "a.wav", url: clip)

            #expect(!player.isPlaying)
            #expect(player.playingFileName == "a.wav", "a paused clip keeps its position, not just its name")
        }
    }

    @Test func toggleADifferentClipSwaps() async throws {
        try await withTempDirectory { directory in
            let clipA = try writeClip(named: "a.wav", in: directory)
            let clipB = try writeClip(named: "b.wav", in: directory)
            let player = SpeakerClipPlayer()
            player.toggle(fileName: "a.wav", url: clipA)

            player.toggle(fileName: "b.wav", url: clipB)

            #expect(player.isPlaying)
            #expect(player.playingFileName == "b.wav")
        }
    }

    @Test func finishingPlaybackResetsBothPublishedProperties() async throws {
        try await withTempDirectory { directory in
            let clip = try writeClip(named: "a.wav", in: directory)
            let player = SpeakerClipPlayer()
            player.toggle(fileName: "a.wav", url: clip)
            let avPlayer = try AVAudioPlayer(contentsOf: clip)

            player.audioPlayerDidFinishPlaying(avPlayer, successfully: true)

            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(!player.isPlaying)
            #expect(player.playingFileName == nil)
        }
    }

    @Test func stopResetsBothPublishedProperties() async throws {
        try await withTempDirectory { directory in
            let clip = try writeClip(named: "a.wav", in: directory)
            let player = SpeakerClipPlayer()
            player.toggle(fileName: "a.wav", url: clip)

            player.stop()

            #expect(!player.isPlaying)
            #expect(player.playingFileName == nil)
        }
    }
}
