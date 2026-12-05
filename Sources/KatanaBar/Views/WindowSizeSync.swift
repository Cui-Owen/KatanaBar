import AppKit
import SwiftUI

/// Keeps the `MenuBarExtra(.window)` NSWindow content size tightly locked to the
/// SwiftUI view's intrinsic height — shrinking the window back down when returning
/// from a taller subpage or when rows disappear, while pinning `frame.maxY` flush
/// under the macOS menu bar so no transparent top/bottom bands ever appear.
struct MenuBarWindowSizeSync: NSViewRepresentable {
    let targetWidth: CGFloat
    let targetHeight: CGFloat

    func makeNSView(context: Context) -> WindowSyncBackingView {
        let view = WindowSyncBackingView()
        view.updateTarget(width: targetWidth, height: targetHeight)
        return view
    }

    func updateNSView(_ nsView: WindowSyncBackingView, context: Context) {
        nsView.updateTarget(width: targetWidth, height: targetHeight)
    }

    final class WindowSyncBackingView: NSView {
        private var targetWidth: CGFloat = 0
        private var targetHeight: CGFloat = 0
        private var pendingSync = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWindowNotification(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWindowNotification(_:)),
                name: NSWindow.didExposeNotification,
                object: window
            )
            scheduleSync()
        }

        @objc private func handleWindowNotification(_ note: Notification) {
            scheduleSync()
        }

        override func layout() {
            super.layout()
            if let window, targetHeight > 40 {
                let currentH = window.contentRect(forFrameRect: window.frame).height
                let maxVisibleH = (window.screen ?? NSScreen.main).map { $0.visibleFrame.height - 16 } ?? 860
                let clampedH = min(targetHeight, maxVisibleH)
                if abs(currentH - clampedH) > 1.0 {
                    scheduleSync()
                }
            }
        }

        func updateTarget(width: CGFloat, height: CGFloat) {
            let roundedW = ceil(width)
            let roundedH = ceil(height)
            guard roundedW > 40, roundedH > 40 else { return }
            let changed = abs(roundedW - targetWidth) > 0.5 || abs(roundedH - targetHeight) > 0.5
            targetWidth = roundedW
            targetHeight = roundedH
            if changed {
                scheduleSync()
            }
        }

        private func scheduleSync() {
            guard !pendingSync else { return }
            pendingSync = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingSync = false
                self.applyWindowSizeIfNeeded()
            }
        }

        private func applyWindowSizeIfNeeded() {
            guard let window = self.window, targetWidth > 40, targetHeight > 40 else { return }
            let maxVisibleH = (window.screen ?? NSScreen.main).map { $0.visibleFrame.height - 16 } ?? 860
            let clampedH = min(targetHeight, maxVisibleH)
            let desiredContent = NSSize(width: targetWidth, height: clampedH)

            window.contentMinSize = NSSize(width: targetWidth, height: 60)
            window.contentMaxSize = NSSize(width: targetWidth, height: maxVisibleH)
            window.contentView?.invalidateIntrinsicContentSize()

            let currentContent = window.contentRect(forFrameRect: window.frame).size
            guard abs(currentContent.height - desiredContent.height) > 1.0
                || abs(currentContent.width - desiredContent.width) > 1.0 else {
                return
            }

            var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: desiredContent))
            newFrame.origin.x = window.frame.origin.x
            // Pin top edge (maxY) so the menu bar panel stays flush beneath the status bar
            newFrame.origin.y = window.frame.maxY - newFrame.height
            window.setFrame(newFrame, display: window.isVisible, animate: false)
        }
    }
}
