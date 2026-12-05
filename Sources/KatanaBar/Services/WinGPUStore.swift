import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class WinGPUStore: ObservableObject {
    static let shared = WinGPUStore(settings: AppSettings.shared)

    @Published private(set) var snapshot: WinGPUSnapshot?
    @Published private(set) var connectionState: ConnectionState = .idle
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var isMutatingQueue: Bool = false
    @Published private(set) var actionError: String?

    @Published var selectedLogTaskId: Int?
    @Published private(set) var logContent: String = ""
    @Published private(set) var isLoadingLog: Bool = false

    let settings: AppSettings
    private let service = WinGPUService()
    private var timerTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var previousTaskStates: [Int: String] = [:]
    private var hasSeededStates = false
    private var requestGeneration: UInt64 = 0
    private var isSystemSleeping = false
    private var authCircuitTripped = false

    init(settings: AppSettings) {
        self.settings = settings
        loadCachedSnapshot()

        Publishers.CombineLatest(
            settings.$refreshIntervalSeconds.removeDuplicates(),
            settings.$winGPUEnabled.removeDuplicates()
        )
        .sink { [weak self] interval, enabled in
            guard let self else { return }
            self.restartTimer(intervalSeconds: interval, enabled: enabled)
            if enabled && self.snapshot == nil {
                Task { await self.refreshNow() }
            }
        }
        .store(in: &cancellables)

        settings.$winGPUHostAlias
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
        restartTimer(intervalSeconds: settings.refreshIntervalSeconds, enabled: settings.winGPUEnabled)
        if settings.winGPUEnabled {
            Task { await refreshNow() }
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
                    SSHProcessRunner.resetControlMaster(hostAlias: self.settings.winGPUHostAlias, socketPrefix: "katanabar-wg")
                }
            }
        )
        workspaceObservers.append(
            wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSystemSleeping = false
                    self.restartTimer(intervalSeconds: self.settings.refreshIntervalSeconds, enabled: self.settings.winGPUEnabled)
                    if self.settings.winGPUEnabled {
                        Task {
                            try? await Task.sleep(for: .seconds(2.5))
                            guard !self.isSystemSleeping else { return }
                            await self.refreshNow()
                        }
                    }
                }
            }
        )
    }

    func restartTimer(intervalSeconds: Int, enabled: Bool) {
        timerTask?.cancel()
        guard enabled, intervalSeconds > 0, !isSystemSleeping, !authCircuitTripped else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled else { break }
                await self?.refreshNow()
            }
        }
    }

    func refreshNow(manual: Bool = false, force: Bool = false) async {
        guard settings.winGPUEnabled else { return }
        if manual {
            authCircuitTripped = false
            refreshTask?.cancel()
            if timerTask == nil && settings.refreshIntervalSeconds > 0 {
                restartTimer(intervalSeconds: settings.refreshIntervalSeconds, enabled: settings.winGPUEnabled)
            }
        } else if force {
            refreshTask?.cancel()
        } else {
            guard !isRefreshing, !isSystemSleeping, !authCircuitTripped else { return }
        }

        requestGeneration &+= 1
        let myGen = requestGeneration
        isRefreshing = true
        if connectionState.isOnline {
            connectionState = .refreshing
        }

        let hostAlias = settings.winGPUHostAlias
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
                let fresh = try await self.service.fetchSnapshot(
                    hostAlias: hostAlias,
                    useControlMaster: useCM
                )
                guard myGen == self.requestGeneration else { return }
                self.handleTransitions(newSnapshot: fresh)
                self.snapshot = fresh
                self.connectionState = .online
                if manual { self.actionError = nil }
                self.saveCachedSnapshot(fresh)
            } catch is CancellationError {
                return
            } catch {
                guard myGen == self.requestGeneration else { return }
                if let ce = error as? CollectorError, ce.isAuthenticationFailure {
                    self.authCircuitTripped = true
                    self.timerTask?.cancel()
                }
                self.connectionState = .offline(reason: error.localizedDescription)
            }
        }
        refreshTask = task
        await task.value
    }

    // MARK: - Queue Ordering & Mutations

    func moveTask(id: Int, direction: String) async {
        await runMutation {
            try await self.service.performQueueAction(
                hostAlias: self.settings.winGPUHostAlias,
                useControlMaster: self.settings.useSSHControlMaster,
                wgqArguments: ["move", "\(id)", direction]
            )
        }
    }

    func toggleHold(task: WinGPUTask) async {
        let cmd = task.state == "H" ? "resume" : "hold"
        await runMutation {
            try await self.service.performQueueAction(
                hostAlias: self.settings.winGPUHostAlias,
                useControlMaster: self.settings.useSSHControlMaster,
                wgqArguments: [cmd, "\(task.id)"]
            )
        }
    }

    func cancelTask(id: Int) async {
        await runMutation {
            try await self.service.performQueueAction(
                hostAlias: self.settings.winGPUHostAlias,
                useControlMaster: self.settings.useSSHControlMaster,
                wgqArguments: ["cancel", "\(id)"]
            )
        }
    }

    func clearFinished() async {
        await runMutation {
            try await self.service.performQueueAction(
                hostAlias: self.settings.winGPUHostAlias,
                useControlMaster: self.settings.useSSHControlMaster,
                wgqArguments: ["clear"]
            )
        }
    }

    func enqueue(name: String, workdir: String, command: String, atTop: Bool, hold: Bool) async -> Bool {
        var ok = false
        await runMutation {
            try await self.service.enqueueTask(
                hostAlias: self.settings.winGPUHostAlias,
                useControlMaster: self.settings.useSSHControlMaster,
                name: name,
                workdir: workdir,
                command: command,
                atTop: atTop,
                hold: hold
            )
            ok = true
        }
        return ok
    }

    func installPlugin() async {
        await runMutation {
            try await self.service.installBundledPlugin(
                hostAlias: self.settings.winGPUHostAlias,
                useControlMaster: self.settings.useSSHControlMaster
            )
        }
    }

    func loadLog(for task: WinGPUTask) async {
        selectedLogTaskId = task.id
        isLoadingLog = true
        defer { isLoadingLog = false }
        do {
            let text = try await service.fetchLogTail(
                hostAlias: settings.winGPUHostAlias,
                useControlMaster: settings.useSSHControlMaster,
                remotePath: task.logPath,
                lineCount: 90
            )
            self.logContent = text
        } catch {
            self.logContent = String(localized: "读取日志失败：\(error.localizedDescription)")
        }
    }

    private func runMutation(_ block: () async throws -> Void) async {
        guard !isMutatingQueue else { return }
        isMutatingQueue = true
        defer { isMutatingQueue = false }
        // Cancel and invalidate any older in-flight background poll so it cannot overwrite post-mutation state
        refreshTask?.cancel()
        requestGeneration &+= 1
        actionError = nil
        do {
            try await block()
            await refreshNow(force: true)
        } catch {
            actionError = error.localizedDescription
        }
    }

    // MARK: - Notifications

    private func handleTransitions(newSnapshot: WinGPUSnapshot) {
        var current: [Int: String] = [:]
        for t in newSnapshot.queueTasks {
            current[t.id] = t.state
        }
        if hasSeededStates && settings.notificationsEnabled {
            let alias = settings.winGPUHostAlias
            for t in newSnapshot.queueTasks {
                let prev = previousTaskStates[t.id]
                if (prev == "Q" || prev == "H") && t.state == "R" {
                    NotificationService.shared.send(
                        title: String(localized: "\(alias) 任务已启动"),
                        body: "\(t.name) (#\(t.id))"
                    )
                } else if prev == "R" && t.state == "F" {
                    if let code = t.exitStatus, code != 0 {
                        NotificationService.shared.send(
                            title: String(localized: "\(alias) 任务异常退出"),
                            body: String(localized: "\(t.name) (#\(t.id)) 退出码 \(code)")
                        )
                    } else {
                        NotificationService.shared.send(
                            title: String(localized: "\(alias) 任务已完成"),
                            body: "\(t.name) (#\(t.id))"
                        )
                    }
                }
            }
        }
        previousTaskStates = current
        hasSeededStates = true
    }

    // MARK: - Cache

    private var cacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("KatanaBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("latest_wingpu_snapshot.json")
    }

    private func saveCachedSnapshot(_ snap: WinGPUSnapshot) {
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: cacheFileURL, options: .atomic)
        }
    }

    private func loadCachedSnapshot() {
        guard let data = try? Data(contentsOf: cacheFileURL),
              let cached = try? JSONDecoder().decode(WinGPUSnapshot.self, from: data) else {
            return
        }
        self.snapshot = cached
    }
}
