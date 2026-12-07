import AppKit
import Carbon.HIToolbox
import SwiftData
import SwiftUI

struct HistoryView: View {
    private struct PaginationCursor {
        let timestamp: Date
        let id: UUID
    }

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var navigation: MainWindowNavigation
    @State private var searchText = ""
    @State private var detailTranscription: Transcription?
    @FocusState private var isSearchFocused: Bool
    @State private var selectedTranscriptions: Set<Transcription> = []
    @State private var selectionAnchor: Transcription?
    @State private var showDeleteConfirmation = false
    @State private var isShowingDeleted = false
    @State private var showPermanentDeleteConfirmation = false
    @State private var showEmptyConfirmation = false
    @State private var hostingWindow: NSWindow?
    @State private var deleteKeyMonitor: Any?
    @State private var pendingDeletion: Transcription?
    @State private var activePanel: HistoryPanel?
    @State private var displayedTranscriptions: [Transcription] = []
    @State private var isLoading = false
    // Hides the empty state until the first fetch.
    @State private var hasLoadedInitialContent = false
    @State private var hasMoreContent = true
    @State private var paginationCursor: PaginationCursor?
    @State private var isViewCurrentlyVisible = false
    @State private var modeFilter: String?
    // Seeded from the last visit so the filter row shows at once.
    @State private var modeOptions: [HistoryModeOption] = HistoryModeOptionsCache.options ?? []
    @State private var hasLoadedModes = HistoryModeOptionsCache.options != nil

    private let exportService = VoiceInkCSVExportService()
    private let pageSize = 40

    @Query(Self.createLatestTranscriptionIndicatorDescriptor()) private var latestTranscriptionIndicator:
        [Transcription]

    private static func createLatestTranscriptionIndicatorDescriptor() -> FetchDescriptor<Transcription> {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return descriptor
    }

    private func cursorQueryDescriptor(after cursor: PaginationCursor? = nil) -> FetchDescriptor<Transcription> {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [
                SortDescriptor(\Transcription.timestamp, order: .reverse),
                SortDescriptor(\Transcription.id, order: .reverse),
            ]
        )

        let showingDeleted = isShowingDeleted
        if !searchText.isEmpty {
            let query = searchText
            if let cursor {
                let cursorTimestamp = cursor.timestamp
                let cursorID = cursor.id
                descriptor.predicate = #Predicate<Transcription> { transcription in
                    (transcription.deletedAt != nil) == showingDeleted
                        && (transcription.text.localizedStandardContains(query)
                            || (transcription.enhancedText?.localizedStandardContains(query) ?? false)
                            || (transcription.title?.localizedStandardContains(query) ?? false))
                        && (transcription.timestamp < cursorTimestamp
                            || (transcription.timestamp == cursorTimestamp && transcription.id < cursorID))
                }
            } else {
                descriptor.predicate = #Predicate<Transcription> { transcription in
                    (transcription.deletedAt != nil) == showingDeleted
                        && (transcription.text.localizedStandardContains(query)
                            || (transcription.enhancedText?.localizedStandardContains(query) ?? false)
                            || (transcription.title?.localizedStandardContains(query) ?? false))
                }
            }
        } else if let cursor {
            let cursorTimestamp = cursor.timestamp
            let cursorID = cursor.id
            descriptor.predicate = #Predicate<Transcription> { transcription in
                (transcription.deletedAt != nil) == showingDeleted
                    && (transcription.timestamp < cursorTimestamp
                        || (transcription.timestamp == cursorTimestamp && transcription.id < cursorID))
            }
        } else {
            descriptor.predicate = #Predicate<Transcription> { transcription in
                (transcription.deletedAt != nil) == showingDeleted
            }
        }

        descriptor.predicate = limitedToModeFilter(descriptor.predicate)

        // Fetch one extra row so the UI can determine whether another page exists.
        descriptor.fetchLimit = pageSize + 1

        return descriptor
    }

    private func limitedToModeFilter(_ base: Predicate<Transcription>?) -> Predicate<Transcription>? {
        guard let modeFilter else { return base }
        let mode: String? = modeFilter
        guard let base else {
            return #Predicate<Transcription> { transcription in
                transcription.modeName == mode
            }
        }
        return #Predicate<Transcription> { transcription in
            base.evaluate(transcription) && transcription.modeName == mode
        }
    }

    /// Reads every row, so it uses a background context.
    private func loadModeOptions() {
        let container = modelContext.container
        Task {
            let options = await Task.detached(priority: .utility) { () -> [HistoryModeOption]? in
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<Transcription>(predicate: TranscriptionTrashService.visiblePredicate())
                descriptor.propertiesToFetch = [\.modeName, \.modeEmoji]
                guard let transcriptions = try? context.fetch(descriptor) else { return nil }

                var counts: [String: Int] = [:]
                var icons: [String: String] = [:]
                for transcription in transcriptions {
                    // Keep the stored name as is: the filter matches it exactly.
                    guard let name = transcription.modeName,
                        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { continue }
                    counts[name, default: 0] += 1
                    if icons[name] == nil, let emoji = transcription.modeEmoji {
                        icons[name] = emoji
                    }
                }
                return counts
                    .map { HistoryModeOption(name: $0.key, iconValue: icons[$0.key], count: $0.value) }
                    .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count }
            }.value

            if let options {
                modeOptions = options
                HistoryModeOptionsCache.options = options
            }
            hasLoadedModes = true
        }
    }

    private func includeMode(of transcription: Transcription?) {
        guard let transcription,
            let name = transcription.modeName,
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !modeOptions.contains(where: { $0.name == name })
        else { return }
        modeOptions.append(HistoryModeOption(name: name, iconValue: transcription.modeEmoji, count: 1))
        HistoryModeOptionsCache.options = modeOptions
    }

    private var allSelected: Bool {
        !displayedTranscriptions.isEmpty && displayedTranscriptions.allSatisfy { selectedTranscriptions.contains($0) }
    }

    private func openDetail(_ transcription: Transcription) {
        activePanel = nil
        isSearchFocused = false
        detailTranscription = transcription
    }

    private func closeDetail() {
        activePanel = nil
        detailTranscription = nil
        isSearchFocused = true
    }

    var body: some View {
        historyContent
            .centeredSheet(item: detailTranscription, onDismiss: closeDetail) { transcription in
                detailView(for: transcription)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: .top)
            .sidePanel(
                isPresented: .init(
                    get: { activePanel != nil },
                    set: { if !$0 { activePanel = nil } }
                ),
                dismissOnExitCommand: false
            ) {
                panelContent
            }
            .onExitCommand {
                if activePanel != nil {
                    activePanel = nil
                } else if detailTranscription != nil {
                    closeDetail()
                } else if !selectedTranscriptions.isEmpty {
                    selectedTranscriptions.removeAll()
                }
            }
            .alert("Delete Selected Items?", isPresented: $showDeleteConfirmation) {
                Button("Delete", role: .destructive) {
                    deleteSelectedTranscriptions()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(HistoryDeleteMessage.softDelete(count: selectedTranscriptions.count))
            }
            .alert("Delete Permanently?", isPresented: $showPermanentDeleteConfirmation) {
                Button("Delete Permanently", role: .destructive) {
                    permanentlyDeleteSelectedTranscriptions()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(HistoryDeleteMessage.permanentDelete(count: selectedTranscriptions.count))
            }
            .alert("Empty Recently Deleted?", isPresented: $showEmptyConfirmation) {
                Button("Empty", role: .destructive) {
                    emptyRecentlyDeleted()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This action cannot be undone. All items in Recently Deleted will be permanently deleted.")
            }
            .background(WindowAccessor { window in hostingWindow = window })
            .onAppear {
                isViewCurrentlyVisible = true
                installDeleteKeyMonitor()
                loadModeOptions()
                Task { await loadInitialContent() }
            }
            .onDisappear {
                isViewCurrentlyVisible = false
                removeDeleteKeyMonitor()
            }
            .onChange(of: isShowingDeleted) { _, _ in
                selectedTranscriptions.removeAll()
                selectionAnchor = nil
                activePanel = nil
                Task {
                    resetPagination()
                    await loadInitialContent()
                }
            }
            .onChange(of: navigation.historySettingsRequested, initial: true) { _, requested in
                guard requested else { return }
                navigation.historySettingsRequested = false
                detailTranscription = nil
                activePanel = .settings
            }
            .onChange(of: searchText) { _, _ in
                Task {
                    resetPagination()
                    await loadInitialContent()
                }
            }
            .onChange(of: modeFilter) { _, _ in
                Task {
                    resetPagination()
                    await loadInitialContent()
                }
            }
            .onChange(of: latestTranscriptionIndicator.first?.id) { oldId, newId in
                guard isViewCurrentlyVisible else { return }
                if newId != oldId {
                    includeMode(of: latestTranscriptionIndicator.first)
                    Task {
                        resetPagination()
                        await loadInitialContent()
                    }
                }
            }
    }

    private var historyContent: some View {
        QuickPanelScaffold(leadingBleed: SidebarLayout.trailingRadius) {
            layoutContent
        } header: {
            searchHeader
        } footer: {
            selectionBar
        }
    }

    private var layoutContent: some View {
        HistoryInboxList(
            transcriptions: displayedTranscriptions,
            selectedTranscriptions: selectedTranscriptions,
            hasMoreContent: hasMoreContent,
            isLoading: isLoading || !hasLoadedInitialContent,
            modeOptions: modeOptions,
            isLoadingModes: !hasLoadedModes,
            selectedMode: $modeFilter,
            hasSearchQuery: !searchText.isEmpty,
            isShowingDeleted: isShowingDeleted,
            onOpen: openDetail,
            onToggleCheck: toggleSelection,
            onDelete: { pendingDeletion = $0 },
            onSelectionClick: handleSelectionClick,
            onRename: openDetail,
            onLoadMore: { Task { await loadMoreContent() } }
        )
        .alert(
            isShowingDeleted ? "Delete Permanently?" : "Delete This Transcription?",
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
        ) {
            Button(isShowingDeleted ? "Delete Permanently" : "Delete", role: .destructive) {
                if let transcription = pendingDeletion {
                    deleteTranscription(transcription)
                }
                pendingDeletion = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeletion = nil
            }
        } message: {
            Text(
                isShowingDeleted
                    ? HistoryDeleteMessage.permanentDelete(count: 1)
                    : HistoryDeleteMessage.softDelete(count: 1))
        }
    }

    // MARK: - Detail

    private func detailView(for transcription: Transcription) -> some View {
        HistoryJournalDetailView(
            transcription: transcription,
            onClose: closeDetail,
            onNewer: adjacentAction(from: transcription, offset: -1),
            onOlder: adjacentAction(from: transcription, offset: 1),
            onTranscriptionUpdated: { updated in
                guard detailTranscription?.id == transcription.id else { return }
                detailTranscription = updated
            }
        )
    }

    private func adjacentAction(from transcription: Transcription, offset: Int) -> (() -> Void)? {
        guard let index = displayedTranscriptions.firstIndex(where: { $0.id == transcription.id }) else {
            return nil
        }
        let targetIndex = index + offset
        guard displayedTranscriptions.indices.contains(targetIndex) else { return nil }
        let target = displayedTranscriptions[targetIndex]

        return {
            detailTranscription = target
            // Fetch the next page early so flipping older never stops at the page edge.
            if offset > 0, targetIndex >= displayedTranscriptions.count - 2, hasMoreContent {
                Task { await loadMoreContent() }
            }
        }
    }

    // MARK: - Search Header

    private var searchHeader: some View {
        HistorySearchHeader(
            searchText: $searchText,
            searchFocus: $isSearchFocused,
            isSearching: isLoading
        ) {
            Spacer()
            GlassIconButton(
                systemImage: isShowingDeleted ? "trash.fill" : "trash",
                help: isShowingDeleted ? "Back to History" : "Recently Deleted",
                isActive: isShowingDeleted
            ) {
                withAnimation { isShowingDeleted.toggle() }
            }
            GlassIconButton(systemImage: "gearshape", help: "History settings", isActive: activePanel == .settings) {
                activePanel = .settings
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 8) {
            if !selectedTranscriptions.isEmpty {
                Text(String(format: String(localized: "%lld selected"), Int64(selectedTranscriptions.count)))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.Text.secondary)

                Spacer(minLength: 8)

                if isShowingDeleted {
                    GlassCommandButton("Restore", systemImage: "arrow.uturn.backward") {
                        restoreSelectedTranscriptions()
                    }

                    GlassCommandButton("Delete Permanently", systemImage: "trash", isDestructive: true) {
                        showPermanentDeleteConfirmation = true
                    }
                } else {
                    GlassCommandButton("Analyze", systemImage: "chart.bar.xaxis") {
                        activePanel = .analysis
                    }

                    GlassCommandButton("Export", systemImage: "square.and.arrow.up") {
                        exportService.exportTranscriptionsToCSV(transcriptions: Array(selectedTranscriptions))
                    }

                    GlassCommandButton("Delete", systemImage: "trash", isDestructive: true) {
                        showDeleteConfirmation = true
                    }
                }
            } else if isShowingDeleted {
                Spacer(minLength: 8)

                GlassCommandButton("Empty", systemImage: "trash.slash", isDestructive: true) {
                    showEmptyConfirmation = true
                }
                .disabled(displayedTranscriptions.isEmpty)
            }

            if !allSelected {
                GlassCommandButton("Select All") {
                    Task { await selectAllTranscriptions() }
                }
                .disabled(displayedTranscriptions.isEmpty)
            }

            if !selectedTranscriptions.isEmpty {
                GlassCommandButton("Deselect All") {
                    selectedTranscriptions.removeAll()
                }
            }

            if !isShowingDeleted {
                Menu("Select Shorter Than") {
                    ForEach(HistorySelectionHelper.durationPresets, id: \.seconds) { preset in
                        Button(preset.label) {
                            Task { await selectShorterThan(preset.seconds) }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppTheme.Text.secondary)
            }

            if selectedTranscriptions.isEmpty {
                Spacer()
            }
        }
        // Same inset as the list, so the bar lines up with the rows above it.
        .padding(.horizontal, HistoryLayout.headerInset)
        .frame(height: HistoryLayout.actionBarHeight)
    }

    // MARK: - Side Panel

    @ViewBuilder
    private var panelContent: some View {
        if let activePanel {
            switch activePanel {
            case .analysis:
                HistoryAnalysisPanelView(
                    transcriptions: Array(selectedTranscriptions),
                    onClose: { self.activePanel = nil }
                )
                .id(selectedTranscriptions.count)
            case .settings:
                HistorySettingsPanel(onClose: { self.activePanel = nil })
            }
        }
    }

    // MARK: - Data Loading

    @MainActor
    private func loadInitialContent() async {
        isLoading = true
        defer {
            isLoading = false
            hasLoadedInitialContent = true
        }

        do {
            paginationCursor = nil
            let items = try modelContext.fetch(cursorQueryDescriptor())
            let page = Array(items.prefix(pageSize))
            displayedTranscriptions = page
            paginationCursor = page.last.map { PaginationCursor(timestamp: $0.timestamp, id: $0.id) }
            hasMoreContent = items.count > pageSize
        } catch {
            print("Error loading transcriptions: \(error)")
        }
    }

    @MainActor
    private func loadMoreContent() async {
        guard !isLoading, hasMoreContent, let paginationCursor else { return }

        isLoading = true
        defer { isLoading = false }

        do {
            let items = try modelContext.fetch(cursorQueryDescriptor(after: paginationCursor))
            let page = Array(items.prefix(pageSize))
            displayedTranscriptions.append(contentsOf: page)
            self.paginationCursor = page.last.map { PaginationCursor(timestamp: $0.timestamp, id: $0.id) }
            hasMoreContent = items.count > pageSize
        } catch {
            print("Error loading more transcriptions: \(error)")
        }
    }

    @MainActor
    private func resetPagination() {
        displayedTranscriptions = []
        paginationCursor = nil
        hasMoreContent = true
        isLoading = false
    }

    // MARK: - Selection & Deletion

    private func toggleSelection(_ transcription: Transcription) {
        if selectedTranscriptions.contains(transcription) {
            selectedTranscriptions.remove(transcription)
        } else {
            selectedTranscriptions.insert(transcription)
        }
        selectionAnchor = transcription
    }

    /// Shift-click selects the range from the anchor, Cmd-click toggles a single row.
    private func handleSelectionClick(_ transcription: Transcription, modifier: HistoryRowClickModifier) {
        let result = HistorySelectionHelper.selection(
            clicking: transcription,
            in: displayedTranscriptions,
            current: selectedTranscriptions,
            anchor: selectionAnchor,
            modifier: modifier
        )
        selectedTranscriptions = result.selection
        selectionAnchor = result.anchor
    }

    private func selectAllVisibleTranscriptions() {
        guard !displayedTranscriptions.isEmpty else { return }
        selectedTranscriptions = HistorySelectionHelper.selectAll(visibleItems: displayedTranscriptions)
        selectionAnchor = displayedTranscriptions.last
    }

    /// Delete / Forward Delete asks to delete the selection; Cmd-A selects every visible row.
    /// A window-level monitor, because clicking a row's checkbox moves AppKit focus away from any
    /// SwiftUI key handler on the list (see `HistoryDeleteKeyHandler`).
    private func installDeleteKeyMonitor() {
        guard deleteKeyMonitor == nil else { return }
        deleteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window != nil, event.window === hostingWindow, detailTranscription == nil else {
                return event
            }
            let isEditingText = hostingWindow?.firstResponder is NSText

            if event.keyCode == UInt16(kVK_ANSI_A),
                event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                !isEditingText
            {
                selectAllVisibleTranscriptions()
                return nil
            }

            guard
                HistoryDeleteKeyHandler.shouldRequestDelete(
                    keyCode: event.keyCode,
                    hasSelection: !selectedTranscriptions.isEmpty,
                    isEditingText: isEditingText
                )
            else { return event }

            if isShowingDeleted {
                showPermanentDeleteConfirmation = true
            } else {
                showDeleteConfirmation = true
            }
            return nil
        }
    }

    private func removeDeleteKeyMonitor() {
        if let deleteKeyMonitor {
            NSEvent.removeMonitor(deleteKeyMonitor)
            self.deleteKeyMonitor = nil
        }
    }

    private func clearSelectionState(for transcription: Transcription) {
        if detailTranscription?.id == transcription.id {
            closeDetail()
        }
        if selectionAnchor == transcription {
            selectionAnchor = nil
        }
        selectedTranscriptions.remove(transcription)
    }

    private func performSoftDeletion(for transcription: Transcription) {
        clearSelectionState(for: transcription)
        TranscriptionTrashService.softDelete(transcription)
    }

    private func performRestore(for transcription: Transcription) {
        clearSelectionState(for: transcription)
        TranscriptionTrashService.restore(transcription)
    }

    private func performPermanentDeletion(for transcription: Transcription) {
        clearSelectionState(for: transcription)
        TranscriptionTrashService.permanentlyDelete(transcription, modelContext: modelContext)
    }

    private func saveAndReload() async {
        do {
            try modelContext.save()
            NotificationCenter.default.post(name: .transcriptionDeleted, object: nil)
            loadModeOptions()
            await loadInitialContent()
        } catch {
            print("Error saving deletion: \(error.localizedDescription)")
            await loadInitialContent()
        }
    }

    private func deleteSelectedTranscriptions() {
        for transcription in selectedTranscriptions {
            performSoftDeletion(for: transcription)
        }
        selectedTranscriptions.removeAll()

        Task { await saveAndReload() }
    }

    private func restoreSelectedTranscriptions() {
        for transcription in selectedTranscriptions {
            performRestore(for: transcription)
        }
        selectedTranscriptions.removeAll()

        Task { await saveAndReload() }
    }

    private func permanentlyDeleteSelectedTranscriptions() {
        for transcription in selectedTranscriptions {
            performPermanentDeletion(for: transcription)
        }
        selectedTranscriptions.removeAll()

        Task { await saveAndReload() }
    }

    private func emptyRecentlyDeleted() {
        Task {
            do {
                let descriptor = FetchDescriptor<Transcription>(predicate: TranscriptionTrashService.deletedPredicate())
                let items = try modelContext.fetch(descriptor)
                for transcription in items {
                    performPermanentDeletion(for: transcription)
                }
                await saveAndReload()
            } catch {
                print("Error emptying Recently Deleted: \(error.localizedDescription)")
            }
        }
    }

    /// Single-row delete from the row's context menu: soft in History, permanent in Recently Deleted.
    private func deleteTranscription(_ transcription: Transcription) {
        if isShowingDeleted {
            performPermanentDeletion(for: transcription)
        } else {
            performSoftDeletion(for: transcription)
        }

        Task { await saveAndReload() }
    }

    @MainActor
    private func selectAllTranscriptions() async {
        do {
            var allDescriptor = FetchDescriptor<Transcription>()
            let showingDeleted = isShowingDeleted

            if !searchText.isEmpty {
                let query = searchText
                allDescriptor.predicate = #Predicate<Transcription> { transcription in
                    (transcription.deletedAt != nil) == showingDeleted
                        && (transcription.text.localizedStandardContains(query)
                            || (transcription.enhancedText?.localizedStandardContains(query) ?? false)
                            || (transcription.title?.localizedStandardContains(query) ?? false))
                }
            } else {
                allDescriptor.predicate = #Predicate<Transcription> { transcription in
                    (transcription.deletedAt != nil) == showingDeleted
                }
            }

            allDescriptor.predicate = limitedToModeFilter(allDescriptor.predicate)
            allDescriptor.propertiesToFetch = [\.id]
            let allTranscriptions = try modelContext.fetch(allDescriptor)
            selectedTranscriptions = Set(displayedTranscriptions)
            selectedTranscriptions.formUnion(allTranscriptions)
        } catch {
            print("Error selecting all transcriptions: \(error)")
        }
    }

    /// Selects every live entry (not just the paged-in ones) shorter than `maxDuration`.
    @MainActor
    private func selectShorterThan(_ maxDuration: TimeInterval) async {
        do {
            var descriptor = FetchDescriptor<Transcription>(
                predicate: HistorySelectionHelper.selectShorterThanPredicate(
                    maxDuration: maxDuration, searchText: searchText, modeFilter: modeFilter)
            )
            descriptor.propertiesToFetch = [\.id]
            selectedTranscriptions = Set(try modelContext.fetch(descriptor))
        } catch {
            print("Error selecting shorter-than transcriptions: \(error)")
        }
    }
}

/// Kept for the app's lifetime; main thread only.
private enum HistoryModeOptionsCache {
    static var options: [HistoryModeOption]?
}

private enum HistoryPanel {
    case analysis
    case settings
}

struct HistoryModeOption: Identifiable, Equatable {
    let name: String
    let iconValue: String?
    let count: Int

    var id: String { name }

    var icon: ModeIcon? {
        guard let value = iconValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value.isValidEmoji ? .emoji(value) : .symbol(value)
    }
}
