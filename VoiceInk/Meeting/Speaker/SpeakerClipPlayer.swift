import AVFoundation

/// Shared sample-clip playback for `IdentifySpeakersSheet` and `SpeakerLibrarySettingsView`: play,
/// pause, resume, swap between clips, and reset to "not playing" once a clip finishes on its own.
@MainActor
final class SpeakerClipPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingFileName: String?
    @Published private(set) var isPlaying = false

    private var player: AVAudioPlayer?

    /// Same clip playing -> pause. Same clip paused -> resume. Different clip -> swap the player
    /// and play from the start.
    func toggle(fileName: String, url: URL) {
        if playingFileName == fileName {
            if isPlaying {
                player?.pause()
            } else {
                player?.play()
            }
            isPlaying.toggle()
            return
        }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.delegate = self
        playingFileName = fileName
        isPlaying = true
        player?.play()
    }

    func stop() {
        player?.stop()
        player = nil
        playingFileName = nil
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.playingFileName = nil
            self.isPlaying = false
        }
    }
}
