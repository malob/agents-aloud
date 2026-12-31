import AppKit
import OSLog
import SwiftUI

// Owns the app's floating panels: the transient "Live Speak on"
// notice shown when a session is auto-enabled, and the persistent
// suspended-speech chip that appears when messages are stacking up
// behind a pause or a hold. Both are NSPanels, not user
// notifications or in-app views, because of three hard requirements:
//
//  - It must appear over a full-screen space, on the display the
//    user is actually working on: `.canJoinAllSpaces` +
//    `.fullScreenAuxiliary` let the panel join another app's
//    full-screen space, and `NSScreen.main` is the screen holding
//    keyboard focus (not necessarily the one with our window).
//  - It must never steal focus from the terminal the user is typing
//    in: `.nonactivatingPanel` + `orderFrontRegardless()` (and never
//    makeKey), so a click on Turn Off doesn't deactivate the
//    frontmost app.
//  - User notifications don't fit: banners self-dismiss in ~5 s
//    unless the user changes a System Settings style, Focus modes
//    suppress them entirely, and they aren't clickable-without-
//    activation in the same way.
@MainActor
final class LiveSpeakToastPanelPresenter: LiveSpeakToastPresenting {
    private enum Toast {
        case autoEnabled(SessionSummary, onTurnOff: @MainActor () -> Void)
        case rewriteFailed(reason: String)
    }

    // One toast at a time; later arrivals queue behind the current
    // one so a burst of new sessions doesn't stack panels.
    private var pending: [Toast] = []
    private var currentPanel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    // The chip is independent of the toast queue — it's a state
    // mirror, not an event, so it has its own slot and never waits
    // its turn behind a toast.
    private var chipPanel: NSPanel?
    private var chipHosting: NSHostingView<SuspendedSpeechChipView>?
    private var chipState: SuspendedSpeechState?

    private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "Toast")

    static let displayDuration: Duration = .seconds(10)

    func presentAutoEnabledToast(
        for session: SessionSummary,
        onTurnOff: @escaping @MainActor () -> Void
    ) {
        enqueue(.autoEnabled(session, onTurnOff: onTurnOff))
    }

    func presentRewriteFailureToast(reason: String) {
        enqueue(.rewriteFailed(reason: reason))
    }

    private func enqueue(_ toast: Toast) {
        pending.append(toast)
        if currentPanel == nil {
            showNext()
        }
    }

    // Push the current suspended-speech state at the chip. Called on
    // every change to the queue depth / pause / hold, so it has to be
    // cheap and flicker-free when only the count moved.
    func updateSuspendedSpeech(
        _ state: SuspendedSpeechState?,
        onResume: @escaping @MainActor () -> Void,
        onClear: @escaping @MainActor () -> Void
    ) {
        guard state != chipState else { return }
        chipState = state

        guard let state else {
            chipPanel?.orderOut(nil)
            chipPanel = nil
            chipHosting = nil
            layoutPanels()
            return
        }

        let view = SuspendedSpeechChipView(state: state, onResume: onResume, onClear: onClear)

        // Update the hosting view in place rather than rebuilding the
        // panel the way toasts do. The chip is persistent and its
        // count moves every time a message stacks up, so an orderOut /
        // orderFront cycle per arrival would visibly flicker.
        if let chipHosting, let chipPanel {
            chipHosting.rootView = view
            chipPanel.setContentSize(chipHosting.fittingSize)
            layoutPanels()
            return
        }

        let hosting = NSHostingView(rootView: view)
        let panel = makeFloatingPanel()
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        chipHosting = hosting
        chipPanel = panel
        layoutPanels()
        panel.orderFrontRegardless()
        logger.info(
            "Suspended-speech chip shown reason=\(String(describing: state.reason), privacy: .public) waiting=\(state.waiting, privacy: .public)"
        )
    }

    private func showNext() {
        guard !pending.isEmpty else { return }
        let toast = pending.removeFirst()

        let panel = makePanel(for: toast)
        currentPanel = panel
        layoutPanels()
        panel.orderFrontRegardless()
        logger.info(
            "Toast shown frame=\(String(describing: panel.frame), privacy: .public) screen=\(self.targetScreen()?.localizedName ?? "nil", privacy: .public) visible=\(panel.isVisible, privacy: .public)"
        )

        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: Self.displayDuration)
            guard !Task.isCancelled else { return }
            self?.dismissCurrent()
        }
    }

    private func dismissCurrent() {
        dismissTask?.cancel()
        dismissTask = nil
        currentPanel?.orderOut(nil)
        currentPanel = nil
        showNext()
        // Covers the pending-empty case showNext() returns early from:
        // the chip needs to slide back up into the vacated slot.
        layoutPanels()
    }

    // The shared panel configuration. Every flag here is load-bearing
    // for the "floats over another app's full-screen space without
    // stealing focus" requirement documented at the top of this file.
    private func makeFloatingPanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .utilityWindow
        return panel
    }

    // A fresh panel per toast: content is static for its lifetime and
    // rebuilding sidesteps stale-hosting-view sizing when the next
    // toast's text differs.
    private func makePanel(for toast: Toast) -> NSPanel {
        let panel = makeFloatingPanel()

        let onDismiss: () -> Void = { [weak self] in self?.dismissCurrent() }
        let view: AnyView = switch toast {
        case let .autoEnabled(session, onTurnOff):
            AnyView(LiveSpeakToastView(
                session: session,
                onTurnOff: {
                    onTurnOff()
                    onDismiss()
                },
                onDismiss: onDismiss
            ))
        case let .rewriteFailed(reason):
            AnyView(RewriteFailureToastView(reason: reason, onDismiss: onDismiss))
        }
        let hosting = NSHostingView(rootView: view)
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        return panel
    }

    // The display the user is looking at. NOT NSScreen.main — for a
    // background app that's the screen of ITS OWN key window, so the
    // toast landed on whatever display the app's window was parked on
    // (observed: MacBook screen while the user worked on the external).
    // The mouse pointer is the best permission-free attention proxy;
    // reading another app's focused-window screen would need the
    // Accessibility permission.
    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSPointInRect(mouse, $0.frame) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    // Stacks whatever is visible down from the top-right corner, chip
    // first. Re-resolves targetScreen() on every call rather than
    // pinning the chip to the display it first appeared on, so a chip
    // that's been up for ten minutes migrates to wherever the user is
    // the next time its count changes. It deliberately doesn't chase
    // the mouse continuously — that would need a poll, and the panel
    // moving under an idle pointer is worse than it staying put.
    private func layoutPanels() {
        guard let screen = targetScreen() else { return }
        let frame = screen.visibleFrame
        var top = frame.maxY - 16

        for panel in [chipPanel, currentPanel].compactMap({ $0 }) {
            panel.setFrameOrigin(
                NSPoint(
                    x: frame.maxX - panel.frame.width - 16,
                    y: top - panel.frame.height
                )
            )
            top -= panel.frame.height + 8
        }
    }
}

// "Speech is stopped and things are piling up behind it": paused, held, or
// stopped by a playback failure, in which case it says why. Persistent
// by design — the failure mode it exists to catch is pausing, getting
// absorbed in what you were doing, and discovering a ten-minute
// backlog later. Resume is the primary action because that's the way
// out of the state 90% of the time; Clear is the escape hatch when
// the backlog has gone stale.
struct SuspendedSpeechChipView: View {
    let state: SuspendedSpeechState
    let onResume: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                if case let .failed(message) = state.reason {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(width: 260, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("\(state.waiting) waiting")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 140, alignment: .leading)

            Button(resumeLabel, action: onResume)
                .buttonStyle(.borderedProminent)

            Button("Clear", action: onClear)
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var title: String {
        switch state.reason {
        case .paused: return "Speech paused"
        case .holding: return "Holding new messages"
        case .failed: return "Speech stopped"
        }
    }

    private var resumeLabel: String {
        if case .failed = state.reason { return "Try Again" }
        return "Resume"
    }

    // Matches the toolbar Hold glyph for the holding case, and stays
    // clear of it for the paused case, so the chip says which of the
    // two controls put you here.
    private var symbolName: String {
        switch state.reason {
        case .paused: return "pause.circle.fill"
        case .holding: return "hand.raised.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
}

struct LiveSpeakToastView: View {
    let session: SessionSummary
    let onTurnOff: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            SourceBrandIcon(source: session.source, size: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("Live Speak on")
                    .font(.headline)
                Text(session.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 280, alignment: .leading)

            Button("Turn Off", action: onTurnOff)
                .buttonStyle(.bordered)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

// The rewriter failed, so what's playing is the message as written. Without
// this the only symptom is speech full of Markdown and URLs.
struct RewriteFailureToastView: View {
    let reason: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "text.badge.xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("Reading messages as written")
                    .font(.headline)
                Text("The speech rewriter failed: \(reason)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .frame(width: 280, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
