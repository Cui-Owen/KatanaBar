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
    @StateObject private var winStore: WinGPUStore

    init() {
        let args = Set(CommandLine.arguments.dropFirst())
        if args.contains("--refresh") {
            Self.triggerMenuBarRefreshAndExit()
        }
        if args.contains("--advisor") || args.contains("--advisor-json") || args.contains("--status") {
            Self.runAdvisorAndExit(
                asJSON: args.contains("--advisor-json") || args.contains("--json"),
                forceLive: args.contains("--live") || args.contains("--status")
            )
        }
        let appSettings = AppSettings.shared
        _settings = StateObject(wrappedValue: appSettings)
        _store = StateObject(wrappedValue: ClusterStore.shared)
        _winStore = StateObject(wrappedValue: WinGPUStore.shared)
    }

    var body: some Scene {
        MenuBarExtra {
            MainPopoverView(store: store, winStore: winStore, settings: settings)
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

    // MARK: - CLI Modes for Skill & Terminal Integration

    private static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("KatanaBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func triggerMenuBarRefreshAndExit() -> Never {
        DistributedNotificationCenter.default().postNotificationName(
            ClusterStore.externalRefreshNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("KatanaBar: refresh signal sent.")
        Foundation.exit(0)
    }

    private static func runAdvisorAndExit(asJSON: Bool, forceLive: Bool) -> Never {
        let host = UserDefaults.standard.string(forKey: "sshHostAlias") ?? "katana"
        let supportDir = appSupportDirectory
        let snapURL = supportDir.appendingPathComponent("latest_snapshot.json")
        let ledgerURL = supportDir.appendingPathComponent("fs_usage_ledger.json")
        let winSnapURL = supportDir.appendingPathComponent("latest_wingpu_snapshot.json")

        let sema = DispatchSemaphore(value: 0)
        Task.detached {
            var ledger: [FairshareLedgerEntry] = (try? Data(contentsOf: ledgerURL))
                .flatMap { try? JSONDecoder().decode([FairshareLedgerEntry].self, from: $0) } ?? []

            var snapshot: ClusterSnapshot? = nil
            var sourceLabel = "live-ssh"

            if !forceLive,
               let raw = try? Data(contentsOf: snapURL),
               let cached = try? JSONDecoder().decode(ClusterSnapshot.self, from: raw) {
                let ageSec = Date().timeIntervalSince(cached.fetchedAt)
                if ageSec >= 0 && ageSec <= 90 {
                    snapshot = cached
                    sourceLabel = "local-cache (\(Int(ageSec.rounded()))s old)"
                }
            }

            if snapshot == nil {
                let service = SSHCollectorService()
                do {
                    let fresh = try await service.fetchClusterSnapshot(hostAlias: host, useControlMaster: true)
                    snapshot = fresh
                    sourceLabel = "live-ssh"
                    // Persist fresh snapshot & upsert 14d ledger
                    if let encoded = try? JSONEncoder().encode(fresh) {
                        try? encoded.write(to: snapURL, options: .atomic)
                    }
                    let refEpoch = fresh.fetchedAt.timeIntervalSince1970
                    let cutoff = refEpoch - FairshareSummary.windowSeconds
                    var map: [String: FairshareLedgerEntry] = [:]
                    for entry in ledger where entry.finishedEpoch >= cutoff {
                        map[entry.id] = entry
                    }
                    for fin in fresh.recentFinishedJobs {
                        let finEpoch = fin.finishedTimeEpoch ?? refEpoch
                        guard finEpoch >= cutoff else { continue }
                        let key = "\(fresh.username):\(fin.id)"
                        let updated = max(map[key]?.fsUsage ?? 0, fin.liveFsUsage(referenceDate: fresh.fetchedAt))
                        map[key] = FairshareLedgerEntry(
                            username: fresh.username,
                            jobId: fin.id,
                            jobName: fin.jobName,
                            finishedEpoch: finEpoch,
                            fsUsage: updated,
                            ncpus: fin.ncpus,
                            ngpus: fin.ngpus,
                            totalTasks: fin.totalArrayTaskCount
                        )
                    }
                    let updatedLedger = map.values.sorted { $0.finishedEpoch > $1.finishedEpoch }
                    ledger = updatedLedger
                    if let lData = try? JSONEncoder().encode(updatedLedger) {
                        try? lData.write(to: ledgerURL, options: .atomic)
                    }
                } catch {
                    // Fallback to stale cache if offline so user still sees quotas & ledger
                    if let raw = try? Data(contentsOf: snapURL),
                       let stale = try? JSONDecoder().decode(ClusterSnapshot.self, from: raw) {
                        snapshot = stale
                        let ageMin = Int((Date().timeIntervalSince(stale.fetchedAt) / 60.0).rounded())
                        sourceLabel = "offline-cache (\(ageMin)m old; SSH error: \(error.localizedDescription))"
                    } else {
                        fputs("Katana Advisor Error: \(error.localizedDescription)\n", stderr)
                        sema.signal()
                        return
                    }
                }
            }

            guard let snap = snapshot else {
                sema.signal()
                return
            }

            let fs = FairshareSummary.compute(snapshot: snap, ledger: ledger)
            let pipes = PipelineBuilder.buildPipelines(from: snap.activeJobs)
            let pbsHeader = snap.recommendedPBSSnippet(fairshare: fs)

            let cachedWin: WinGPUSnapshot? = (try? Data(contentsOf: winSnapURL))
                .flatMap { try? JSONDecoder().decode(WinGPUSnapshot.self, from: $0) }

            if asJSON {
                struct PoolBrief: Encodable {
                    var gpuModel: String
                    var free2h: Int
                    var total2h: Int
                    var free12h: Int
                    var total12h: Int
                    var offlineOrResv2h: Int
                    var isLegacyFP16Only: Bool
                }
                struct QuotaBrief: Encodable {
                    var path: String
                    var usedGB: Double
                    var totalGB: Double
                    var freeGB: Double
                    var usedPercent: Int
                }
                struct AdvisorPayload: Encodable {
                    var source: String
                    var fetchedAtEpoch: Int
                    var username: String
                    var primaryGroup: String
                    var occupiedGPUs: Int
                    var runningTasks: Int
                    var queuedTasks: Int
                    var heldTasks: Int
                    var earliestEstimatedStartEpoch: Int?
                    var fairshareLoadTier: String
                    var fairshareDecayedLoad14d: Int
                    var fairshareUsage24h: Int
                    var fairshareBurnRatePerHour: Int
                    var quotas: [QuotaBrief]
                    var gpuPools: [PoolBrief]
                    var queues: [QueueSummary]
                    var recommendedPBSHeader: String
                }
                let payload = AdvisorPayload(
                    source: sourceLabel,
                    fetchedAtEpoch: Int(snap.fetchedAt.timeIntervalSince1970),
                    username: snap.username,
                    primaryGroup: snap.primaryGroup,
                    occupiedGPUs: snap.occupiedGPUCount,
                    runningTasks: snap.runningTaskCount,
                    queuedTasks: snap.queuedTaskCount,
                    heldTasks: snap.heldTaskCount,
                    earliestEstimatedStartEpoch: snap.earliestEstimatedStart.map { Int($0.timeIntervalSince1970) },
                    fairshareLoadTier: fs.loadTier.rawValue,
                    fairshareDecayedLoad14d: fs.decayedLoad14d,
                    fairshareUsage24h: fs.usage24h,
                    fairshareBurnRatePerHour: fs.burnRatePerHour,
                    quotas: snap.quotas.map {
                        QuotaBrief(
                            path: $0.mountPath,
                            usedGB: (10 * $0.usedGB).rounded() / 10,
                            totalGB: (10 * $0.totalGB).rounded() / 10,
                            freeGB: (10 * max($0.totalGB - $0.usedGB, 0)).rounded() / 10,
                            usedPercent: Int(($0.fractionUsed * 100).rounded())
                        )
                    },
                    gpuPools: snap.gpuPoolSummaries.map {
                        PoolBrief(
                            gpuModel: $0.gpuModel,
                            free2h: $0.free2h,
                            total2h: $0.total2h,
                            free12h: $0.free12h,
                            total12h: $0.total12h,
                            offlineOrResv2h: $0.offlineOrResv2h,
                            isLegacyFP16Only: $0.isLegacyFP16Only
                        )
                    },
                    queues: snap.queues,
                    recommendedPBSHeader: pbsHeader
                )
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let out = try? enc.encode(payload), let s = String(data: out, encoding: .utf8) {
                    print(s)
                }
                sema.signal()
                return
            }

            print("=== Katana Submission Advisor [\(sourceLabel)] ===")
            print("Account: \(snap.username) (\(snap.primaryGroup)) | Active GPUs: \(snap.occupiedGPUCount)/16 | Tasks: \(snap.runningTaskCount)R, \(snap.queuedTaskCount)Q, \(snap.heldTaskCount)H")
            print(String(
                format: "Fairshare: 14d Decayed Load = %@ pts [%@] | 24h Usage = %@ pts (%.1fx 4C-GPU-h) | Burn = +%@ pts/h",
                FairshareFormatting.formatPoints(fs.decayedLoad14d),
                fs.loadTier.rawValue.uppercased(),
                FairshareFormatting.formatPoints(fs.usage24h),
                fs.equivalentFourCoreGPUHours24h,
                FairshareFormatting.formatPoints(fs.burnRatePerHour)
            ))

            if !snap.quotas.isEmpty {
                print("Quotas:")
                for q in snap.quotas {
                    let freeGB = max(q.totalGB - q.usedGB, 0)
                    let pct = Int((q.fractionUsed * 100).rounded())
                    let flag = pct >= 90 ? "CRITICAL" : (pct >= 78 ? "WARN" : "OK")
                    print(String(format: "  • %@: %.1f / %.1f GB (%d%% used, %.1f GB free) [%@]", q.mountPath, q.usedGB, q.totalGB, pct, freeGB, flag))
                }
            }

            print("Allocatable GPUs (verified >=4 free CPUs & >=31 GiB free RAM per GPU):")
            for pool in snap.gpuPoolSummaries where pool.total2h > 0 || pool.offlineOrResv2h > 0 {
                let tag = pool.isLegacyFP16Only ? " [FP16-only, avoid for LLM]" : ""
                let resvNote = pool.offlineOrResv2h > 0 ? " (\(pool.offlineOrResv2h) resv/offline)" : ""
                let pubStr = pool.total12h > 0 ? "\(pool.free12h)/\(pool.total12h) free" : "—"
                print(String(format: "  • %-6@ : <=2h %2d/%2d free | 12h %@%@%@", (pool.gpuModel as NSString), pool.free2h, pool.total2h, pubStr, resvNote, tag))
            }

            if !snap.queues.isEmpty {
                let qStr = snap.queues.map { "\($0.name): \($0.running)R/\($0.queued)Q" }.joined(separator: " | ")
                print("Queues: \(qStr)")
            }

            if let eta = snap.earliestEstimatedStart {
                print("Earliest Queued Start: \(TimeFormatting.formatClock(eta)) (\(TimeFormatting.formatCountdown(to: eta, from: snap.fetchedAt)))")
            }

            if !pipes.isEmpty {
                print("Active Pipelines (\(pipes.count)):")
                for p in pipes {
                    let chainDesc = p.nodes.map { n -> String in
                        let j = n.job
                        if j.isArray && j.effectiveState == "R" && j.arrayQueuedCount > 0 {
                            return "\(j.jobName)[\(j.arrayRunningCount)R/\(j.arrayQueuedCount)Q]"
                        }
                        return "\(j.jobName)[\(j.effectiveState)]"
                    }.joined(separator: " -> ")
                    print("  • \(p.title): \(chainDesc)")
                }
            }

            if let w = cachedWin, Date().timeIntervalSince(w.fetchedAt) <= 600, let g = w.primaryGPU {
                let wState = (w.activeRunningCount == 0 && w.pendingQueueTasks.isEmpty) ? "IDLE" : "BUSY (\(w.activeRunningCount)R/\(w.pendingQueueTasks.count)Q)"
                print(String(format: "Local GPU (%@): %@ | %@ | VRAM %.1f/%.1f GB", w.hostname, g.shortName, wState, g.vramUsedGB, g.vramTotalGB))
            }

            let hint = snap.schedulingHint
            print("Recommended Strategy:")
            print("  • \(hint.headline) — \(hint.detail)")
            if fs.loadTier == .heavy {
                print("  • Fairshare Load HEAVY: squeeze short probe/eval walltime (e.g. 00:30:00–00:45:00) to jump queue via backfill_depth=50, and enforce ncpus=4.")
            }
            for line in pbsHeader.split(separator: "\n") {
                print("    \(line)")
            }

            sema.signal()
        }
        sema.wait()
        Foundation.exit(0)
    }
}
