import AppKit
import SwiftUI

// MARK: - Public SwiftUI Modifier

extension View {
    /// Reliable floating tooltip backed by a non-activating `NSPanel` and AppKit
    /// `NSTrackingArea` (`.activeAlways`), bypassing `NSToolTipManager` which
    /// frequently stops firing after the first hover inside `MenuBarExtra(.window)`.
    func floatingHelp(_ text: String) -> some View {
        background(TooltipTrackingRepresentable(text: text))
    }
}

// MARK: - Tracking NSViewRepresentable

private struct TooltipTrackingRepresentable: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> TooltipTrackingView {
        let view = TooltipTrackingView()
        view.update(text: text)
        return view
    }

    func updateNSView(_ nsView: TooltipTrackingView, context: Context) {
        nsView.update(text: text)
    }
}

@MainActor
private final class TooltipTrackingView: NSView {
    let ownerID = UUID()
    private var tooltipText: String = ""
    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Never intercept clicks, drags, scrolls, or SwiftUI hover highlights.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != tooltipText else { return }
        tooltipText = trimmed
        if isPointerInside {
            if trimmed.isEmpty {
                FloatingTooltipController.shared.pointerExited(owner: ownerID)
            } else {
                FloatingTooltipController.shared.updateTextIfActive(owner: ownerID, text: trimmed)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        guard !tooltipText.isEmpty else { return }
        FloatingTooltipController.shared.pointerEntered(
            owner: ownerID,
            text: tooltipText,
            anchorView: self
        )
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        FloatingTooltipController.shared.pointerExited(owner: ownerID)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            isPointerInside = false
            FloatingTooltipController.shared.pointerExited(owner: ownerID)
        }
    }

    /// Visible rect of this view in screen coordinates (respects ScrollView clipping).
    var screenVisibleRect: NSRect? {
        guard let window, window.isVisible else { return nil }
        let vis = visibleRect
        guard !vis.isEmpty else { return nil }
        let inWindow = convert(vis, to: nil)
        return window.convertToScreen(inWindow)
    }
}

// MARK: - Floating Tooltip Panel & Controller

private final class NonActivatingTooltipPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct TooltipBubbleView: View {
    let text: String
    let textWidth: CGFloat

    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.primary)
            .lineSpacing(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: textWidth, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
            )
    }
}

@MainActor
final class FloatingTooltipController {
    static let shared = FloatingTooltipController()

    private let initialDelay: Duration = .milliseconds(420)
    private let glideSwitchDelay: Duration = .milliseconds(120)

    private var panel: NonActivatingTooltipPanel?
    private var effectView: NSVisualEffectView?
    private var hostingView: NSHostingView<TooltipBubbleView>?

    private var activeOwner: UUID?
    private var pendingOwner: UUID?
    private weak var activeAnchorView: TooltipTrackingView?
    private var currentText: String = ""

    private var showTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var lastHideTime: ContinuousClock.Instant?

    private weak var observedWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
    private var localEventMonitor: Any?

    private init() {
        installLocalEventMonitor()
    }

    // MARK: - Lifecycle Events from Tracking Views

    fileprivate func pointerEntered(owner: UUID, text: String, anchorView: TooltipTrackingView) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pointerExited(owner: owner)
            return
        }

        showTask?.cancel()
        pendingOwner = owner
        activeAnchorView = anchorView
        currentText = trimmed

        if let window = anchorView.window {
            observeHostWindow(window)
        }

        // If already visible or hidden moments ago while gliding across adjacent items,
        // switch rapidly like native macOS tooltip glide.
        let isGliding: Bool = {
            if panel?.isVisible == true { return true }
            if let last = lastHideTime {
                return ContinuousClock.now - last < .milliseconds(250)
            }
            return false
        }()
        let delay = isGliding ? glideSwitchDelay : initialDelay

        showTask = Task { @MainActor [weak self, weak anchorView] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.pendingOwner == owner else { return }
            guard let anchorView,
                  let hostWindow = anchorView.window,
                  hostWindow.isVisible,
                  let anchorRect = anchorView.screenVisibleRect else {
                self.hideImmediately()
                return
            }

            let mouse = NSEvent.mouseLocation
            guard anchorRect.insetBy(dx: -3, dy: -3).contains(mouse) else {
                self.hideImmediately()
                return
            }

            self.activeOwner = owner
            self.present(text: self.currentText, anchorRect: anchorRect, mouseLocation: mouse, hostWindow: hostWindow)
        }
    }

    fileprivate func pointerExited(owner: UUID) {
        if pendingOwner == owner {
            showTask?.cancel()
            showTask = nil
            pendingOwner = nil
        }
        if activeOwner == owner {
            hideImmediately()
        }
    }

    fileprivate func updateTextIfActive(owner: UUID, text: String) {
        guard activeOwner == owner || pendingOwner == owner else { return }
        currentText = text
        if activeOwner == owner,
           panel?.isVisible == true,
           let anchorView = activeAnchorView,
           let hostWindow = anchorView.window,
           hostWindow.isVisible,
           let anchorRect = anchorView.screenVisibleRect {
            present(text: text, anchorRect: anchorRect, mouseLocation: NSEvent.mouseLocation, hostWindow: hostWindow)
        }
    }

    func hideImmediately() {
        showTask?.cancel()
        showTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil

        if panel?.isVisible == true {
            lastHideTime = .now
            panel?.orderOut(nil)
        }
        activeOwner = nil
        pendingOwner = nil
        activeAnchorView = nil
    }

    // MARK: - Panel Creation & Positioning

    private func ensurePanel() -> (NonActivatingTooltipPanel, NSVisualEffectView, NSHostingView<TooltipBubbleView>) {
        if let panel, let effectView, let hostingView {
            return (panel, effectView, hostingView)
        }

        let panel = NonActivatingTooltipPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 28),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.animationBehavior = .none

        let effectView = NSVisualEffectView()
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 7
        effectView.layer?.masksToBounds = true

        let hostingView = NSHostingView(rootView: TooltipBubbleView(text: "", textWidth: 100))
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]

        effectView.addSubview(hostingView)
        panel.contentView = effectView

        self.panel = panel
        self.effectView = effectView
        self.hostingView = hostingView
        return (panel, effectView, hostingView)
    }

    private func present(text: String, anchorRect: NSRect, mouseLocation: NSPoint, hostWindow: NSWindow) {
        let (panel, effectView, hostingView) = ensurePanel()

        let font = NSFont.systemFont(ofSize: 11.5)
        let maxNaturalLineWidth = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { ceil((String($0) as NSString).size(withAttributes: [.font: font]).width) }
            .max() ?? 0
        let textWidth = min(max(maxNaturalLineWidth + 2, 16), 282)

        panel.appearance = hostWindow.effectiveAppearance
        hostingView.rootView = TooltipBubbleView(text: text, textWidth: textWidth)
        hostingView.frame = NSRect(x: 0, y: 0, width: textWidth + 18, height: 1000)
        hostingView.layoutSubtreeIfNeeded()

        let fit = hostingView.fittingSize
        let size = NSSize(width: ceil(max(fit.width, 24)), height: ceil(max(fit.height, 22)))

        let screenFrame = (hostWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = computeOrigin(
            panelSize: size,
            anchorRect: anchorRect,
            mouseLocation: mouseLocation,
            screenFrame: screenFrame
        )

        effectView.frame = NSRect(origin: .zero, size: size)
        hostingView.frame = NSRect(origin: .zero, size: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.invalidateShadow()
        panel.orderFrontRegardless()

        startWatchdog()
    }

    private func computeOrigin(
        panelSize: NSSize,
        anchorRect: NSRect,
        mouseLocation: NSPoint,
        screenFrame: NSRect
    ) -> NSPoint {
        let margin: CGFloat = 8
        let gap: CGFloat = 6

        var x: CGFloat
        var y: CGFloat

        if anchorRect.height > 64 {
            // Tall containers (e.g. log viewer): anchor near the pointer rather than far below the box.
            x = mouseLocation.x + 12
            y = mouseLocation.y - panelSize.height - 18
            if y < screenFrame.minY + margin {
                y = mouseLocation.y + 16
            }
        } else {
            // Rows, buttons, stats: anchor cleanly beneath the hovered element, flipping above if needed.
            x = anchorRect.midX - panelSize.width / 2
            y = anchorRect.minY - panelSize.height - gap
            if y < screenFrame.minY + margin {
                y = anchorRect.maxY + gap
            }
        }

        let minX = screenFrame.minX + margin
        let maxX = max(minX, screenFrame.maxX - panelSize.width - margin)
        x = min(max(x, minX), maxX)

        let minY = screenFrame.minY + margin
        let maxY = max(minY, screenFrame.maxY - panelSize.height - margin)
        y = min(max(y, minY), maxY)

        return NSPoint(x: round(x), y: round(y))
    }

    // MARK: - Guards Against Stuck Tooltips

    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self else { return }
                guard self.panel?.isVisible == true else { return }
                guard let anchorView = self.activeAnchorView,
                      let hostWindow = anchorView.window,
                      hostWindow.isVisible,
                      let anchorRect = anchorView.screenVisibleRect,
                      anchorRect.insetBy(dx: -5, dy: -5).contains(NSEvent.mouseLocation) else {
                    self.hideImmediately()
                    return
                }
            }
        }
    }

    private func observeHostWindow(_ window: NSWindow) {
        guard observedWindow !== window else { return }
        clearWindowObservers()
        observedWindow = window

        let nc = NotificationCenter.default
        let names: [NSNotification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMoveNotification,
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hideImmediately()
                }
            }
            windowObservers.append(token)
        }
        let appToken = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hideImmediately()
            }
        }
        windowObservers.append(appToken)
    }

    private func clearWindowObservers() {
        let nc = NotificationCenter.default
        for token in windowObservers {
            nc.removeObserver(token)
        }
        windowObservers.removeAll()
        observedWindow = nil
    }

    private func installLocalEventMonitor() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.hideImmediately()
            }
            return event
        }
    }
}
