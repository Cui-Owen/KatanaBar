import AppKit
import SwiftUI

/// Pages inside the menu bar panel. Detail and settings are pushed in place
/// (like a Control Center module) instead of opening extra windows.
enum PanelRoute: Hashable {
    case home, jobs, gpus, logs, settings

    var title: String {
        switch self {
        case .home: return "Katana"
        case .jobs: return String(localized: "作业")
        case .gpus: return String(localized: "显卡与队列")
        case .logs: return String(localized: "存储与日志")
        case .settings: return String(localized: "设置")
        }
    }
}

/// The menu bar panel. Follows the system status menus (HIG › Menu bar extras):
/// a glanceable summary on the material, sections split by separators, rows that
/// drill into detail pages, and menu items at the bottom.
struct MainPopoverView: View {
    @ObservedObject var store: ClusterStore
    @ObservedObject var settings: AppSettings

    @State private var route: PanelRoute = .home

    private let maxJobRows = 4
    private let subpageHeight: CGFloat = 540

    var body: some View {
        ZStack(alignment: .top) {
            if route == .home {
                home
                    .transition(.move(edge: .leading).combined(with: .opacity))
            } else {
                subpage
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(width: PanelMetrics.width, alignment: .top)
        .clipped()
        .tint(.unswYellow)
        .onDisappear { route = .home }
    }

    private func go(_ next: PanelRoute) {
        withAnimation(.snappy(duration: 0.25)) { route = next }
    }

    // MARK: - Home

    private var home: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if let err = store.lastError {
                offlineRow(reason: err)
            }

            statsRow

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
        Button {
            Task { await store.refreshNow() }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .semibold))
                .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
                .animation(
                    store.isRefreshing ? .linear(duration: 0.85).repeatForever(autoreverses: false) : .default,
                    value: store.isRefreshing
                )
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .keyboardShortcut("r")
        .disabled(store.isRefreshing)
        .help(String(localized: "立即刷新"))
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
        .help(reason)
    }

    // MARK: Stats

    private var statsRow: some View {
        let snap = store.snapshot
        let eta = snap?.earliestEstimatedStart
        let h200 = snap?.h200Summary
        let used = snap?.occupiedGPUCount ?? 0
        let held = snap?.heldJobCount ?? 0

        return HStack(spacing: 0) {
            stat(
                "\(snap?.runningTaskCount ?? 0)", String(localized: "运行"),
                help: String(localized: "占用 \(used) / 16 张 GPU")
            )
            stat(
                "\(snap?.queuedTaskCount ?? 0)", String(localized: "排队"),
                help: String(localized: "另有 \(held) 组依赖挂起 · 单用户上限 2000")
            )
            stat(
                eta.map { TimeFormatting.formatShortClock($0) } ?? "--:--", String(localized: "最早开跑"),
                help: eta.flatMap { e in snap.map { TimeFormatting.formatCountdown(to: e, from: $0.fetchedAt) } }
                    ?? String(localized: "无排队作业")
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
        .help(help)
        .accessibilityElement(children: .combine)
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
        let gpu = job.ngpus > 0 ? "\(job.ngpus)×\(job.gpuModelLabel)" : job.queue
        let (detail, trailing): (String, String) = {
            switch job.effectiveState {
            case "R":
                let remaining = job.walltimeUsedSeconds.map { max(job.walltimeRequestedSeconds - $0, 0) }
                let pct = job.walltimeProgress.map { "\(Int(($0 * 100).rounded()))%" } ?? String(localized: "运行中")
                let left = remaining.map { String(localized: "剩余 \(TimeFormatting.formatHMS($0))") }
                return ([gpu, left].compactMap { $0 }.joined(separator: " · "), pct)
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
        .help(job.localizedReason ?? job.displayIdBadge)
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
                .help(hint.detail)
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
            .help(String(localized: "\(q.mountPath) · 已用 \(Int((pct * 100).rounded()))%"))
        }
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
                if route != .settings { refreshButton }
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
                    GPUPoolsTabView(snapshot: store.snapshot)
                case .logs:
                    StorageAndLogsTabView(store: store, refreshIntervalSeconds: settings.refreshIntervalSeconds)
                case .settings:
                    SettingsPanelView(settings: settings)
                case .home:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(height: subpageHeight)
    }
}
