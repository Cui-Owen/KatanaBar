import AppKit
import SwiftUI

/// Pages inside the menu bar panel. Detail and settings are pushed in place
/// (like a Control Center module) instead of opening extra windows.
enum PanelRoute: Hashable {
    case home, jobs, gpus, logs, winGPU, settings

    @MainActor
    var title: String {
        switch self {
        case .home: return "Katana"
        case .jobs: return String(localized: "作业")
        case .gpus: return String(localized: "显卡与队列")
        case .logs: return String(localized: "存储与日志")
        case .winGPU: return AppSettings.shared.winGPUHostAlias
        case .settings: return String(localized: "设置")
        }
    }
}

/// The menu bar panel. Follows the system status menus (HIG › Menu bar extras):
/// a glanceable summary on the material, sections split by separators, rows that
/// drill into detail pages, and menu items at the bottom.
struct MainPopoverView: View {
    @ObservedObject var store: ClusterStore
    @ObservedObject var winStore: WinGPUStore
    @ObservedObject var settings: AppSettings

    @State private var route: PanelRoute = .home
    @State private var showWinGPUComposer: Bool = false
    @State private var homeIntrinsicHeight: CGFloat = 360

    private let maxJobRows = 4
    private let subpageHeight: CGFloat = 540

    var body: some View {
        Group {
            if route == .home {
                home
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        if newHeight > 40 {
                            homeIntrinsicHeight = ceil(newHeight)
                        }
                    }
            } else {
                subpage
            }
        }
        .frame(
            width: PanelMetrics.width,
            height: route == .home ? nil : subpageHeight,
            alignment: .top
        )
        .background(
            MenuBarWindowSizeSync(
                targetWidth: PanelMetrics.width,
                targetHeight: route == .home ? homeIntrinsicHeight : subpageHeight
            )
        )
        .tint(.unswYellow)
        .onDisappear {
            FloatingTooltipController.shared.hideImmediately()
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                route = .home
                showWinGPUComposer = false
            }
        }
    }

    private func go(_ next: PanelRoute) {
        FloatingTooltipController.shared.hideImmediately()
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            route = next
            if next != .winGPU {
                showWinGPUComposer = false
            }
        }
    }

    // MARK: - Home

    private var home: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if let err = store.lastError {
                offlineRow(reason: err)
            }

            statsRow

            if let fs = store.fairshareSummary {
                fairshareRow(fs)
            }

            PanelSeparator()
            jobsSection

            if let snap = store.snapshot {
                PanelSeparator()
                gpuSection(snapshot: snap)

                if !snap.quotas.isEmpty {
                    PanelSeparator()
                    storageSection(quotas: snap.quotas)
                }
            }

            if settings.winGPUEnabled {
                PanelSeparator()
                winGPUSection
            }

            PanelSeparator()
            menuItems
        }
        .padding(.horizontal, PanelMetrics.inset)
        .padding(.top, 6)
        .padding(.bottom, 5)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(verbatim: "Katana")
                .font(.system(size: 13, weight: .bold))
            Spacer()
            Text(syncStatus)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            refreshButton
        }
        .padding(.horizontal, PanelMetrics.textInset)
        .frame(height: 26)
    }

    private var refreshButton: some View {
        let spinning = route == .winGPU ? winStore.isRefreshing : store.isRefreshing
        return Button {
            Task {
                async let k: Void = store.refreshNow(manual: true)
                async let w: Void = winStore.refreshNow(manual: true)
                _ = await (k, w)
            }
        } label: {
            Group {
                if spinning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .keyboardShortcut("r")
        .floatingHelp(String(localized: "立即刷新"))
        .accessibilityLabel(String(localized: "立即刷新"))
    }

    private var syncStatus: String {
        guard let snap = store.snapshot else { return String(localized: "连接中…") }
        let clock = TimeFormatting.formatShortClock(snap.fetchedAt)
        switch store.connectionState {
        case .refreshing: return String(localized: "同步中…")
        case .offline: return String(localized: "离线 · \(clock)")
        default: return clock
        }
    }

    private func offlineRow(reason: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(reason)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, PanelMetrics.textInset)
        .frame(height: 20)
        .floatingHelp(reason)
    }

    // MARK: Stats

    private var statsRow: some View {
        let snap = store.snapshot
        let eta = snap?.earliestEstimatedStart
        let h200 = snap?.h200Summary
        let used = snap?.occupiedGPUCount ?? 0
        let queued = snap?.queuedTaskCount ?? 0
        let held = snap?.heldJobCount ?? 0
        let etaHelp: String = {
            if let e = eta, let s = snap {
                return TimeFormatting.formatCountdown(to: e, from: s.fetchedAt)
            }
            if queued > 0 {
                return String(localized: "共 \(queued) 项排队，调度器暂未给出预估时间")
            }
            if held > 0 {
                return String(localized: "无直接排队作业，另有 \(held) 组依赖挂起（解锁后估算）")
            }
            return String(localized: "无排队作业")
        }()

        return HStack(spacing: 0) {
            stat(
                "\(snap?.runningTaskCount ?? 0)", String(localized: "运行"),
                help: String(localized: "占用 \(used) / 16 张 GPU")
            )
            stat(
                "\(queued)", String(localized: "排队"),
                help: String(localized: "另有 \(held) 组依赖挂起 · 单用户上限 2000")
            )
            stat(
                eta.map { TimeFormatting.formatShortClock($0) } ?? "--:--", String(localized: "最早开跑"),
                help: etaHelp
            )
            stat(
                h200.map { "\($0.free2h)" } ?? "–", String(localized: "H200 空闲"),
                help: h200.map { String(localized: "≤2h 池 \($0.free2h)/\($0.total2h) · 12h 池 \($0.free12h)/\($0.total12h)") } ?? ""
            )
        }
        .padding(.horizontal, PanelMetrics.textInset)
        .padding(.vertical, 2)
    }

    private func stat(_ value: String, _ label: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .font(.system(size: 17, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingHelp(help)
        .accessibilityElement(children: .combine)
    }

    private func fairshareRow(_ fs: FairshareSummary) -> some View {
        let dotColor: Color = {
            switch fs.loadTier {
            case .light: return .green
            case .moderate: return .unswYellow
            case .heavy: return .orange
            }
        }()
        let rateLine = fs.burnRatePerHour > 0
            ? String(localized: "当前在跑消耗速率：+\(FairshareFormatting.formatPoints(fs.burnRatePerHour)) 点/小时")
            : String(localized: "当前无运行扣分，公平分随时间恢复中")
        let tooltip = [
            String(localized: "14d 衰减有效负载：\(FairshareFormatting.formatPoints(fs.decayedLoad14d)) 点（半衰期 3.5 天滚动恢复，归档 \(fs.archivedJobCount14d) 组）"),
            String(localized: "近 24h 实扣账单：\(FairshareFormatting.formatPoints(fs.usage24h)) 点（折合 \(String(format: "%.1f", fs.equivalentFourCoreGPUHours24h)) 个 4核卡时）"),
            rateLine,
            String(localized: "计费规则：fs_usage = 运行分钟 × ncpus（与显卡型号无关；服务端不公开 fairshare_factor 原值）"),
        ].joined(separator: "\n")

        return HoverRow(action: { go(.jobs) }) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(String(localized: "公平分 · \(fs.loadTier.label)"))
                    .font(.system(size: 12))
                Spacer(minLength: 8)
                Text(String(localized: "负载 \(FairshareFormatting.formatPoints(fs.decayedLoad14d)) · 24h \(FairshareFormatting.formatPoints(fs.usage24h))"))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(height: 22)
        }
        .floatingHelp(tooltip)
    }

    // MARK: Jobs

    @ViewBuilder
    private var jobsSection: some View {
        PanelSectionHeader(title: "作业") {
            if !store.pipelines.isEmpty {
                Text(verbatim: "\(store.pipelines.count)").monospacedDigit()
            }
        }

        if store.snapshot == nil {
            HoverRow {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取队列…").foregroundStyle(.secondary)
                }
                .font(.system(size: 13))
                .frame(height: 28)
            }
        } else if store.pipelines.isEmpty {
            HoverRow(action: { go(.jobs) }) {
                Text("没有运行或排队的作业")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(height: 24)
            }
        } else {
            ForEach(store.pipelines.prefix(maxJobRows)) { pipeline in
                jobRow(pipeline)
            }
            if store.pipelines.count > maxJobRows {
                MenuItemRow(title: "另外 \(store.pipelines.count - maxJobRows) 组…") {
                    go(.jobs)
                }
            }
        }
    }

    private func jobRow(_ pipeline: JobPipeline) -> some View {
        let job = pipeline.leadJob
        let refDate = store.snapshot?.fetchedAt ?? Date()
        let gpu = job.ngpus > 0 ? "\(job.ngpus)×\(job.gpuModelLabel)" : job.queue
        let (detail, trailing): (String, String) = {
            switch job.effectiveState {
            case "R":
                let remaining = job.walltimeUsedSeconds(referenceDate: refDate).map { max(job.walltimeRequestedSeconds - $0, 0) }
                let pct = job.walltimeProgress(referenceDate: refDate).map { "\(Int(($0 * 100).rounded()))%" } ?? String(localized: "运行中")
                let left = remaining.map { String(localized: "剩余 \(TimeFormatting.formatHMS($0))") }
                let usedFs = job.liveFsUsage(referenceDate: refDate)
                let fsLabel = String(localized: "已耗 \(FairshareFormatting.formatPoints(usedFs)) 分")
                let shardBadge: String? = (job.isArray && job.totalArrayTaskCount > 1)
                    ? (job.arrayQueuedCount > 0
                        ? "\(job.arrayRunningCount)/\(job.totalArrayTaskCount)R(\(job.arrayQueuedCount)Q)"
                        : "\(job.arrayRunningCount)/\(job.totalArrayTaskCount)R")
                    : nil
                return ([shardBadge ?? gpu, left, fsLabel].compactMap { $0 }.joined(separator: " · "), pct)
            case "Q":
                if let eta = job.estimatedStartDate, let snap = store.snapshot {
                    return ("\(gpu) · \(TimeFormatting.formatCountdown(to: eta, from: snap.fetchedAt))", TimeFormatting.formatShortClock(eta))
                }
                return ("\(gpu) · \(String(localized: "调度器计算中"))", String(localized: "排队"))
            case "H":
                let waiting = job.upstreamDependencies.first.map { String(localized: "等待 \($0.targetJobId)") }
                return ([gpu, waiting].compactMap { $0 }.joined(separator: " · "), String(localized: "挂起"))
            default:
                return (gpu, StatusSymbol.label(for: job.effectiveState, exitStatus: job.exitStatus))
            }
        }()
        let rowHelp: String = {
            var lines: [String] = [job.localizedReason ?? job.displayIdBadge]
            switch job.effectiveState {
            case "R":
                lines.append(String(localized: "已耗公平分 \(FairshareFormatting.formatPoints(job.liveFsUsage(referenceDate: refDate))) / 满额 \(FairshareFormatting.formatPoints(job.maxPossibleFsUsage))"))
            case "Q":
                lines.append(String(localized: "已知加分 +\(job.formulaKnownBonus) · 预计满额 \(FairshareFormatting.formatPoints(job.maxPossibleFsUsage)) 分"))
            case "H":
                lines.append(String(localized: "挂起期耗分 0 · 跑满预计 \(FairshareFormatting.formatPoints(job.maxPossibleFsUsage)) 分"))
            default:
                break
            }
            return lines.joined(separator: "\n")
        }()

        return HoverRow(action: { go(.jobs) }) {
            HStack(spacing: 8) {
                StatusBadge(state: job.effectiveState)
                VStack(alignment: .leading, spacing: 0) {
                    Text(pipeline.nodes.count > 1 ? pipeline.title : job.jobName)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(trailing)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        .floatingHelp(rowHelp)
    }

    // MARK: GPUs

    @ViewBuilder
    private func gpuSection(snapshot: ClusterSnapshot) -> some View {
        let hint = snapshot.schedulingHint
        let pools = snapshot.gpuPoolSummaries.filter { $0.total2h > 0 }

        PanelSectionHeader(title: "空闲 GPU") {
            HStack(spacing: 0) {
                Text(verbatim: "≤2h").frame(width: 52, alignment: .trailing)
                Text(verbatim: "12h").frame(width: 52, alignment: .trailing)
            }
        }

        HoverRow(action: { go(.gpus) }) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(pools) { pool in
                    HStack(spacing: 0) {
                        Text(pool.gpuModel)
                            .foregroundStyle(pool.free2h + pool.free12h > 0 ? .primary : .secondary)
                        Spacer()
                        count(pool.free2h, of: pool.total2h)
                        if pool.total12h > 0 {
                            count(pool.free12h, of: pool.total12h)
                        } else {
                            Text(verbatim: "—").foregroundStyle(.tertiary).frame(width: 52, alignment: .trailing)
                        }
                    }
                    .font(.system(size: 13))
                    .frame(height: 20)
                }
                HStack(spacing: 5) {
                    Circle().fill(hint.color).frame(width: 6, height: 6)
                    Text(hint.headline)
                        .lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
                .floatingHelp(hint.detail)
            }
            .padding(.vertical, 3)
        }
    }

    private func count(_ free: Int, of total: Int) -> some View {
        (Text(verbatim: "\(free)").foregroundStyle(free > 0 ? .primary : .secondary)
            + Text(verbatim: "/\(total)").foregroundStyle(.tertiary))
            .monospacedDigit()
            .frame(width: 52, alignment: .trailing)
    }

    // MARK: Storage

    @ViewBuilder
    private func storageSection(quotas: [StorageQuota]) -> some View {
        PanelSectionHeader(title: "存储")
        ForEach(quotas) { q in
            let pct = q.fractionUsed
            let tint: Color = pct >= 0.90 ? .red : (pct >= 0.78 ? .orange : .unswYellow)
            HoverRow(action: { go(.logs) }) {
                HStack(spacing: 10) {
                    Text(q.shortLabel)
                        .font(.system(size: 13))
                    Spacer()
                    ProgressView(value: pct)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                        .tint(tint)
                        .frame(width: 70)
                    Text(verbatim: String(format: "%.0f / %.0f GB", q.usedGB, q.totalGB))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(pct >= 0.78 ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
                        .frame(width: 84, alignment: .trailing)
                }
                .frame(height: 22)
            }
            .floatingHelp(String(localized: "\(q.mountPath) · 已用 \(Int((pct * 100).rounded()))%"))
        }
    }

    // MARK: Local Server (win-gpu)

    @ViewBuilder
    private var winGPUSection: some View {
        PanelSectionHeader(title: LocalizedStringKey(settings.winGPUHostAlias)) {
            Text(winGPUTrailingHeader)
                .monospacedDigit()
        }

        if let snap = winStore.snapshot {
            if case .offline = winStore.connectionState {
                HoverRow(action: { go(.winGPU) }) {
                    HStack {
                        Text("离线快照")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(TimeFormatting.formatShortClock(snap.fetchedAt))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    .font(.system(size: 12))
                    .frame(height: 22)
                }
            } else if snap.activeRunningCount == 0 && snap.pendingQueueTasks.isEmpty {
                HoverRow(action: { go(.winGPU) }) {
                    HStack(spacing: 8) {
                        StatusBadge(state: "F", exitStatus: 0)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(snap.primaryGPU?.shortName ?? settings.winGPUHostAlias)
                                .font(.system(size: 13))
                            Text("空闲 · 点击查看或安排任务")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let g = snap.primaryGPU {
                            Text(String(format: "%.1f/%.0f GB", g.vramUsedGB, g.vramTotalGB))
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                }
            } else {
                let maxHomeWinRows = 2
                let runningRows = snap.runningQueueTasks
                let procRows = snap.unmanagedProcesses
                let pendingRows = snap.pendingQueueTasks
                let totalItems = runningRows.count + procRows.count + pendingRows.count

                let shownRunning = Array(runningRows.prefix(maxHomeWinRows))
                let remAfterRunning = max(maxHomeWinRows - shownRunning.count, 0)
                let shownProcs = Array(procRows.prefix(remAfterRunning))
                let remAfterProcs = max(remAfterRunning - shownProcs.count, 0)
                let shownPending = Array(pendingRows.prefix(remAfterProcs))
                let hiddenCount = max(totalItems - shownRunning.count - shownProcs.count - shownPending.count, 0)

                ForEach(shownRunning) { task in
                    HoverRow(action: { go(.winGPU) }) {
                        HStack(spacing: 8) {
                            StatusBadge(state: "R")
                            VStack(alignment: .leading, spacing: 0) {
                                Text(task.name)
                                    .font(.system(size: 13))
                                    .lineLimit(1)
                                Text([
                                    task.shortWorkdir,
                                    task.elapsedSeconds(at: snap.fetchedAt).map { TimeFormatting.formatHMS($0) }
                                ].compactMap { $0 }.joined(separator: " · "))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text(String(localized: "运行中"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    }
                }

                ForEach(shownProcs) { proc in
                    HoverRow(action: { go(.winGPU) }) {
                        HStack(spacing: 8) {
                            StatusBadge(state: "R")
                            VStack(alignment: .leading, spacing: 0) {
                                Text(proc.name)
                                    .font(.system(size: 13))
                                    .lineLimit(1)
                                Text([proc.workdir, proc.vramLabel].compactMap { $0 }.joined(separator: " · "))
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text("终端")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    }
                }

                ForEach(shownPending) { task in
                    HoverRow(action: { go(.winGPU) }) {
                        HStack(spacing: 8) {
                            StatusBadge(state: task.state)
                            VStack(alignment: .leading, spacing: 0) {
                                Text("#\(task.queuePosition ?? 1) \(task.name)")
                                    .font(.system(size: 13))
                                    .lineLimit(1)
                                Text(task.shortWorkdir)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text(task.state == "H" ? String(localized: "挂起") : String(localized: "排队"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    }
                }

                if hiddenCount > 0 {
                    MenuItemRow(title: "另外 \(hiddenCount) 项排队…") {
                        go(.winGPU)
                    }
                }
            }
        } else {
            HoverRow(action: { go(.winGPU) }) {
                Text(winStore.isRefreshing ? String(localized: "连接中…") : String(localized: "未在局域网内或离线"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(height: 22)
            }
        }
    }

    private var winGPUTrailingHeader: String {
        if case .offline = winStore.connectionState {
            return String(localized: "离线")
        }
        guard let g = winStore.snapshot?.primaryGPU else { return "" }
        if g.utilizationPercent > 0 || (winStore.snapshot?.activeRunningCount ?? 0) > 0 {
            return String(format: "SM %d%% · %.1f/%.0fG", g.utilizationPercent, g.vramUsedGB, g.vramTotalGB)
        }
        return "\(g.temperatureC)°C"
    }

    // MARK: Menu Items

    @ViewBuilder
    private var menuItems: some View {
        MenuItemRow(title: "日志…", shortcut: "l") { go(.logs) }
        MenuItemRow(title: "Katana OnDemand", trailingSymbol: "arrow.up.right") {
            if let url = URL(string: "https://kod.restech.unsw.edu.au") {
                NSWorkspace.shared.open(url)
            }
        }
        PanelSeparator()
        MenuItemRow(title: "设置…", shortcut: ",") { go(.settings) }
        MenuItemRow(title: "退出 KatanaBar", shortcut: "q") {
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Subpages

    private var subpage: some View {
        VStack(spacing: 0) {
            SubpageHeader(title: route.title, onBack: { go(.home) }) {
                HStack(spacing: 4) {
                    if route == .winGPU {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showWinGPUComposer.toggle()
                            }
                        } label: {
                            Image(systemName: showWinGPUComposer ? "minus" : "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .floatingHelp(String(localized: "安排新任务"))
                    }
                    if route != .settings { refreshButton }
                }
            }
            .padding(.horizontal, PanelMetrics.inset)
            .padding(.top, 6)

            Divider()
                .padding(.top, 4)

            Group {
                switch route {
                case .jobs:
                    JobsPipelineTabView(store: store) { logEntry in
                        go(.logs)
                        Task { await store.loadLogTail(for: logEntry.path) }
                    }
                case .gpus:
                    GPUPoolsTabView(snapshot: store.snapshot, fairshare: store.fairshareSummary)
                case .logs:
                    StorageAndLogsTabView(store: store, refreshIntervalSeconds: settings.refreshIntervalSeconds)
                case .winGPU:
                    WinGPUPanelView(winStore: winStore, showComposer: $showWinGPUComposer)
                case .settings:
                    SettingsPanelView(settings: settings, winStore: winStore)
                case .home:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(height: subpageHeight)
    }
}
