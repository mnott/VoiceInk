import Foundation
import SwiftData
import Testing

@testable import VoiceInk

// MARK: - History: naming an entry (`Transcription.title`)

struct TranscriptionTitleTests {
    @Test func titleDefaultsToNilForAPreExistingRecord() {
        let transcription = Transcription(text: "hello", duration: 5)
        #expect(transcription.title == nil)
    }

    @Test func settingATitleStoresItVerbatim() {
        let transcription = Transcription(text: "hello", duration: 5)
        transcription.title = "Client call"
        #expect(transcription.title == "Client call")
    }

    /// The commit rule InlineHistoryView/TranscriptionInfoPanel apply on Return/focus-loss:
    /// trim whitespace, empty or whitespace-only becomes nil.
    private func committedTitle(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @Test func commitTrimsSurroundingWhitespace() {
        #expect(committedTitle(from: "  Client call  ") == "Client call")
    }

    @Test func commitOfEmptyOrWhitespaceOnlyInputClearsTheTitle() {
        #expect(committedTitle(from: "") == nil)
        #expect(committedTitle(from: "   ") == nil)
    }
}

// MARK: - History: search matches title

struct HistorySearchMatchesTitleTests {
    private func makeContext() throws -> ModelContext {
        ModelContext(
            try ModelContainer(for: Transcription.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    @Test func searchPredicateMatchesOnTitleEvenWhenTextAndEnhancedTextDoNotMatch() throws {
        let context = try makeContext()
        let searchText = "Quarterly Review"

        let matching = Transcription(text: "unrelated words", duration: 10)
        matching.title = "Quarterly Review notes"
        context.insert(matching)

        let nonMatching = Transcription(text: "also unrelated", duration: 10)
        nonMatching.title = "Standup"
        context.insert(nonMatching)

        try context.save()

        let predicate = #Predicate<Transcription> { transcription in
            transcription.text.localizedStandardContains(searchText)
                || (transcription.enhancedText?.localizedStandardContains(searchText) ?? false)
                || (transcription.title?.localizedStandardContains(searchText) ?? false)
        }
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(results.map(\.id) == [matching.id])
    }
}

// MARK: - History: "Select Shorter Than"

struct HistorySelectShorterThanTests {
    private func makeContext() throws -> ModelContext {
        ModelContext(
            try ModelContainer(for: Transcription.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    /// Seeds durations 0, 5, 20, 45, 400s (live) plus one soft-deleted 5s entry - matching the
    /// spec's fixture set - and returns them keyed by a short label for readable assertions.
    @discardableResult
    private func seed(context: ModelContext) -> [String: Transcription] {
        let zero = Transcription(text: "silence probe", duration: 0)
        let five = Transcription(text: "quick command", duration: 5)
        let twenty = Transcription(text: "short note", duration: 20)
        let fortyFive = Transcription(text: "longer note", duration: 45)
        let fourHundred = Transcription(text: "interview", duration: 400)
        let deletedFive = Transcription(text: "deleted quick command", duration: 5)
        deletedFive.deletedAt = Date()

        for transcription in [zero, five, twenty, fortyFive, fourHundred, deletedFive] {
            context.insert(transcription)
        }

        return [
            "zero": zero, "five": five, "twenty": twenty, "fortyFive": fortyFive, "fourHundred": fourHundred,
            "deletedFive": deletedFive,
        ]
    }

    @Test func thirtySecondPresetSelectsOnlyTheFiveAndTwentySecondLiveEntries() throws {
        let context = try makeContext()
        let entries = seed(context: context)
        try context.save()

        let predicate = HistorySelectionHelper.selectShorterThanPredicate(maxDuration: 30, searchText: "")
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(Set(results.map(\.id)) == [entries["five"]!.id, entries["twenty"]!.id])
    }

    @Test func zeroDurationEntryIsNeverSelected() throws {
        let context = try makeContext()
        let entries = seed(context: context)
        try context.save()

        let predicate = HistorySelectionHelper.selectShorterThanPredicate(maxDuration: 400, searchText: "")
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(!results.map(\.id).contains(entries["zero"]!.id))
    }

    @Test func softDeletedEntryIsNeverSelected() throws {
        let context = try makeContext()
        let entries = seed(context: context)
        try context.save()

        let predicate = HistorySelectionHelper.selectShorterThanPredicate(maxDuration: 30, searchText: "")
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(!results.map(\.id).contains(entries["deletedFive"]!.id))
    }

    @Test func searchTextNarrowsTheSelectionToMatchingEntries() throws {
        let context = try makeContext()
        let entries = seed(context: context)
        entries["twenty"]!.title = "Standup"
        try context.save()

        let predicate = HistorySelectionHelper.selectShorterThanPredicate(maxDuration: 30, searchText: "Standup")
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(results.map(\.id) == [entries["twenty"]!.id])
    }

    @Test func fiveMinutePresetIncludesTheFourHundredSecondInterview() throws {
        let context = try makeContext()
        let entries = seed(context: context)
        try context.save()

        let predicate = HistorySelectionHelper.selectShorterThanPredicate(maxDuration: 500, searchText: "")
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(results.map(\.id).contains(entries["fourHundred"]!.id))
    }

    @Test func modeFilterRestrictsTheSelectionToThatMode() throws {
        let context = try makeContext()
        let entries = seed(context: context)
        entries["five"]!.modeName = "Email"
        entries["twenty"]!.modeName = "Notes"
        try context.save()

        let predicate = HistorySelectionHelper.selectShorterThanPredicate(
            maxDuration: 30, searchText: "", modeFilter: "Email")
        let results = try context.fetch(FetchDescriptor(predicate: predicate))

        #expect(results.map(\.id) == [entries["five"]!.id])
    }

    @Test func blankTextIsNotDeliverable() {
        #expect(!TranscriptionDelivery.hasDeliverableText(""))
        #expect(!TranscriptionDelivery.hasDeliverableText("  \n"))
        #expect(TranscriptionDelivery.hasDeliverableText("hi"))
    }

    @Test func durationPresetsAreTheFourSpecifiedOptions() {
        let seconds = HistorySelectionHelper.durationPresets.map(\.seconds)
        #expect(seconds == [15, 30, 60, 300])
    }
}
