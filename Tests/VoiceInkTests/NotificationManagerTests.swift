import AppKit
import SwiftUI
import Testing
@testable import VoiceInk

@MainActor
struct NotificationManagerTests {
    private static let types: [AppNotificationView.NotificationType] = [.error, .warning, .info, .success, .copied]

    @Test func hostedPillSurvivesRepeatedLayoutPasses() {
        for type in Self.types {
            for title in ["Done", String(repeating: "Long notification title ", count: 13)] {
                let view = AppNotificationView(
                    title: title,
                    type: type,
                    countdown: NotificationCountdown(duration: 3, deadline: .distantFuture),
                    onClose: {},
                    onTap: nil
                )
                let hosting = NSHostingView(rootView: view)
                hosting.sizingOptions = []
                let size = hosting.fittingSize
                #expect(size.width > 0 && size.height > 0)

                let panel = NSPanel(
                    contentRect: NSRect(origin: .zero, size: size),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                panel.contentView = hosting
                for _ in 0..<5 {
                    panel.setFrame(NSRect(origin: .zero, size: size), display: true)
                    hosting.updateConstraintsForSubtreeIfNeeded()
                    hosting.layoutSubtreeIfNeeded()
                }
                #expect(hosting.frame.size.width > 0 && hosting.frame.size.height > 0)
            }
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
