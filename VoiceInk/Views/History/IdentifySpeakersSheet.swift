import SwiftData
import SwiftUI

/// Shown after "Identify Speakers" (see `AudioPlayerView`) over a meeting record's speaker ids.
/// Rows GROUP BY VOICE NAME: every id the library already has a name for collapses into its
/// name's single row - all underlying voices' sample clips playable under it, and a name edit
/// applies to every one of them - while still-unnamed ids stay one row each (the pre-grouping
/// behavior). Picking a suggestion for an unnamed row merges into that voice rather than creating
/// a same-named duplicate - see `Notes/speaker-library-spec.md`.
struct IdentifySpeakersSheet: View {
    /// One sheet row: a name (covering every underlying voice carrying it) or a single unnamed
    /// id. `id` doubles as the row identity.
    struct Row: Identifiable, Equatable {
        let id: String
        /// The row's display name - `nil` for an unnamed single-id row.
        let name: String?
        /// Every library voice id this row stands for.
        var voiceIDs: [String]
    }

    /// The pure grouping rule behind the sheet (unit-testable): named ids group by their
    /// CURRENT name (case-insensitive - the same rule the commit path merges under; the first
    /// spelling seen becomes the display form), unnamed ids stay one row each; named rows first
    /// (alphabetical), then unnamed (by id).
    static func rows(speakerIDs: [String], nameForSpeakerID: (String) -> String?) -> [Row] {
        var namedGroups: [String: Row] = [:]
        var unnamedIDs: [String] = []
        for id in speakerIDs {
            if let name = nameForSpeakerID(id) {
                let key = name.lowercased()
                namedGroups[key, default: Row(id: key, name: name, voiceIDs: [])].voiceIDs.append(id)
            } else {
                unnamedIDs.append(id)
            }
        }
        return namedGroups.values.sorted { ($0.name ?? "") < ($1.name ?? "") }
            + unnamedIDs.sorted().map { Row(id: $0, name: nil, voiceIDs: [$0]) }
    }

    let speakerIDs: [String]
    @ObservedObject var library: SpeakerLibraryStore
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var names: [String: String] = [:]
    @StateObject private var clipPlayer = SpeakerClipPlayer()

    /// Only rows with at least one playable clip surface here - naming a voice blind, with
    /// nothing to listen to, is worse than not offering the row at all (the transcript's Correct
    /// Speaker popover already covers those, playing straight from the note's own audio).
    private var rows: [Row] {
        Self.rows(speakerIDs: speakerIDs) { library.name(for: $0) }
            .filter { row in row.voiceIDs.contains { Self.hasPlayableSample(id: $0, library: library) } }
    }

    /// Whether `id`'s library voice (if any) has at least one clip a human can listen to.
    static func hasPlayableSample(id: String, library: SpeakerLibraryStore) -> Bool {
        !(library.voice(for: id)?.playableClipFileNames.isEmpty ?? true)
    }

    private var namedSuggestions: [String] {
        library.voices.compactMap(\.name).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Identify Speakers")
                .font(.headline)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(rows) { row in
                        rowView(for: row)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 320)

            HStack {
                Spacer()
                Button("Done") {
                    commit()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onDisappear { clipPlayer.stop() }
    }

    /// Every playable sample in the row: each underlying voice's preview clips, one play button
    /// each (a name can cover several voices - all of them are audible here).
    private func sampleClipFileNames(in row: Row) -> [(voiceID: String, fileName: String)] {
        row.voiceIDs.flatMap { id in
            (library.voice(for: id)?.playableClipFileNames ?? []).map { (voiceID: id, fileName: $0) }
        }
    }

    @ViewBuilder
    private func rowView(for row: Row) -> some View {
        let clips = sampleClipFileNames(in: row)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ForEach(clips.prefix(3).indices, id: \.self) { index in
                    let fileName = clips[index].fileName
                    Button(action: { clipPlayer.toggle(fileName: fileName, url: library.clipURL(for: fileName)) }) {
                        Image(
                            systemName: clipPlayer.playingFileName == fileName && clipPlayer.isPlaying
                                ? "pause.fill" : "play.circle")
                    }
                    .buttonStyle(.plain)
                    .help(fileName)
                }

                if clips.count > 3 {
                    Text("+\(clips.count - 3)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Full sample list in Settings > Audio > Speakers")
                }

                if let name = row.name {
                    Text(name).font(.body.weight(.medium))
                    Text(row.voiceIDs.joined(separator: ", "))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text(row.id).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                }

                TextField(
                    "Name", text: Binding(get: { names[row.id] ?? "" }, set: { names[row.id] = $0 })
                )
                .textFieldStyle(.roundedBorder)

                if row.name == nil {
                    Toggle(
                        "This is me",
                        isOn: Binding(
                            get: { library.voice(for: row.id)?.isMe ?? false },
                            set: { library.setIsMe(id: row.id, isMe: $0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }
            }

            if !namedSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(namedSuggestions, id: \.self) { name in
                            Button(name) { names[row.id] = name }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func commit() {
        for row in rows {
            let trimmed = (names[row.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if let name = row.name {
                // A named group's edit applies to ALL its voices - that is what grouping means.
                guard trimmed.caseInsensitiveCompare(name) != .orderedSame else { continue }
                for id in row.voiceIDs {
                    SpeakerLibraryService.rename(id: id, to: trimmed, library: library, modelContext: modelContext)
                }
            } else if let existing = library.voices.first(where: {
                $0.id != row.id && $0.name?.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                SpeakerLibraryService.merge(sourceID: row.id, intoTargetID: existing.id, library: library, modelContext: modelContext)
            } else {
                SpeakerLibraryService.rename(id: row.id, to: trimmed, library: library, modelContext: modelContext)
            }
        }
    }
}
