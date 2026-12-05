import AppKit
import Combine
import Foundation
import SwiftUI

enum ConnectionState: Equatable, Sendable {
    case idle
    case refreshing
    case online
    case offline(reason: String)

    var isOnline: Bool {
        switch self {
        case .online, .refreshing:
            return true
        case .idle, .offline:
            return false
        }
    }
}

@MainActor
final class ClusterStore: ObservableObject {
    nonisolated static let externalRefreshNotificationName = Notification.Name("au.edu.unsw.katanabar.refresh")
    static let shared = ClusterStore(settings: AppSettings.shared)

    @Published private(set) var snapshot: ClusterSnapshot?
    @Published private(set) var pipelines: [JobPipeline] = []
    @Published private(set) var fairshareSummary: FairshareSummary?
    @Published private(set) var connectionState: ConnectionState = .idle
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var lastError: String?

    // Log tail viewer state
    @Published var selectedLogPath: String?
    @Published private(set) var logContent: String = ""
    @Published private(set) var isLoadingLog: Bool = false

    let settings: AppSettings
    private let collector = SSHCollectorService()
    private var timerTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var previousJobStates: [String: String] = [:]
    private var hasSeededPreviousStates = false
    private var fairshareLedger: [FairshareLedgerEntry] = []
    private var requestGeneration: UInt64 = 0
    private var isSystemSleeping = false
    private var authCircuitTripped = false

    init(settings: AppSettings) {
        self.settings = settings
        loadFairshareLedger()
        loadCachedSnapshot()
        NotificationService.shared.requestPermissionIfNeeded()

        settings.$refreshIntervalSeconds
            .removeDuplicates()
            .sink { [weak self] newInterval in
                self?.restartTimer(intervalSeconds: newInterval)
            }
            .store(in: &cancellables)

        settings.$sshHostAlias
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.authCircuitTripped = false
                Task { await self.refreshNow(manual: true) }
            }
            .store(in: &cancellables)

        setupSleepWakeObservers()
        restartTimer(intervalSeconds: settings.refreshIntervalSeconds)
        Task {
            await refreshNow()
        }
    }

    private func setupSleepWakeObservers() {
        let wsnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSystemSleeping = true
                    self.timerTask?.cancel()
                    self.refreshTask?.cancel()
                    SSHProcessRunner.resetControlMaster(hostAlias: self.settings.sshHostAlias, socketPrefix: "katanabar-cm")
                }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSystemSleeping = false
                    self.restartTimer(intervalSeconds: self.settings.refreshIntervalSeconds)
                    Task {
                        try? await Task.sleep(for: .seconds(2.5))
                        guard !self.isSystemSleeping else { return }
                        await self.refreshNow()
                    }
                }
            }
        )
        DistributedNotificationCenter.default().addObserver(
            forName: Self.externalRefreshNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isSystemSleeping else { return }
                Task { await self.refreshNow(manual: true) }
            }
        }
    }

    // MARK: - Menu Bar Label

    var menuBarSymbolName: String {
        if case .offline = connectionState {
            return "bolt.horizontal.circle"
        }
        guard let snap = snapshot else {
            return "server.rack"
        }
        if snap.runningTaskCount > 0 {
            return "bolt.fill"
        }
        if snap.queuedTaskCount > 0 {
            return "clock.badge"
        }
        return "server.rack"
    }

    var menuBarTitle: String {
        if case .offline = connectionState, snapshot == nil {
            return String(localized: "Katana 离线")
        }
        guard let snap = snapshot else {
            return "Katana..."
        }
        let r = snap.runningTaskCount
        let q = snap.queuedTaskCount
        let h = snap.heldJobCount

        let offlinePrefix: String
        if case .offline = connectionState {
            offlinePrefix = String(localized: "离线 · ")
        } else {
            offlinePrefix = ""
        }

        if r == 0 && q == 0 && h == 0 {
            if settings.menuBarStyle == .includeH200, let h200 = snap.h200Summary {
                return offlinePrefix + String(localized: "空闲 · H200:\(h200.free2h)")
            }
            return offlinePrefix + String(localized: "menubar.idle", defaultValue: "空闲")
        }

        var parts: [String] = []
        if r > 0 { parts.append("\(r)R") }
        if q > 0 { parts.append("\(q)Q") }
        if h > 0 && r == 0 { parts.append("\(h)H") }
        let base = parts.joined(separator: " ")

        switch settings.menuBarStyle {
        case .countsOnly:
            return offlinePrefix + base
        case .compactWithETA:
            if r == 0, let eta = snap.earliestEstimatedStart {
                return "\(offlinePrefix)\(base) · ~\(TimeFormatting.formatShortClock(eta))"
            }
            return offlinePrefix + base
        case .includeH200:
            if let h200 = snap.h200Summary {
                return "\(offlinePrefix)\(base) · H200:\(h200.free2h)"
            }
            return offlinePrefix + base
        }
    }

    // MARK: - Polling & Refresh

    func restartTimer(intervalSeconds: Int) {
        timerTask?.cancel()
        guard intervalSeconds > 0, !isSystemSleeping, !authCircuitTripped else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled else { break }
                await self?.refreshNow()
            }
        }
    }

    func refreshNow(manual: Bool = false) async {
        if manual {
            authCircuitTripped = false
            refreshTask?.cancel()
            if timerTask == nil && settings.refreshIntervalSeconds > 0 {
                restartTimer(intervalSeconds: settings.refreshIntervalSeconds)
            }
        } else {
            guard !isRefreshing, !isSystemSleeping, !authCircuitTripped else { return }
        }

        requestGeneration &+= 1
        let myGen = requestGeneration
        isRefreshing = true
        if connectionState.isOnline {
            connectionState = .refreshing
        }

        let hostAlias = settings.sshHostAlias
        let useCM = settings.useSSHControlMaster
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if myGen == self.requestGeneration {
                    self.isRefreshing = false
                    if case .refreshing = self.connectionState {
                        self.connectionState = self.snapshot != nil ? .online : .idle
                    }
                }
            }

            do {
                let fresh = try await self.collector.fetchClusterSnapshot(
                    hostAlias: hostAlias,
                    useControlMaster: useCM
                )
                guard myGen == self.requestGeneration else { return }
                self.handleStateTransitions(newSnapshot: fresh)
                self.upsertFairshareLedger(from: fresh)
                self.snapshot = fresh
                self.pipelines = PipelineBuilder.buildPipelines(from: fresh.activeJobs)
                self.fairshareSummary = FairshareSummary.compute(snapshot: fresh, ledger: self.fairshareLedger)
                self.connectionState = .online
                self.lastError = nil
                self.saveCachedSnapshot(fresh)

                if let sel = self.selectedLogPath, fresh.recentLogs.contains(where: { $0.path == sel }) {
                    // keep valid selection
                } else {
                    self.selectedLogPath = fresh.recentLogs.first?.path
                }
            } catch is CancellationError {
                return
            } catch {
                guard myGen == self.requestGeneration else { return }
                if let ce = error as? CollectorError, ce.isAuthenticationFailure {
                    self.authCircuitTripped = true
                    self.timerTask?.cancel()
                }
                let msg = error.localizedDescription
                self.lastError = msg
                self.connectionState = .offline(reason: msg)
            }
        }
        refreshTask = task
        await task.value
    }

    func loadLogTail(for path: String) async {
        selectedLogPath = path
        isLoadingLog = true
        defer { isLoadingLog = false }
        do {
            let content = try await collector.fetchLogTail(
                hostAlias: settings.sshHostAlias,
                useControlMaster: settings.useSSHControlMaster,
                remotePath: path,
                lineCount: 90
            )
            // The remote script prints a fixed Chinese marker for a missing file; localize it here.
            let missingMarker = "[日志文件尚未生成或不存在]"
            self.logContent = content.replacingOccurrences(
                of: missingMarker,
                with: String(localized: "[日志文件尚未生成或不存在]")
            )
        } catch {
            self.logContent = String(localized: "读取日志失败：\(error.localizedDescription)")
        }
    }

    func findBestLogForJob(_ job: PBSJobItem) -> LogFileEntry? {
        guard let snap = snapshot else { return nil }
        let jName = job.jobName
        let numId = job.shortNumericId

        // 1. Exact boundary match on jobName (prevents train_p1 from matching train_p10)
        if let exact = snap.recentLogs.first(where: { entry in
            entry.name == jName
                || entry.name.hasPrefix("\(jName)_")
                || entry.name.hasPrefix("\(jName).")
        }) {
            return exact
        }
        // 2. Match by numeric PBS Job ID (.o9907998 / .e9907998 / _9907998)
        if !numId.isEmpty, let byId = snap.recentLogs.first(where: { entry in
            entry.name.contains(".o\(numId)")
                || entry.name.contains(".e\(numId)")
                || entry.name.contains("_\(numId)")
        }) {
            return byId
        }
        // Do not link unstarted Q/H jobs or unrelated finished jobs to another project's log
        return nil
    }

    // MARK: - Notifications on Job Transitions

    private func handleStateTransitions(newSnapshot: ClusterSnapshot) {
        var currentStates: [String: String] = [:]
        for job in newSnapshot.activeJobs {
            currentStates[job.id] = job.effectiveState
        }

        if hasSeededPreviousStates && settings.notificationsEnabled {
            // Detect Q/H -> R
            for job in newSnapshot.activeJobs {
                let old = previousJobStates[job.id]
                if (old == "Q" || old == "H"), job.effectiveState == "R" {
                    let nodeInfo = job.execNode.map { String(localized: "（节点 \($0)）") } ?? ""
                    NotificationService.shared.send(
                        title: String(localized: "Katana 任务已启动"),
                        body: String(localized: "\(job.jobName) [\(job.displayIdBadge)] 已上卡运行\(nodeInfo)")
                    )
                }
            }
            // Detect active -> finished
            let finishedMap = Dictionary(uniqueKeysWithValues: newSnapshot.recentFinishedJobs.map { ($0.id, $0) })
            for (oldId, oldState) in previousJobStates where (oldState == "R" || oldState == "Q") && currentStates[oldId] == nil {
                if let fin = finishedMap[oldId] {
                    if fin.exitStatus == 75 {
                        NotificationService.shared.send(
                            title: String(localized: "Katana 切片换棒完成"),
                            body: String(localized: "\(fin.jobName) 已安全存档退出 (Exit 75)，自动交棒下一轮")
                        )
                    } else if let code = fin.exitStatus, code != 0 {
                        NotificationService.shared.send(
                            title: String(localized: "Katana 任务异常退出"),
                            body: String(localized: "\(fin.jobName) [\(fin.displayIdBadge)] 退出码 \(code)")
                        )
                    } else {
                        NotificationService.shared.send(
                            title: String(localized: "Katana 任务已完成"),
                            body: String(localized: "\(fin.jobName) [\(fin.displayIdBadge)] 运行结束")
                        )
                    }
                }
            }
        }

        previousJobStates = currentStates
        hasSeededPreviousStates = true
    }

    // MARK: - Disk Cache (Offline Resilience)

    private var appSupportDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("KatanaBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var cacheFileURL: URL {
        appSupportDirectoryURL.appendingPathComponent("latest_snapshot.json")
    }

    private var ledgerFileURL: URL {
        appSupportDirectoryURL.appendingPathComponent("fs_usage_ledger.json")
    }

    private func saveCachedSnapshot(_ snap: ClusterSnapshot) {
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: cacheFileURL, options: .atomic)
        }
    }

    private func loadCachedSnapshot() {
        guard let data = try? Data(contentsOf: cacheFileURL),
              let cached = try? JSONDecoder().decode(ClusterSnapshot.self, from: data) else {
            return
        }
        self.snapshot = cached
        self.pipelines = PipelineBuilder.buildPipelines(from: cached.activeJobs)
        self.fairshareSummary = FairshareSummary.compute(snapshot: cached, ledger: self.fairshareLedger)
    }

    private func loadFairshareLedger() {
        guard let data = try? Data(contentsOf: ledgerFileURL),
              let decoded = try? JSONDecoder().decode([FairshareLedgerEntry].self, from: data) else {
            return
        }
        self.fairshareLedger = decoded
    }

    private func upsertFairshareLedger(from snap: ClusterSnapshot) {
        let refEpoch = snap.fetchedAt.timeIntervalSince1970
        let cutoff = refEpoch - FairshareSummary.windowSeconds
        var map: [String: FairshareLedgerEntry] = [:]

        for entry in fairshareLedger where entry.finishedEpoch >= cutoff {
            map[entry.id] = entry
        }

        for fin in snap.recentFinishedJobs {
            let finEpoch = fin.finishedTimeEpoch ?? refEpoch
            guard finEpoch >= cutoff else { continue }
            let usage = fin.liveFsUsage(referenceDate: snap.fetchedAt)
            let key = "\(snap.username):\(fin.id)"
            let updatedUsage = max(map[key]?.fsUsage ?? 0, usage)
            map[key] = FairshareLedgerEntry(
                username: snap.username,
                jobId: fin.id,
                jobName: fin.jobName,
                finishedEpoch: finEpoch,
                fsUsage: updatedUsage,
                ncpus: fin.ncpus,
                ngpus: fin.ngpus,
                totalTasks: fin.totalArrayTaskCount
            )
        }

        let sorted = map.values.sorted { $0.finishedEpoch > $1.finishedEpoch }
        if sorted != fairshareLedger {
            fairshareLedger = sorted
            if let data = try? JSONEncoder().encode(sorted) {
                try? data.write(to: ledgerFileURL, options: .atomic)
            }
        }
    }
}
