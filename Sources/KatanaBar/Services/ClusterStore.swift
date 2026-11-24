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
    static let shared = ClusterStore(settings: AppSettings.shared)

    @Published private(set) var snapshot: ClusterSnapshot?
    @Published private(set) var pipelines: [JobPipeline] = []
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
    private var settingsCancellable: AnyCancellable?
    private var previousJobStates: [String: String] = [:]
    private var hasSeededPreviousStates = false

    init(settings: AppSettings) {
        self.settings = settings
        loadCachedSnapshot()
        NotificationService.shared.requestPermissionIfNeeded()

        settingsCancellable = settings.$refreshIntervalSeconds
            .removeDuplicates()
            .sink { [weak self] newInterval in
                self?.restartTimer(intervalSeconds: newInterval)
            }

        restartTimer(intervalSeconds: settings.refreshIntervalSeconds)
        Task {
            await refreshNow()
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
        guard intervalSeconds > 0 else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled else { break }
                await self?.refreshNow()
            }
        }
    }

    func refreshNow() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        let prevOnline = connectionState.isOnline
        if prevOnline {
            connectionState = .refreshing
        }

        do {
            let fresh = try await collector.fetchClusterSnapshot(
                hostAlias: settings.sshHostAlias,
                useControlMaster: settings.useSSHControlMaster
            )
            handleStateTransitions(newSnapshot: fresh)
            self.snapshot = fresh
            self.pipelines = PipelineBuilder.buildPipelines(from: fresh.activeJobs)
            self.connectionState = .online
            self.lastError = nil
            saveCachedSnapshot(fresh)

            if selectedLogPath == nil, let firstLog = fresh.recentLogs.first {
                selectedLogPath = firstLog.path
            }
        } catch {
            let msg = error.localizedDescription
            self.lastError = msg
            self.connectionState = .offline(reason: msg)
        }

        isRefreshing = false
    }

    func loadLogTail(for path: String) async {
        selectedLogPath = path
        isLoadingLog = true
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
        isLoadingLog = false
    }

    func findBestLogForJob(_ job: PBSJobItem) -> LogFileEntry? {
        guard let snap = snapshot else { return nil }
        // Match by jobName prefix first (e.g. train_s1_p1 -> train_s1_p1_idx0.live.log)
        if let exact = snap.recentLogs.first(where: { $0.name.contains(job.jobName) }) {
            return exact
        }
        if let byId = snap.recentLogs.first(where: { $0.name.contains(job.shortNumericId) }) {
            return byId
        }
        if let wd = job.workdir, let sameDir = snap.recentLogs.first(where: { $0.path.hasPrefix(wd) }) {
            return sameDir
        }
        return snap.recentLogs.first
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

    private var cacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("KatanaBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("latest_snapshot.json")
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
    }
}
