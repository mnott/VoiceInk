import SwiftData
import SwiftUI

/// Audio settings -> Speakers: every voice the local speaker library has ever heard, with a
/// rename field, a sample player, a merge-into-another-voice picker, and delete. See
/// `Notes/speaker-library-spec.md`.
struct SpeakerLibrarySettingsView: View {
    @ObservedObject private var library = SpeakerLibraryStore.shared
    @Environment(\.modelContext) private var modelContext
    @StateObject private var clipPlayer = SpeakerClipPlayer()
    @State private var mergeSourceID: String?
    @State private var showDeleteAllConfirmation = false
    @State private var showDeleteUnnamedConfirmation = false
    /// Which voices' sample audit list is expanded - collapsed by default, keyed by voice id.
    @State private var expandedSampleVoiceIDs: Set<String> = []
    /// Filters the row list once the library is large enough that scrolling to find one voice
    /// stops being the faster option - see `displayedVoices`. Never narrows the merge-target menu.
    @State private var searchText = ""

    private var sortedVoices: [SpeakerVoice] {
        library.voices.sorted { $0.lastHeard > $1.lastHeard }
    }

    private var displayedVoices: [SpeakerVoice] {
        guard !searchText.isEmpty else { return sortedVoices }
        return sortedVoices.filter {
            $0.name?.localizedCaseInsensitiveContains(searchText) == true
                || $0.id.localizedCaseInsensitiveContains(searchText)
        }
    }

    /// The bulk delete's targets: every voice with no name that the "me" flag does not protect.
    private var unnamedVoiceCount: Int {
        library.voices.filter { $0.name == nil && !$0.isMe }.count
    }

    var body: some View {
        Group {
            if sortedVoices.isEmpty {
                Text("No voices identified yet.")
                    .foregroundStyle(.secondary)
            } else {
                if library.voices.count > 20 {
                    TextField("Search", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                }

                ForEach(displayedVoices) { voice in
                    row(for: voice)
                }

                Button("Delete All", role: .destructive) { showDeleteAllConfirmation = true }

                if unnamedVoiceCount > 0 {
                    Button(
                        String(format: String(localized: "Delete Unnamed (%d)"), unnamedVoiceCount),
                        role: .destructive
                    ) { showDeleteUnnamedConfirmation = true }
                }
            }

            // The library's own backup - independent of the settings backup: the export writes
            // one zip archive with the library and the raw enrollment audio (see
            // `SpeakerLibraryBackup`).
            HStack {
                Button("Export Speaker Library") { SpeakerLibraryBackup.exportLibrary(library) }
                Button("Import Speaker Library") { SpeakerLibraryBackup.importLibrary(library) }
            }
        }
        .confirmationDialog(
            "Delete every remembered voice?", isPresented: $showDeleteAllConfirmation, titleVisibility: .visible
        ) {
            Button("Delete All", role: .destructive) {
                SpeakerLibraryService.deleteAll(library: library, modelContext: modelContext)
            }
        }
        .confirmationDialog(
            String(format: String(localized: "Delete %d unnamed voice(s)?"), unnamedVoiceCount),
            isPresented: $showDeleteUnnamedConfirmation, titleVisibility: .visible
        ) {
            Button(String(format: String(localized: "Delete Unnamed (%d)"), unnamedVoiceCount), role: .destructive) {
                SpeakerLibraryService.deleteUnnamed(library: library, modelContext: modelContext)
            }
        } message: {
            Text(
                "Their audio clips are deleted too. Named voices and the voice marked \"This is me\" are kept."
            )
        }
        .onDisappear { clipPlayer.stop() }
    }

    private func row(for voice: SpeakerVoice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                NameField(voice: voice, library: library, modelContext: modelContext)
                Text(voice.id).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                if voice.isDrifting {
                    Button {
                        library.clearDrift(id: voice.id)
                    } label: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(
                        "Recent matches sit far from this voice's fingerprint - review its samples, then rebuild or rename."
                    )
                }
                Spacer()
                Button(role: .destructive) {
                    SpeakerLibraryService.delete(id: voice.id, library: library, modelContext: modelContext)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
            }

            if !voice.playableClipFileNames.isEmpty {
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { expandedSampleVoiceIDs.contains(voice.id) },
                        set: { expanded in
                            if expanded { expandedSampleVoiceIDs.insert(voice.id) }
                            else { expandedSampleVoiceIDs.remove(voice.id) }
                        }
                    )
                ) {
                    // One row per clip (enrollment order first, then disjoint legacy previews -
                    // `playableClipFileNames`' order): play/pause, the file name, its duration
                    // when known, and a prune button - the audit loop this pane exists for.
                    ForEach(Array(voice.playableClipFileNames.enumerated()), id: \.element) { index, fileName in
                        HStack {
                            Button {
                                clipPlayer.toggle(fileName: fileName, url: library.clipURL(for: fileName))
                            } label: {
                                Image(
                                    systemName: clipPlayer.playingFileName == fileName && clipPlayer.isPlaying
                                        ? "pause.fill" : "play.circle")
                            }
                            .buttonStyle(.plain)
                            .help(fileName)

                            Text(fileName)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)

                            if let clip = voice.enrollmentClips.first(where: { $0.fileName == fileName }) {
                                Text(String(format: "%.1f s", Double(clip.sampleCount) / Double(SpeakerEnrollment.sampleRate)))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("-").font(.caption2).foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button(role: .destructive) {
                                if clipPlayer.playingFileName == fileName {
                                    clipPlayer.stop()
                                }
                                Task { await library.removeEnrollmentClip(fileName: fileName, voiceID: voice.id) }
                            } label: {
                                Image(systemName: "trash").font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(index % 2 == 1 ? Color.primary.opacity(0.045) : Color.clear)
                        .contentShape(Rectangle())
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                } label: {
                    Text(
                        String(
                            format: String(localized: "%d clip(s) · %.1f s"),
                            voice.playableClipFileNames.count, voice.enrollmentSeconds)
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            HStack {
                Toggle(
                    "This is me",
                    isOn: Binding(
                        get: { voice.isMe },
                        set: {
                            SpeakerLibraryService.setIsMe(
                                id: voice.id, isMe: $0, library: library, modelContext: modelContext)
                        }
                    )
                )
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help(
                    "Flag this voice as you, so Meeting Capture's in-person mode (diarizing the microphone instead of a call's system audio) can label your own turns \"Me\" instead of a speaker id. Only one voice can be flagged at a time."
                )

                Menu("Merge Into…") {
                    ForEach(sortedVoices.filter { $0.id != voice.id }) { target in
                        Button(target.name ?? target.id) {
                            SpeakerLibraryService.merge(
                                sourceID: voice.id, intoTargetID: target.id, library: library, modelContext: modelContext)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(sortedVoices.count < 2)

                Spacer()

                Text(
                    String(
                        format: String(localized: "Last heard %@ · %d meeting(s)"),
                        voice.lastHeard.formatted(date: .abbreviated, time: .shortened), voice.meetingsCount)
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

}

/// Rename field for one voice. Deliberately does NOT persist on every keystroke: it edits a local
/// draft and commits (via `SpeakerLibraryService.rename`, which also re-renders every meeting that
/// references this voice - not cheap enough to run per character) only on Return or on losing
/// keyboard focus. Editing on every keystroke previously left the field armed to silently overwrite
/// a voice's name with whatever stray text (e.g. dictation typed at the cursor elsewhere) reached it
/// next, for as long as Return - which does not resign focus - left it the first responder.
private struct NameField: View {
    let voice: SpeakerVoice
    let library: SpeakerLibraryStore
    let modelContext: ModelContext

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(voice: SpeakerVoice, library: SpeakerLibraryStore, modelContext: ModelContext) {
        self.voice = voice
        self.library = library
        self.modelContext = modelContext
        _draft = State(initialValue: voice.name ?? "")
    }

    var body: some View {
        TextField("Name", text: $draft)
            .textFieldStyle(.roundedBorder)
            .focused($isFocused)
            .onSubmit(commit)
            .onChange(of: isFocused) { _, focused in
                guard !focused else { return }
                commit()
            }
            .onChange(of: voice.name) { _, newValue in
                // A rename that landed some other way (merge, a live match during Meeting
                // Capture) while this field isn't the one being edited - reflect it here too,
                // but never clobber text the user is actively typing.
                guard !isFocused else { return }
                draft = newValue ?? ""
            }
    }

    private func commit() {
        guard let value = SpeakerLibraryService.valueToPersist(draft: draft, currentName: voice.name) else { return }
        SpeakerLibraryService.rename(id: voice.id, to: value, library: library, modelContext: modelContext)
    }
}
