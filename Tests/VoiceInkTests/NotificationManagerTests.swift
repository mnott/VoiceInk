import AppKit
import SwiftUI
import Testing
@testable import VoiceInk

@MainActor
struct NotificationManagerTests {
    private static let types: [AppNotificationView.NotificationType] = [.error, .warning, .info, .success, .copied]

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @Test func infoToastAndSweepDoNotCrashConstraintUpdate() {
        let manager = NotificationManager.shared
        let id = manager.showNotification(title: "Unpinned TextEdit \u{2013} Untitled", type: .info, duration: 0.5, playSound: false)
        spin(0.4)
        manager.dismissNotification(ifCurrent: id)
        spin(0.3)

        for type in Self.types {
            for title in ["Done", "Unpinned TextEdit \u{2013} Untitled", String(repeating: "Long notification title ", count: 13)] {
                let id = manager.showNotification(title: title, type: type, duration: 0.5, playSound: false)
                spin(0.4)
                manager.dismissNotification(ifCurrent: id)
                spin(0.3)
            }
        }

        // Replace while visible.
        _ = manager.showNotification(title: "Pinned TextEdit", type: .success, duration: 1, playSound: false)
        spin(0.4)
        let id2 = manager.showNotification(title: String(repeating: "Replacement title ", count: 8), type: .info, duration: 1, playSound: false)
        spin(0.4)
        manager.dismissNotification(ifCurrent: id2)
        spin(0.3)
    }

    @Test func shouldPresentTruthTable() {
        // Enabled: always true
        for type in Self.types {
            #expect(NotificationManager.shouldPresent(type: type, hasAction: false, enabled: true))
            #expect(NotificationManager.shouldPresent(type: type, hasAction: true, enabled: true))
        }
        // Disabled: error always true; info/success/warning without action false, with action true
        #expect(NotificationManager.shouldPresent(type: .error, hasAction: false, enabled: false))
        #expect(NotificationManager.shouldPresent(type: .error, hasAction: true, enabled: false))
        for type in [AppNotificationView.NotificationType.info, .success, .warning, .copied] {
            #expect(!NotificationManager.shouldPresent(type: type, hasAction: false, enabled: false))
            #expect(NotificationManager.shouldPresent(type: type, hasAction: true, enabled: false))
        }
    }

    @Test func deferredPresentationShowsAndDismisses() {
        let manager = NotificationManager.shared
        _ = manager.showNotification(title: "First", type: .info, duration: 0.3, playSound: false)
        let id = manager.showNotification(title: "Second", type: .success, duration: 0.3, playSound: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        manager.dismissNotification(ifCurrent: id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    }
}
