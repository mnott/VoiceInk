import Foundation
import Testing

@testable import VoiceInk

/// The speaker library's sample clip: a slot's turns concatenated in chronological order
/// (silence-separated, capped at 10 s) instead of a single loudest 4 s turn, and turns only
/// 0.8 s+ are allowed into the CLIP - so a slot of short interjections is no longer silent.
/// Embedding eligibility is deliberately unchanged: a turn below 1.5 s never feeds `enrollment`.
struct MeetingSpeakerClipTests {
    // Mirrors `MeetingSpeakerIdentifier`'s constants (16 kHz timebase).
    private let second = 16_000

    private func turn(start: Int, end: Int) -> MeetingTurnRecord {
        MeetingTurnRecord(isMe: false, diarizedSlot: 0, speakerID: nil, start: start, end: end, text: "hello")
    }

    /// A channel of constant non-zero samples, so any appended turn is detectable.
    private let channel = [Int16](repeating: 7, count: 400_000)

    @Test func clipConcatenatesTurnsInOrderWithSilenceSeparators() {
        let audio = MeetingSpeakerIdentifier.enrollmentAudio(
            for: [turn(start: 0, end: 2 * second), turn(start: 3 * second, end: 5 * second)],
            channel: channel)

        let clip = audio?.clip ?? []
        // 2 s of speech + 0.25 s of silence + 2 s of speech.
        #expect(clip.count == 4 * second + second / 4)
        #expect(clip.first == 7, "the clip must start with the first turn's audio")
        let junction = clip[2 * second..<(2 * second + second / 4)]
        #expect(junction.allSatisfy { $0 == 0 }, "turns must be joined by silence, not run together")
        #expect(clip.last == 7, "the clip must end with the second turn's audio")
    }

    @Test func clipIsCappedAtTenSeconds() {
        let turns = (0..<5).map { turn(start: $0 * 4 * second, end: $0 * 4 * second + 3 * second) }
        let audio = MeetingSpeakerIdentifier.enrollmentAudio(for: turns, channel: channel)

        #expect(audio?.clip.count == 10 * second, "5 x 3 s turns must truncate to the 10 s cap, not overflow")
    }

    @Test func shortTurnOnlySlotNowYieldsAClipWithNoEnrollment() {
        // Every turn is 1 s: too short to embed (1.5 s floor) but long enough for the clip
        // (0.8 s floor) - exactly the slot that used to get NO clip at all.
        let turns = [turn(start: 0, end: second), turn(start: 2 * second, end: 3 * second)]
        let audio = MeetingSpeakerIdentifier.enrollmentAudio(for: turns, channel: channel)

        #expect(audio != nil)
        #expect(audio?.enrollment.isEmpty == true, "embedding eligibility is unchanged: 1 s turns never enroll")
        #expect(audio?.clip.count == 2 * second + second / 4)
    }

    @Test func turnsBelowTheClipFloorYieldNothing() {
        let turns = [turn(start: 0, end: second / 2)]
        #expect(MeetingSpeakerIdentifier.enrollmentAudio(for: turns, channel: channel) == nil)
    }

    @Test func turnsPastTheChannelsEndAreExcludedFromBothClipAndEnrollment() {
        let turns = [turn(start: 0, end: 2 * second), turn(start: 2 * second, end: 500_000)]
        let audio = MeetingSpeakerIdentifier.enrollmentAudio(for: turns, channel: channel)

        #expect(audio?.clip.count == 2 * second, "only the turn fully inside the channel counts")
        #expect(audio?.enrollment.count == 2 * second)
    }

    @Test func enrollmentStillCapsAtTenSecondsOfEligibleTurns() {
        let turns = (0..<5).map { turn(start: $0 * 4 * second, end: $0 * 4 * second + 3 * second) }
        let audio = MeetingSpeakerIdentifier.enrollmentAudio(for: turns, channel: channel)

        #expect(audio?.enrollment.count == 10 * second)
    }
}
