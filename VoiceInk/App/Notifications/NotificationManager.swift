import AppKit
import SwiftUI

@MainActor
final class NotificationManager {
    static let shared = NotificationManager()

    // Room below the pill for the slide in and out.
    static let slideDistance: CGFloat = 10

    static let showOnScreenNotificationsKey = "showOnScreenNotifications"

    /// Pure decision: whether the pill panel should be presented for a toast.
    /// Errors and toasts that need the user to act are always shown; info/success/warning
    /// (and copied) without an action are hidden when the setting is off.
    static func shouldPresent(type: AppNotificationView.NotificationType, hasAction: Bool, enabled: Bool) -> Bool {
        if !enabled {
            switch type {
            case .error:
                return true
            default:
                return hasAction
            }
        }
        return true
    }

    private let presentation = NotificationPresentation()
    private var panel: NSPanel?
    private var dismissTimer: Timer?
    private var isHiding = false
    // Bumped by every show and hide, so a stale hide never closes a newer notification.
    private var generation = 0
    private var latestRequestID: UUID?

    private init() {}

    @discardableResult
    func showNotification(
        title: String,
        type: AppNotificationView.NotificationType,
        duration: TimeInterval = 3.0,
        playSound: Bool = true,
        onTap: (() -> Void)? = nil,
        actionButton: (label: String, action: () -> Void)? = nil
    ) -> UUID {
        let hasAction = onTap != nil || actionButton != nil
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: Self.showOnScreenNotificationsKey) == nil
            ? true
            : defaults.bool(forKey: Self.showOnScreenNotificationsKey)
        let shouldPresent = Self.shouldPresent(type: type, hasAction: hasAction, enabled: enabled)

        if type == .error, playSound {
            SoundManager.shared.playEscSound()
        }

        let item = NotificationPresentation.Item(
            id: UUID(),
            title: title,
            type: type,
            duration: duration,
            onTap: onTap,
            actionButton: actionButton
        )

        if shouldPresent {
            let countdown = NotificationCountdown(duration: duration, deadline: Date().addingTimeInterval(duration))
            generation += 1
            isHiding = false
            latestRequestID = item.id
            present(item, countdown: countdown)
            scheduleDismiss(after: duration, id: item.id)
        }

        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: title,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
        return item.id
    }

    func dismissNotification() {
        guard let panel, presentation.item != nil, !isHiding else { return }
        dismissTimer?.invalidate()
        dismissTimer = nil
        isHiding = true
        generation += 1
        let hideGeneration = generation

        withAnimation(.easeIn(duration: 0.2)) {
            presentation.isShown = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self, self.generation == hideGeneration else { return }
            panel.orderOut(nil)
            self.presentation.item = nil
            self.isHiding = false
        }
    }

    func dismissNotification(ifCurrent notificationID: UUID) {
        guard presentation.item?.id == notificationID, !isHiding else { return }
        dismissNotification()
    }

    // MARK: - Private

    private func present(_ item: NotificationPresentation.Item, countdown: NotificationCountdown) {
        guard latestRequestID == item.id else { return }
        let size = Self.pillSize(for: item)

        if let panel, panel.isVisible, presentation.item != nil, presentation.isShown {
            // Replace in place: the text cross-fades and the pill resizes.
            withAnimation(.easeInOut(duration: 0.2)) {
                presentation.item = item
                presentation.countdown = countdown
                presentation.pillSize = size
            }
            if let frame = Self.panelFrame(for: size, on: panel.screen ?? RecorderScreenResolver.resolve()) {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(frame, display: true)
                }
            }
        } else {
            guard let frame = Self.panelFrame(for: size, on: RecorderScreenResolver.resolve()) else {
                return
            }
            let panel = self.panel ?? makePanel()
            self.panel = panel
            presentation.isShown = false
            presentation.item = item
            presentation.countdown = countdown
            presentation.pillSize = size
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
            // Let the hidden state render once so the appearance animates.
            DispatchQueue.main.async { [presentation] in
                guard presentation.item?.id == item.id else { return }
                withAnimation(Self.appearAnimation) {
                    presentation.isShown = true
                }
            }
        }
    }

    private static var appearAnimation: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeOut(duration: 0.2)
            : .spring(response: 0.35, dampingFraction: 0.8)
    }

    private func makePanel() -> NSPanel {
        let hostingView = NSHostingView(
            rootView: NotificationHostView(
                presentation: presentation,
                onClose: { [weak self] id in self?.dismissNotification(ifCurrent: id) },
                onHover: { [weak self] id, hovering in self?.setHovering(hovering, id: id) }
            )
        )
        hostingView.sizingOptions = []

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.isFloatingPanel = true
        panel.level = .mainMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }

    private func scheduleDismiss(after delay: TimeInterval, id: UUID) {
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.dismissNotification(ifCurrent: id)
            }
        }
    }

    // The countdown and its bar stop while the pointer is over the notification.
    private func setHovering(_ hovering: Bool, id: UUID) {
        guard presentation.item?.id == id, !isHiding else { return }
        var countdown = presentation.countdown
        if hovering {
            guard countdown.pausedRemaining == nil else { return }
            countdown.pausedRemaining = max(0, countdown.deadline.timeIntervalSinceNow)
            dismissTimer?.invalidate()
            dismissTimer = nil
        } else {
            guard let remaining = countdown.pausedRemaining else { return }
            countdown.pausedRemaining = nil
            countdown.deadline = Date().addingTimeInterval(remaining)
            scheduleDismiss(after: remaining, id: id)
        }
        presentation.countdown = countdown
    }

    private static func pillSize(for item: NotificationPresentation.Item) -> NSSize {
        let size = NSHostingView(
            rootView: AppNotificationView(
                title: item.title,
                type: item.type,
                countdown: NotificationCountdown(duration: item.duration, deadline: .distantFuture),
                onClose: {},
                onTap: nil,
                actionButton: item.actionButton
            )
        ).fittingSize
        // Whole points, so the panel and the fixed-size content never disagree.
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    // Same resting position as before; the panel adds room below for the slide.
    private static func panelFrame(for pillSize: NSSize, on screen: NSScreen?) -> NSRect? {
        guard let screen else { return nil }
        let screenRect = screen.visibleFrame
        let bottomPadding: CGFloat = 24
        let componentHeight: CGFloat = 34
        let notificationSpacing: CGFloat = 16
        let pillY = screenRect.minY + bottomPadding + componentHeight + notificationSpacing
        return NSRect(
            x: screenRect.midX - pillSize.width / 2,
            y: pillY - slideDistance,
            width: pillSize.width,
            height: pillSize.height + slideDistance
        )
    }
}

@MainActor
final class NotificationPresentation: ObservableObject {
    struct Item {
        let id: UUID
        let title: String
        let type: AppNotificationView.NotificationType
        let duration: TimeInterval
        let onTap: (() -> Void)?
        let actionButton: (label: String, action: () -> Void)?
    }

    @Published var item: Item?
    @Published var isShown = false
    @Published var pillSize = NSSize.zero
    @Published var countdown = NotificationCountdown(duration: 1, deadline: .distantFuture)
}

private struct NotificationHostView: View {
    @ObservedObject var presentation: NotificationPresentation
    let onClose: (UUID) -> Void
    let onHover: (UUID, Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let moved = !presentation.isShown && !reduceMotion
        ZStack(alignment: .top) {
            if let item = presentation.item {
                AppNotificationView(
                    title: item.title,
                    type: item.type,
                    countdown: presentation.countdown,
                    onClose: { onClose(item.id) },
                    onTap: item.onTap,
                    actionButton: item.actionButton,
                    onHover: { hovering in onHover(item.id, hovering) }
                )
                .id(item.id)
                .transition(.opacity)
            }
        }
        // Fixed to the panel size: a flexible frame lets the content and the panel
        // chase each other's size in the window's constraint update.
        .frame(
            width: presentation.pillSize.width,
            height: presentation.pillSize.height + NotificationManager.slideDistance,
            alignment: .top
        )
        .offset(y: moved ? NotificationManager.slideDistance : 0)
        .scaleEffect(moved ? 0.96 : 1, anchor: .bottom)
        .opacity(presentation.isShown ? 1 : 0)
    }
}
