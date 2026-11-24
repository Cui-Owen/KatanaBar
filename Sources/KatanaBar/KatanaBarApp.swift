import AppKit
import Foundation
import SwiftUI

enum AppIconLoader {
    /// Black + clear template image (HIG: menu bar extras), so the system tints it
    /// for light/dark menu bars and the highlighted state. Falls back to the colour icon.
    @MainActor
    static let menuBarImage: NSImage? = {
        if let template = Bundle.main.image(forResource: "MenuBarTemplate") {
            template.size = NSSize(width: 16, height: 16)
            template.isTemplate = true
            return template
        }
        guard let img = Bundle.main.image(forResource: "MenuBarIcon") else {
            return nil
        }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = false
        return img
    }()

    @MainActor
    static let headerAvatarImage: NSImage? = {
        guard let img = Bundle.main.image(forResource: "HeaderAvatar") else {
            return nil
        }
        img.size = NSSize(width: 26, height: 26)
        img.isTemplate = false
        return img
    }()
}

@main
struct KatanaBarApp: App {
    @StateObject private var settings: AppSettings
    @StateObject private var store: ClusterStore

    init() {
        if CommandLine.arguments.contains("--status") {
            Self.runStatusAndExit()
        }
        let appSettings = AppSettings.shared
        _settings = StateObject(wrappedValue: appSettings)
        _store = StateObject(wrappedValue: ClusterStore.shared)
    }

    var body: some Scene {
        MenuBarExtra {
            MainPopoverView(store: store, settings: settings)
        } label: {
            HStack(spacing: 5) {
                if let customIcon = AppIconLoader.menuBarImage {
                    Image(nsImage: customIcon)
                } else {
                    Image(systemName: store.menuBarSymbolName)
                }
                Text(store.menuBarTitle)
                    .monospacedDigit()
            }
        }
        .menuBarExtraStyle(.window)
    }

    private static func runStatusAndExit() -> Never {
        let host = UserDefaults.standard.string(forKey: "sshHostAlias") ?? "katana"
        let sema = DispatchSemaphore(value: 0)
        Task.detached {
            let service = SSHCollectorService()
            do {
                let snap = try await service.fetchClusterSnapshot(hostAlias: host, useControlMaster: true)
                let pipes = PipelineBuilder.buildPipelines(from: snap.activeJobs)
                print("=== KatanaBar Live Snapshot ===")
                print("User: \(snap.username) (\(snap.primaryGroup)) | OpenPBS \(snap.pbsVersion)")
                print("Running tasks: \(snap.runningTaskCount) | Queued tasks: \(snap.queuedTaskCount) | Held jobs: \(snap.heldJobCount)")
                if let eta = snap.earliestEstimatedStart {
                    print("Earliest Estimated Start: \(TimeFormatting.formatClock(eta)) (\(TimeFormatting.formatCountdown(to: eta, from: snap.fetchedAt)))")
                }
                if let h200 = snap.h200Summary {
                    print("H200 Free: <=2h pool \(h200.free2h)/\(h200.total2h) | 12h public pool \(h200.free12h)/\(h200.total12h)")
                }
                print("Pipelines (\(pipes.count)):")
                for p in pipes {
                    let chainDesc = p.nodes.map { "\($0.job.jobName)[\($0.job.effectiveState)]" }.joined(separator: " -> ")
                    print("  • \(p.title): \(chainDesc)")
                }
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            sema.signal()
        }
        sema.wait()
        Foundation.exit(0)
    }
}
