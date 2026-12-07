import AVFoundation
import SwiftUI

extension TimeInterval {
    func formatTiming() -> String {
        if self < 1 {
            return String(format: "%.0fms", self * 1000)
        }
        if self < 60 {
            return String(format: "%.1fs", self)
        }
        let minutes = Int(self) / 60
        let seconds = self.truncatingRemainder(dividingBy: 60)
        return String(format: "%dm %.0fs", minutes, seconds)
    }
}

class WaveformGenerator {
    private static let cache = NSCache<NSString, NSArray>()

    static func generateWaveformSamples(from url: URL, sampleCount: Int = 200) async -> [Float] {
        let cacheKey = url.absoluteString as NSString

        if let cachedSamples = cache.object(forKey: cacheKey) as? [Float] {
            return cachedSamples
        }
        guard let audioFile = try? AVAudioFile(forReading: url) else { return [] }
        let format = audioFile.processingFormat
        let frameCount = UInt32(audioFile.length)
        let stride = max(1, Int(frameCount) / sampleCount)
        let bufferSize = min(UInt32(4096), frameCount)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: bufferSize) else { return [] }

        do {
            var maxValues = [Float](repeating: 0.0, count: sampleCount)
            var sampleIndex = 0
            var framePosition: AVAudioFramePosition = 0

            while sampleIndex < sampleCount && framePosition < AVAudioFramePosition(frameCount) {
                audioFile.framePosition = framePosition
                try audioFile.read(into: buffer)

                if let channelData = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                    maxValues[sampleIndex] = abs(channelData[0])
                    sampleIndex += 1
                }

                framePosition += AVAudioFramePosition(stride)
            }

            let normalizedSamples: [Float]
            if let maxSample = maxValues.max(), maxSample > 0 {
                normalizedSamples = maxValues.map { $0 / maxSample }
            } else {
                normalizedSamples = maxValues
            }

            cache.setObject(normalizedSamples as NSArray, forKey: cacheKey)
            return normalizedSamples
        } catch {
            print("Error reading audio file: \(error)")
            return []
        }
    }
}

class AudioPlayerManager: ObservableObject {
    private var audioPlayer: AVAudioPlayer?
    private var timer: Timer?
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    /// Bumped on every `seek` - lets a transcript view distinguish "playhead moved by itself"
    /// from "the user scrubbed" without exposing the player internals (see
    /// `MeetingTranscriptParagraphs`).
    @Published private(set) var seekCount = 0
    @Published var duration: TimeInterval = 0
    @Published var waveformSamples: [Float] = []
    @Published var isLoadingWaveform = false
    @Published var playbackRate: Float = {
        let saved = UserDefaults.standard.float(forKey: "audioPlaybackRate")
        return saved > 0 ? saved : 1.0
    }()
    {
        didSet { UserDefaults.standard.set(playbackRate, forKey: "audioPlaybackRate") }
    }

    func loadAudio(from url: URL) {
        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.enableRate = true
            audioPlayer?.prepareToPlay()
            duration = audioPlayer?.duration ?? 0
            isLoadingWaveform = true

            Task {
                let samples = await WaveformGenerator.generateWaveformSamples(from: url)
                await MainActor.run {
                    self.waveformSamples = samples
                    self.isLoadingWaveform = false
                }
            }
        } catch {
            print("Error loading audio: \(error.localizedDescription)")
        }
    }

    func play() {
        audioPlayer?.rate = playbackRate
        audioPlayer?.play()
        isPlaying = true
        startTimer()
    }

    func cyclePlaybackRate() {
        switch playbackRate {
        case 1.0: playbackRate = 1.5
        case 1.5: playbackRate = 2.0
        default: playbackRate = 1.0
        }
        audioPlayer?.rate = playbackRate
    }

    func pause() {
        audioPlayer?.pause()
        isPlaying = false
        stopTimer()
    }

    func seek(to time: TimeInterval) {
        audioPlayer?.currentTime = time
        currentTime = time
        seekCount += 1
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.currentTime = self.audioPlayer?.currentTime ?? 0
            if self.currentTime >= self.duration {
                self.pause()
                self.seek(to: 0)
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func cleanup() {
        stopTimer()
        audioPlayer?.stop()
        audioPlayer = nil
    }

    deinit {
        cleanup()
    }
}

private func formatTime(_ time: TimeInterval) -> String {
    let minutes = Int(time) / 60
    let seconds = Int(time) % 60
    return String(format: "%d:%02d", minutes, seconds)
}

struct WaveformView: View {
    let samples: [Float]
    let currentTime: TimeInterval
    let duration: TimeInterval
    let isLoading: Bool
    var onSeek: (Double) -> Void
    @State private var isHovering = false
    @State private var hoverLocation: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                if isLoading {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading...")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 0.5) {
                        ForEach(0..<samples.count, id: \.self) { index in
                            WaveformBar(
                                sample: samples[index],
                                isPlayed: CGFloat(index) / CGFloat(samples.count) <= CGFloat(currentTime / duration),
                                totalBars: samples.count,
                                geometryWidth: geometry.size.width,
                                isHovering: isHovering,
                                hoverProgress: hoverLocation / geometry.size.width
                            )
                        }
                    }
                    .opacity(0.6)
                    .frame(maxHeight: .infinity)
                    .padding(.horizontal, 2)

                    if isHovering {
                        Text(formatTime(duration * Double(hoverLocation / geometry.size.width)))
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundColor(AppTheme.Surface.window)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(AppTheme.Waveform.hoverBubble))
                            .offset(x: max(0, min(hoverLocation - 25, geometry.size.width - 50)))
                            .offset(y: -26)

                        Rectangle()
                            .fill(AppTheme.Waveform.hoverMarker)
                            .frame(width: 2)
                            .frame(maxHeight: .infinity)
                            .offset(x: hoverLocation)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isLoading {
                            hoverLocation = value.location.x
                            onSeek(Double(value.location.x / geometry.size.width) * duration)
                        }
                    }
            )
            .onHover { hovering in
                if !isLoading {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isHovering = hovering
                    }
                }
            }
            .onContinuousHover { phase in
                if !isLoading {
                    if case .active(let location) = phase {
                        hoverLocation = location.x
                    }
                }
            }
        }
        .frame(height: 32)
    }
}

struct WaveformBar: View {
    let sample: Float
    let isPlayed: Bool
    let totalBars: Int
    let geometryWidth: CGFloat
    let isHovering: Bool
    let hoverProgress: CGFloat

    private var isNearHover: Bool {
        let barPosition = geometryWidth / CGFloat(totalBars)
        let hoverPosition = hoverProgress * geometryWidth
        return abs(barPosition - hoverPosition) < 20
    }

    var body: some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        isPlayed ? AppTheme.Waveform.playedLower : AppTheme.Waveform.unplayedLower,
                        isPlayed ? AppTheme.Waveform.playedUpper : AppTheme.Waveform.unplayedUpper,
                    ],
                    startPoint: .bottom,
                    endPoint: .top
                )
            )
            .frame(
                width: max((geometryWidth / CGFloat(totalBars)) - 0.5, 1),
                height: max(CGFloat(sample) * 24, 2)
            )
            .scaleEffect(y: isHovering && isNearHover ? 1.15 : 1.0)
            .animation(.interpolatingSpring(stiffness: 300, damping: 15), value: isHovering && isNearHover)
    }
}

// MARK: - Reusable Components

private struct CircleIconButton: View {
    let icon: String
    let action: () -> Void
    var fill: Color = AppTheme.Surface.subtle
    var iconFont: Font = .system(size: 14, weight: .semibold)

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(fill)
                .frame(width: 32, height: 32)
                .overlay(
                    Image(systemName: icon)
                        .font(iconFont)
                        .foregroundStyle(.primary)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct AsyncCircleButton: View {
    let defaultIcon: String
    let isLoading: Bool
    let showSuccess: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(AppTheme.Surface.subtle)
                .frame(width: 32, height: 32)
                .overlay(
                    Group {
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else if showSuccess {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(AppTheme.Status.success)
                        } else {
                            Image(systemName: defaultIcon)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                )
        }
        .buttonStyle(.plain)
    }
}

private struct AsyncCapsuleButton: View {
    let defaultIcon: String
    let title: LocalizedStringKey
    let isLoading: Bool
    let showSuccess: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else if showSuccess {
                    Image(systemName: "checkmark")
                        .foregroundStyle(AppTheme.Status.success)
                } else {
                    Image(systemName: defaultIcon)
                        .foregroundStyle(.primary)
                }
                Text(title)
                    .foregroundStyle(.primary)
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Capsule().fill(AppTheme.Surface.subtle))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Operation Feedback

private enum OperationFeedback: Equatable {
    case retranscribeSuccess
    case reEnhanceSuccess
    case identifySpeakersSuccess
    case buildSamplesSuccess
}

// MARK: - AudioPlayerView

struct AudioPlayerView: View {
    let url: URL
    let transcription: Transcription?
    var onInfoTap: (() -> Void)?
    /// Created by default, or injected by a parent that also drives playback itself (the History
    /// detail view taps transcript spans - see `TranscriptionDetailView`), so both UIs share one
    /// `AVAudioPlayer` instead of talking over each other.
    @StateObject private var playerManager: AudioPlayerManager
    @State private var isHovering = false
    @State private var isRetranscribing = false
    @State private var isReEnhancing = false
    @State private var isIdentifyingSpeakers = false
    @State private var isBuildingSamples = false
    /// Every distinct speaker id on the note - the sheet groups the already-named ones by name
    /// (one row, all samples playable) and keeps the unnamed ones individual (see
    /// `IdentifySpeakersSheet`).
    @State private var speakerIDsForSheet: [String] = []
    @State private var showIdentifySpeakersSheet = false
    @State private var operationFeedback: OperationFeedback?
    @State private var showModePopover = false
    @State private var showPromptPopover = false
    @EnvironmentObject private var engine: VoiceInkEngine
    @EnvironmentObject private var enhancementService: AIEnhancementService
    @ObservedObject private var modeManager = ModeManager.shared
    @ObservedObject private var speakerLibrary = SpeakerLibraryStore.shared
    @Environment(\.modelContext) private var modelContext

    init(
        url: URL, transcription: Transcription?, onInfoTap: (() -> Void)? = nil,
        playerManager: AudioPlayerManager = AudioPlayerManager()
    ) {
        self.url = url
        self.transcription = transcription
        self.onInfoTap = onInfoTap
        _playerManager = StateObject(wrappedValue: playerManager)
    }

    private var isOperationInProgress: Bool {
        isRetranscribing || isReEnhancing || isBuildingSamples
    }

    private var currentEnhancementConfiguration: EnhancementRuntimeConfiguration? {
        guard let aiService = enhancementService.getAIService() else { return nil }
        return ModeRuntimeResolver.currentEnhancementConfiguration(
            mode: selectedMode,
            enhancementService: enhancementService,
            aiService: aiService
        )
    }

    private var transcriptionService: AudioTranscriptionService {
        AudioTranscriptionService(modelContext: modelContext, engine: engine)
    }

    private var selectedMode: ModeConfig? {
        modeManager.currentEffectiveConfiguration
    }

    var body: some View {
        VStack(spacing: 8) {
            WaveformView(
                samples: playerManager.waveformSamples,
                currentTime: playerManager.currentTime,
                duration: playerManager.duration,
                isLoading: playerManager.isLoadingWaveform,
                onSeek: { playerManager.seek(to: $0) }
            )
            .padding(.horizontal, 10)

            HStack(spacing: 8) {
                Text(formatTime(playerManager.currentTime))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(.secondary)

                Spacer()

                HStack(spacing: 8) {
                    CircleIconButton(icon: "folder", action: showInFinder)
                        .help("Show in Finder")

                    Button(action: { playerManager.cyclePlaybackRate() }) {
                        Circle()
                            .fill(
                                playerManager.playbackRate == 1.0
                                    ? AppTheme.Surface.subtle : AppTheme.Surface.controlActive
                            )
                            .frame(width: 32, height: 32)
                            .overlay(
                                Text(
                                    playerManager.playbackRate == 1.0
                                        ? "1×" : playerManager.playbackRate == 1.5 ? "1.5×" : "2×"
                                )
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.primary)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Playback speed")

                    modeSelectorButton

                    CircleIconButton(
                        icon: playerManager.isPlaying ? "pause.fill" : "play.fill",
                        action: { playerManager.isPlaying ? playerManager.pause() : playerManager.play() }
                    )
                    .scaleEffect(isHovering ? 1.05 : 1.0)
                    .onHover { hovering in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            isHovering = hovering
                        }
                    }

                    AsyncCircleButton(
                        defaultIcon: "arrow.clockwise",
                        isLoading: isRetranscribing,
                        showSuccess: operationFeedback == .retranscribeSuccess,
                        action: retranscribeAudio
                    )
                    .disabled(isOperationInProgress)
                    .help("Retranscribe this audio")

                    if let transcription,
                        Self.isIdentifySpeakersAvailable(audioFileExists: FileManager.default.fileExists(atPath: url.path))
                    {
                        AsyncCapsuleButton(
                            defaultIcon: "person.wave.2",
                            title: "Identify Speakers",
                            isLoading: isIdentifyingSpeakers,
                            showSuccess: operationFeedback == .identifySpeakersSuccess,
                            action: identifySpeakers
                        )
                        .disabled(isOperationInProgress || isIdentifyingSpeakers)
                        .help("Identify Speakers")
                    }

                    // "Build Samples From This Transcript": only where there are turn spans to
                    // slice and the audio they seek still exists (see
                    // `MeetingTranscriptSampleBuilder`).
                    if let spans = transcription?.meetingTurnSpans, !spans.isEmpty,
                        FileManager.default.fileExists(atPath: url.path)
                    {
                        AsyncCapsuleButton(
                            defaultIcon: "text.badge.plus",
                            title: "Build Samples",
                            isLoading: isBuildingSamples,
                            showSuccess: operationFeedback == .buildSamplesSuccess,
                            action: buildSamplesFromTranscript
                        )
                        .disabled(isOperationInProgress)
                        .help("Build Samples From This Transcript")
                    }

                    if transcription != nil {
                        AsyncCircleButton(
                            defaultIcon: "wand.and.stars",
                            isLoading: isReEnhancing,
                            showSuccess: operationFeedback == .reEnhanceSuccess,
                            action: { showPromptPopover.toggle() }
                        )
                        .disabled(isOperationInProgress)
                        .help("Re-enhance with selected prompt")
                        .popover(isPresented: $showPromptPopover, arrowEdge: .bottom) {
                            promptSelectionPopover
                        }
                    }

                    if let onInfoTap {
                        CircleIconButton(icon: "info.circle", action: onInfoTap)
                            .help("View details")
                    }
                }

                Spacer()

                Text(formatTime(playerManager.duration))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .onAppear {
            playerManager.loadAudio(from: url)
        }
        .onDisappear {
            playerManager.cleanup()
        }
        .sheet(isPresented: $showIdentifySpeakersSheet) {
            IdentifySpeakersSheet(speakerIDs: speakerIDsForSheet, library: speakerLibrary)
        }
    }

    private func showInFinder() {
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }

    private var modeSelectorButton: some View {
        Button {
            showModePopover.toggle()
        } label: {
            Circle()
                .fill(selectedMode == nil ? AppTheme.Surface.subtle : AppTheme.Surface.controlActive)
                .frame(width: 32, height: 32)
                .overlay {
                    if let selectedMode {
                        ModeIconView(icon: selectedMode.icon, size: selectedMode.icon.kind == .emoji ? 14 : 12)
                    } else {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.6))
                    }
                }
        }
        .buttonStyle(.plain)
        .opacity(selectedMode == nil ? 0.4 : 1.0)
        .help(selectedMode.map { "Mode: \($0.name)" } ?? "Select mode")
        .popover(isPresented: $showModePopover, arrowEdge: .bottom) {
            ModePopover(selectedModeId: selectedMode?.id) { mode in
                selectMode(mode)
            }
        }
    }

    private func selectMode(_ mode: ModeConfig) {
        modeManager.setActiveConfiguration(mode)
        showModePopover = false
    }

    private var promptSelectionPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Select Prompt")
                .font(.headline)
                .foregroundColor(.white.opacity(0.9))
                .padding(.horizontal)
                .padding(.top, 8)

            Divider()
                .background(Color.white.opacity(0.1))

            ScrollView {
                let prompts = enhancementService.allPrompts
                VStack(alignment: .leading, spacing: 4) {
                    if prompts.isEmpty {
                        Text("No Prompts Available")
                            .foregroundColor(.white.opacity(0.8))
                            .font(.system(size: 13))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(prompts) { prompt in
                            EnhancementPromptRow(
                                prompt: prompt,
                                isSelected: currentEnhancementConfiguration?.prompt?.id == prompt.id,
                                isDisabled: false,
                                action: {
                                    selectPromptForReEnhancement(prompt)
                                }
                            )
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
        .frame(width: 220)
        .frame(maxHeight: 340)
        .padding(.vertical, 8)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
    }

    private func selectPromptForReEnhancement(_ prompt: CustomPrompt) {
        showPromptPopover = false
        reEnhanceOnly(prompt: prompt)
    }

    private func showSuccessFeedback(_ feedback: OperationFeedback, title: String) {
        operationFeedback = feedback
        NotificationManager.shared.showNotification(title: title, type: .success, duration: 1.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if operationFeedback == feedback {
                withAnimation { operationFeedback = nil }
            }
        }
    }

    private func showErrorNotification(_ title: String) {
        NotificationManager.shared.showNotification(title: title, type: .error, duration: 3.0)
    }

    private func reEnhanceOnly(prompt selectedPrompt: CustomPrompt) {
        guard let transcription = transcription else { return }

        guard let baseEnhancementConfiguration = currentEnhancementConfiguration else {
            showErrorNotification(String(localized: "AI Enhancement is not enabled or configured"))
            return
        }

        let enhancementConfiguration = baseEnhancementConfiguration.replacingPrompt(selectedPrompt)

        isReEnhancing = true
        operationFeedback = nil

        Task {
            do {
                let (enhancedText, enhancementDuration, promptName) = try await enhancementService.enhance(
                    transcription.text,
                    configuration: enhancementConfiguration
                )
                await MainActor.run {
                    transcription.enhancedText = enhancedText
                    transcription.aiEnhancementModelName =
                        enhancementConfiguration.modelName ?? enhancementConfiguration.provider?.defaultModel
                    transcription.promptName = promptName
                    transcription.enhancementDuration = enhancementDuration
                    transcription.aiRequestSystemMessage = enhancementService.lastSystemMessageSent
                    transcription.aiRequestUserMessage = enhancementService.lastUserMessageSent
                    try? modelContext.save()

                    isReEnhancing = false
                    showSuccessFeedback(.reEnhanceSuccess, title: String(localized: "Re-enhancement successful"))
                }
            } catch {
                let errorDescription = EnhancementFailureFormatter.description(for: error)
                let failureMessage = EnhancementFailureFormatter.reEnhancementMessage(
                    description: errorDescription
                )
                await MainActor.run {
                    isReEnhancing = false
                    showErrorNotification(failureMessage)
                }
            }
        }
    }

    /// "Identify Speakers" is offered on ANY History entry whose audio file still exists, as long
    /// as the diarization model is on disk - not only native meeting recordings anymore: a plain
    /// imported recording goes through the same pipeline via its mono downmix (see
    /// `AudioTranscriptionService.identifySpeakersInImportedAudio`).
    static func isIdentifySpeakersAvailable(audioFileExists: Bool) -> Bool {
        audioFileExists && MeetingDiarizationModels.isDownloaded
    }

    /// (a) re-diarizes the record's system channel and extracts/matches fingerprints for any voice
    /// that isn't identified yet (a no-op for voices that already are - see
    /// `MeetingSpeakerIdentifier.assignSpeakers`'s no-op guard), (b) auto-names/merges voices the
    /// library already recognises, then (c) shows `IdentifySpeakersSheet` for whatever is left
    /// unnamed. Retranscribe already keeps ids across a full re-run (see
    /// `AudioTranscriptionService.retranscribeMeetingAudio`'s `previousTurns` carry-forward) - this
    /// button is for meetings that never had diarization/fingerprints computed at all, or for
    /// naming voices a previous pass could only assign an id to. Imported (non-meeting) files
    /// take the `identifyImportedSpeakers` branch below instead.
    private func identifySpeakers() {
        guard let transcription else { return }
        guard transcription.isMeetingRecording else {
            identifyImportedSpeakers(transcription)
            return
        }
        let existingTurns = transcription.meetingTurns ?? []

        isIdentifyingSpeakers = true
        let meetingID = transcription.id
        Task {
            let channels = (try? MeetingRecordingWriter.readChannels(from: url)) ?? (mic: [], system: [])
            let library = speakerLibrary
            let updatedTurns = await MeetingSpeakerIdentifier.rediarizeAndAssignSpeakers(
                turns: existingTurns, systemChannel: channels.system, micChannel: channels.mic,
                meetingID: meetingID, library: library)

            await MainActor.run {
                transcription.setMeetingTurns(
                    updatedTurns, nameForSpeakerID: { library.name(for: $0) }, meName: library.meVoice?.name)
                try? modelContext.save()

                let speakerIDs = Set(updatedTurns.compactMap(\.speakerID))
                let unnamed = speakerIDs.filter { library.name(for: $0) == nil }
                let identifiable = unnamed.filter { IdentifySpeakersSheet.hasPlayableSample(id: $0, library: library) }
                isIdentifyingSpeakers = false
                if identifiable.isEmpty {
                    showSuccessFeedback(.identifySpeakersSuccess, title: String(localized: "No new voices to identify"))
                } else {
                    speakerIDsForSheet = speakerIDs.sorted()
                    showIdentifySpeakersSheet = true
                }
            }
        }
    }

    /// Speaker-identifies a plain imported recording: the meeting pipeline run over its mono
    /// downmix (see `AudioTranscriptionService.identifySpeakersInImportedAudio`), with the
    /// resulting speaker-labelled transcript replacing this record's text - the record itself
    /// stays the same. Same sheet flow as the meeting branch: library-recognised voices are
    /// named, the rest opens `IdentifySpeakersSheet`.
    private func identifyImportedSpeakers(_ transcription: Transcription) {
        guard let selectedMode,
            let transcriptionConfiguration = ModeRuntimeResolver.transcriptionConfiguration(
                mode: selectedMode,
                transcriptionModelManager: engine.transcriptionModelManager)
        else {
            showErrorNotification(String(localized: "No transcription model selected"))
            return
        }

        isIdentifyingSpeakers = true
        operationFeedback = nil
        let meetingID = transcription.id
        let library = speakerLibrary
        Task {
            do {
                let turns = try await transcriptionService.identifySpeakersInImportedAudio(
                    from: url, using: transcriptionConfiguration.model,
                    previousTurns: transcription.meetingTurns, meetingID: meetingID, library: library)
                await MainActor.run {
                    transcription.setMeetingTurns(
                        turns, nameForSpeakerID: { library.name(for: $0) }, meName: library.meVoice?.name)
                    try? modelContext.save()

                    let speakerIDs = Set(turns.compactMap(\.speakerID))
                    let unnamed = speakerIDs.filter { library.name(for: $0) == nil }
                    let identifiable = unnamed.filter { IdentifySpeakersSheet.hasPlayableSample(id: $0, library: library) }
                    isIdentifyingSpeakers = false
                    if identifiable.isEmpty {
                        showSuccessFeedback(.identifySpeakersSuccess, title: String(localized: "No new voices to identify"))
                    } else {
                        speakerIDsForSheet = speakerIDs.sorted()
                        showIdentifySpeakersSheet = true
                    }
                }
            } catch {
                await MainActor.run {
                    isIdentifyingSpeakers = false
                    showErrorNotification(
                        error.localizedDescription.isEmpty
                            ? String(localized: "Speaker identification failed") : error.localizedDescription)
                }
            }
        }
    }

    /// "Build Samples From This Transcript" (see `MeetingTranscriptSampleBuilder`): slices every
    /// speaker's turns out of the note audio into enrollment samples, re-embeds each touched
    /// voice, and reports the per-speaker tally.
    private func buildSamplesFromTranscript() {
        guard let transcription, let spans = transcription.meetingTurnSpans, !spans.isEmpty else { return }
        let library = speakerLibrary
        let meetingID = transcription.id
        isBuildingSamples = true
        operationFeedback = nil
        Task {
            let report = await MeetingTranscriptSampleBuilder.buildSamples(
                spans: spans, audioURL: url, library: library, meetingID: meetingID)
            await MainActor.run {
                isBuildingSamples = false
                guard !report.speakers.isEmpty else {
                    let message: String
                    switch report.failure {
                    case .audioUnreadable:
                        message = String(localized: "The audio file is missing or could not be read")
                    case .embedderUnavailable:
                        message = String(localized: "The speaker-embedding model is unavailable")
                    case .noTurnLongEnough, nil:
                        message = String(localized: "No turn long enough (minimum 1.5 s) found for any speaker")
                    }
                    showErrorNotification(message)
                    return
                }
                showSuccessFeedback(
                    .buildSamplesSuccess, title: String(localized: "Enrollment samples rebuilt from transcript"))
                let lines = report.speakers.map { speaker in
                    String(
                        format: String(localized: "[%1$@:] %2$d clip(s), %3$.1f s"), speaker.label, speaker.clipsFiled,
                        speaker.seconds)
                }
                let alert = NSAlert()
                alert.messageText = String(localized: "Samples Built From Transcript")
                alert.informativeText = lines.joined(separator: "\n")
                alert.runModal()
            }
        }
    }

    private func retranscribeAudio() {
        guard let selectedMode else {
            showErrorNotification(String(localized: "No mode selected"))
            return
        }

        guard
            let transcriptionConfiguration = ModeRuntimeResolver.transcriptionConfiguration(
                mode: selectedMode,
                transcriptionModelManager: engine.transcriptionModelManager
            )
        else {
            showErrorNotification(String(localized: "No transcription model selected"))
            return
        }

        isRetranscribing = true
        operationFeedback = nil
        // Detected from the file itself, not `transcription?.isMeetingRecording` - a record
        // recovered by re-importing its audio after an accidental delete won't have that flag set.
        let isMeetingRecording = MeetingAudioDetector.isMeetingLayout(url: url)

        Task {
            do {
                let result =
                    isMeetingRecording
                    ? try await transcriptionService.retranscribeMeetingAudio(
                        from: url, using: transcriptionConfiguration.model, previousTurns: transcription?.meetingTurns)
                    : try await transcriptionService.retranscribeAudio(
                        from: url,
                        using: transcriptionConfiguration.model,
                        mode: selectedMode
                    )
                await MainActor.run {
                    isRetranscribing = false
                    if let enhancementFailure = result.enhancementFailure {
                        NotificationManager.shared.showNotification(
                            title: EnhancementFailureFormatter.transcriptionSavedMessage(
                                description: enhancementFailure
                            ),
                            type: .warning
                        )
                    } else {
                        showSuccessFeedback(
                            .retranscribeSuccess,
                            title: String(localized: "Retranscription successful")
                        )
                    }
                }
            } catch {
                await MainActor.run {
                    isRetranscribing = false
                    showErrorNotification(
                        error.localizedDescription.isEmpty
                            ? String(localized: "Retranscription failed") : error.localizedDescription)
                }
            }
        }
    }
}
