import SwiftUI

struct JobsPipelineTabView: View {
    @ObservedObject var store: ClusterStore
    let onJumpToLog: (LogFileEntry) -> Void

    @State private var expandedPipelineIds: Set<String> = []
    @State private var didSeedExpansion = false
    @State private var selectedNodeIdByPipeline: [String: String] = [:]
    @State private var expandedSubjobsIds: Set<String> = []
    @State private var expandedFinishedIds: Set<String> = []
    @State private var showAllFinished: Bool = false

    private let collapsedFinishedLimit = 8

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let snap = store.snapshot {
                    if let fs = store.fairshareSummary {
                        fairshareCard(fs: fs)
                            .padding(.bottom, Metrics.sectionGap)
                    }

                    SectionHeader(title: "活跃", trailing: store.pipelines.isEmpty ? nil : "\(store.pipelines.count)")

                    if store.pipelines.isEmpty {
                        emptyState(snapshot: snap)
                    } else {
                        InsetGroup {
                            ForEach(Array(store.pipelines.enumerated()), id: \.element.id) { idx, pipeline in
                                if idx > 0 { Divider() }
                                pipelineRow(pipeline: pipeline, snapshot: snap)
                            }
                        }
                    }

                    if !snap.recentFinishedJobs.isEmpty {
                        let sumFinished = snap.recentFinishedJobs.reduce(0) {
                            $0 + $1.liveFsUsage(referenceDate: snap.fetchedAt)
                        }
                        SectionHeader(
                            title: "最近结束 (24h)",
                            trailing: String(localized: "\(snap.recentFinishedJobs.count) 组 · 共 \(FairshareFormatting.formatPoints(sumFinished)) 分")
                        )
                        .padding(.top, Metrics.sectionGap)

                        let visibleFinished = showAllFinished
                            ? snap.recentFinishedJobs
                            : Array(snap.recentFinishedJobs.prefix(collapsedFinishedLimit))

                        InsetGroup {
                            ForEach(Array(visibleFinished.enumerated()), id: \.element.id) { idx, job in
                                if idx > 0 { Divider() }
                                finishedRow(job: job, referenceDate: snap.fetchedAt)
                            }
                            if snap.recentFinishedJobs.count > collapsedFinishedLimit {
                                Divider()
                                Button {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        showAllFinished.toggle()
                                    }
                                } label: {
                                    HStack {
                                        Text(
                                            showAllFinished
                                                ? String(localized: "收起较早记录")
                                                : String(localized: "展开全部 \(snap.recentFinishedJobs.count) 组记录")
                                        )
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        Spacer()
                                        Image(systemName: showAllFinished ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .frame(height: Metrics.rowHeight - 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } else {
                    loadingState
                }
            }
            .padding(.horizontal, Metrics.edge)
            .padding(.vertical, 12)
        }
        .onAppear(perform: seedExpansion)
        .onChange(of: store.pipelines.map(\.id)) { _, _ in seedExpansion() }
    }

    private func seedExpansion() {
        guard !didSeedExpansion, let first = store.pipelines.first else { return }
        expandedPipelineIds.insert(first.id)
        didSeedExpansion = true
    }

    // MARK: - Fairshare Overview Card

    private func fairshareCard(fs: FairshareSummary) -> some View {
        let dotColor: Color = {
            switch fs.loadTier {
            case .light: return .green
            case .moderate: return .unswYellow
            case .heavy: return .orange
            }
        }()
        let trailingRate = fs.burnRatePerHour > 0
            ? String(localized: "+\(FairshareFormatting.formatPoints(fs.burnRatePerHour)) 点/h")
            : String(localized: "恢复中")
        let tooltip = [
            String(localized: "14d 衰减有效负载：\(FairshareFormatting.formatPoints(fs.decayedLoad14d)) 点（半衰期 3.5 天滚动恢复，归档 \(fs.archivedJobCount14d) 组）"),
            String(localized: "近 24h 实扣账单：\(FairshareFormatting.formatPoints(fs.usage24h)) 点（折合 \(String(format: "%.1f", fs.equivalentFourCoreGPUHours24h)) 个 4核卡时）"),
            String(localized: "计费规则：fs_usage = 运行分钟 × ncpus（与显卡型号无关；服务端不公开 fairshare_factor 原值）"),
        ].joined(separator: "\n")

        return VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "公平分", trailing: trailingRate)
            InsetGroup {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(FairshareFormatting.formatPoints(fs.decayedLoad14d))
                            .font(.system(size: 14, weight: .semibold))
                            .monospacedDigit()
                        HStack(spacing: 4) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 5.5, height: 5.5)
                            Text(String(localized: "衰减负载 · \(fs.loadTier.label)"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(FairshareFormatting.formatPoints(fs.usage24h))
                            .font(.system(size: 14, weight: .semibold))
                            .monospacedDigit()
                        Text("近 24h 耗分")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .trailing, spacing: 1) {
                        Text(String(format: "%.1fh", fs.equivalentFourCoreGPUHours24h))
                            .font(.system(size: 14, weight: .semibold))
                            .monospacedDigit()
                        Text("折合 4核卡时")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(width: 78, alignment: .trailing)
                }
                .padding(.vertical, 7)
            }
            .floatingHelp(tooltip)
        }
    }

    // MARK: - Empty & Loading

    private func emptyState(snapshot: ClusterSnapshot) -> some View {
        InsetGroup {
            HStack(spacing: 8) {
                Text("没有运行或排队的作业")
                Spacer()
                Text("H200 空闲 \(snapshot.h200Summary?.free2h ?? 0)")
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            .frame(height: Metrics.rowHeight + 4)
        }
    }

    private var loadingState: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("正在读取队列…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
    }

    // MARK: - Pipeline Row

    private func pipelineRow(pipeline: JobPipeline, snapshot: ClusterSnapshot) -> some View {
        let isExpanded = expandedPipelineIds.contains(pipeline.id)
        let focusedId = selectedNodeIdByPipeline[pipeline.id] ?? pipeline.leadJob.id
        let focused = pipeline.nodes.first(where: { $0.job.id == focusedId })?.job ?? pipeline.leadJob

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isExpanded {
                        expandedPipelineIds.remove(pipeline.id)
                    } else {
                        expandedPipelineIds.insert(pipeline.id)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    StatusSymbol(state: focused.effectiveState)
                    Text(pipeline.nodes.count > 1 ? pipeline.title : focused.jobName)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    trailingSummary(job: focused, referenceDate: snapshot.fetchedAt)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .frame(height: Metrics.rowHeight + 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .floatingHelp(jobSubtitle(focused))

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text(jobSubtitle(focused))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)

                    switch focused.effectiveState {
                    case "R": runningDetail(job: focused, referenceDate: snapshot.fetchedAt)
                    case "Q": queuedDetail(job: focused, snapshot: snapshot)
                    case "H": heldDetail(job: focused, pipeline: pipeline)
                    default: EmptyView()
                    }

                    if pipeline.nodes.count > 1 {
                        chainBreadcrumb(pipeline: pipeline, focusedId: focused.id)
                    }

                    actions(job: focused)

                    if focused.isArray && expandedSubjobsIds.contains(focused.id) && !focused.subjobs.isEmpty {
                        subjobList(job: focused, referenceDate: snapshot.fetchedAt)
                    }
                }
                .padding(.leading, 22)
                .padding(.bottom, 10)
            }
        }
    }

    private func jobSubtitle(_ job: PBSJobItem) -> String {
        var parts = [job.displayIdBadge]
        if job.ngpus > 0 {
            parts.append("\(job.ngpus)×\(job.gpuModelLabel)")
        }
        parts.append("\(job.ncpus)C/\(job.memRequested.uppercased())")
        parts.append(job.queue)
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func trailingSummary(job: PBSJobItem, referenceDate: Date) -> some View {
        Group {
            switch job.effectiveState {
            case "R":
                let usedFs = FairshareFormatting.formatPoints(job.liveFsUsage(referenceDate: referenceDate))
                if let p = job.walltimeProgress(referenceDate: referenceDate) {
                    Text(String(localized: "\(usedFs) 分 · \(Int((p * 100).rounded()))%"))
                } else {
                    Text(String(localized: "\(usedFs) 分"))
                }
            case "Q":
                Text(job.estimatedStartDate.map { TimeFormatting.formatShortClock($0) } ?? "--:--")
            default:
                Text(StatusSymbol.label(for: job.effectiveState, exitStatus: job.exitStatus))
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    // MARK: - Details

    private func runningDetail(job: PBSJobItem, referenceDate: Date) -> some View {
        let usedFs = FairshareFormatting.formatPoints(job.liveFsUsage(referenceDate: referenceDate))
        let maxFs = FairshareFormatting.formatPoints(job.maxPossibleFsUsage)
        let rate = FairshareFormatting.formatPoints(job.runningBurnRatePerHour)

        return VStack(alignment: .leading, spacing: 4) {
            if let used = job.walltimeUsedSeconds(referenceDate: referenceDate) {
                let progress = job.walltimeProgress(referenceDate: referenceDate) ?? 0
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(progress > 0.88 ? .orange : .unswYellow)
                HStack {
                    Text([job.execNode, String(localized: "已运行 \(TimeFormatting.formatHMS(used))")].compactMap { $0 }.joined(separator: " · "))
                    Spacer()
                    Text("剩余 \(TimeFormatting.formatHMS(max(job.walltimeRequestedSeconds - used, 0)))")
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            if job.isArray && job.totalArrayTaskCount > 1 {
                HStack {
                    Text(String(localized: "分片 \(job.arrayRunningCount) 运行 · \(job.arrayQueuedCount) 排队 · \(job.arrayExpiredCount) 结束"))
                    Spacer()
                    if job.arrayQueuedCount > 0, let eta = job.estimatedStartDate {
                        Text(String(localized: "下一片 ~\(TimeFormatting.formatShortClock(eta))"))
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
            HStack {
                Text(String(localized: "已耗公平分 \(usedFs) / 满额 \(maxFs)"))
                Spacer()
                Text(verbatim: "+\(rate)/h")
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .floatingHelp(job.isArray ? String(localized: "子任务 \(job.arrayRunningCount) 运行 · \(job.arrayQueuedCount) 排队 · \(job.arrayExpiredCount) 结束") : "")
    }

    private func queuedDetail(job: PBSJobItem, snapshot: ClusterSnapshot) -> some View {
        let queueInfo = snapshot.queues.first { $0.name == job.queue }
        let headline: String = {
            guard let eta = job.estimatedStartDate else { return String(localized: "调度器计算中") }
            var s = String(localized: "\(TimeFormatting.formatClock(eta)) 开跑 · \(TimeFormatting.formatCountdown(to: eta, from: snapshot.fetchedAt))")
            if let node = job.estimatedNode { s += " · \(node)" }
            return s
        }()
        let maxFs = FairshareFormatting.formatPoints(job.maxPossibleFsUsage)
        let tooltip = [
            job.eligibleTime.map { String(localized: "有效排队 \($0)") },
            queueInfo.map { String(localized: "\($0.name)：\($0.queued) 排队 / \($0.running) 在跑") },
            job.estimatedNode.map { _ in String(localized: "前序提前结束会自动插空") },
        ].compactMap { $0 }.joined(separator: "\n")

        return VStack(alignment: .leading, spacing: 3) {
            Text(headline)
                .font(.system(size: 12))
                .monospacedDigit()
            if let reason = job.localizedReason {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Text(String(localized: "已知加分 +\(job.formulaKnownBonus)（资源 +\(job.formulaBaseResourceBonus) · 排队 +\(job.formulaEligibleWaitBonus)）· 满额 \(maxFs) 分"))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .floatingHelp(tooltip)
    }

    private func heldDetail(job: PBSJobItem, pipeline: JobPipeline) -> some View {
        let incoming = pipeline.nodes.first(where: { $0.job.id == job.id })?.incomingRelation
        let relDesc: String = {
            switch incoming {
            case "afterok": return String(localized: "afterok · 上游退出码 0 后解锁")
            case "afterany": return String(localized: "afterany · 上游结束或返回 75 后接棒")
            default: return String(localized: "依赖挂起 · Hold_Types=\(job.holdTypes)")
            }
        }()
        let upstream = job.upstreamDependencies.map(\.targetJobId).joined(separator: ", ")
        let maxFs = FairshareFormatting.formatPoints(job.maxPossibleFsUsage)
        return VStack(alignment: .leading, spacing: 3) {
            Text(upstream.isEmpty ? relDesc : "\(relDesc) · \(upstream)")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(String(localized: "挂起期耗分 0 · 跑满预计 \(maxFs) 分"))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Chain Breadcrumb

    private func chainBreadcrumb(pipeline: JobPipeline, focusedId: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(pipeline.nodes.enumerated()), id: \.element.id) { idx, node in
                    if idx > 0 {
                        Image(systemName: node.incomingRelation == "afterok" ? "chevron.right.2" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.quaternary)
                            .floatingHelp(node.incomingRelation == "afterok" ? String(localized: "afterok 收敛") : String(localized: "afterany 接力"))
                    }
                    let isSelected = node.job.id == focusedId
                    Button {
                        selectedNodeIdByPipeline[pipeline.id] = node.job.id
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(dotColor(for: node.job.effectiveState))
                                .frame(width: 5, height: 5)
                            Text(shortenStepName(node.job.jobName))
                                .fontWeight(isSelected ? .semibold : .regular)
                                .foregroundStyle(isSelected ? .primary : .secondary)
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 5)
                        .frame(height: 20)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isSelected ? Color.primary.opacity(0.08) : .clear)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    private func shortenStepName(_ full: String) -> String {
        let parts = full.split(separator: "_")
        if parts.count >= 3 {
            return parts.suffix(2).joined(separator: "_")
        }
        return full
    }

    private func dotColor(for state: String) -> Color {
        switch state {
        case "R", "B": return .green
        case "Q": return .blue
        case "E": return .orange
        default: return .secondary
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func actions(job: PBSJobItem) -> some View {
        let logEntry = store.findBestLogForJob(job)
        let hasSubjobs = job.isArray && !job.subjobs.isEmpty
        if logEntry != nil || hasSubjobs {
            HStack(spacing: 14) {
                if let logEntry {
                    QuietButton(title: "日志", systemImage: "arrow.right") { onJumpToLog(logEntry) }
                }
                if hasSubjobs {
                    let showing = expandedSubjobsIds.contains(job.id)
                    QuietButton(title: showing ? "收起分片" : "分片 \(job.subjobs.count)", systemImage: showing ? "chevron.up" : "chevron.down") {
                        if showing {
                            expandedSubjobsIds.remove(job.id)
                        } else {
                            expandedSubjobsIds.insert(job.id)
                        }
                    }
                }
            }
        }
    }

    private func subjobList(job: PBSJobItem, referenceDate: Date) -> some View {
        VStack(spacing: 0) {
            ForEach(job.subjobs) { sub in
                let subState = (job.effectiveState == "H" && sub.state == "Q") ? "H" : sub.state
                let subFs = sub.liveFsUsage(ncpus: job.ncpus, now: referenceDate)
                HStack(spacing: 8) {
                    StatusSymbol(state: subState, exitStatus: sub.exitStatus, size: 11)
                    Text("[\(sub.index)]")
                        .frame(width: 32, alignment: .leading)
                    Text(sub.execNode ?? "—")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let used = sub.walltimeUsed {
                        Text(used)
                            .foregroundStyle(.tertiary)
                    }
                    if subState == "R" || subState == "F" {
                        Text(String(localized: "\(FairshareFormatting.formatPoints(subFs)) 分"))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 46, alignment: .trailing)
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .frame(height: 20)
            }
        }
    }

    // MARK: - Finished Row

    private func finishedRow(job: PBSJobItem, referenceDate: Date) -> some View {
        let isExpanded = expandedFinishedIds.contains(job.id)
        let usedFs = job.liveFsUsage(referenceDate: referenceDate)
        let fsText = String(localized: "\(FairshareFormatting.formatPoints(usedFs)) 分")

        let metaFacts = [
            job.displayIdBadge,
            job.ngpus > 0 ? "\(job.ngpus)×\(job.gpuModelLabel)" : nil,
            "\(job.ncpus)C/\(job.memRequested.uppercased())",
            job.walltimeUsed.map { String(localized: "耗时 \($0)") },
            StatusSymbol.label(for: "F", exitStatus: job.exitStatus),
        ].compactMap { $0 }

        let utilFacts = [
            job.maxGpuMemoryUsed.map { String(localized: "显存峰值 \($0)") },
            job.avgGpuUtilization.map { "SM \($0)" },
            job.cpuPercent.map { "CPU \($0)%" },
        ].compactMap { $0 }

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isExpanded {
                        expandedFinishedIds.remove(job.id)
                    } else {
                        expandedFinishedIds.insert(job.id)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    StatusSymbol(state: "F", exitStatus: job.exitStatus)
                    Text(job.jobName)
                        .font(.system(size: 12))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(fsText)
                        .font(.system(size: 11.5, weight: usedFs >= 1_000 ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(job.overAllocatedCPUHint != nil ? .orange : .secondary)
                    if let fin = job.finishedDate {
                        Text(TimeFormatting.formatShortClock(fin))
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .frame(width: 34, alignment: .trailing)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .frame(height: Metrics.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .floatingHelp((metaFacts + utilFacts).joined(separator: " · "))

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    Text(metaFacts.joined(separator: " · "))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)

                    if !utilFacts.isEmpty {
                        Text(utilFacts.joined(separator: " · "))
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    if let cpuHint = job.overAllocatedCPUHint {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 10))
                            Text(cpuHint)
                                .font(.system(size: 11))
                        }
                        .foregroundStyle(.orange)
                    }

                    if let logEntry = store.findBestLogForJob(job) {
                        QuietButton(title: "日志", systemImage: "arrow.right") {
                            onJumpToLog(logEntry)
                        }
                    }

                    if job.isArray && !job.subjobs.isEmpty {
                        subjobList(job: job, referenceDate: referenceDate)
                            .padding(.top, 2)
                    }
                }
                .padding(.leading, 22)
                .padding(.bottom, 8)
            }
        }
    }
}
