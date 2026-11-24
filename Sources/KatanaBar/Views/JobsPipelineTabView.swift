import SwiftUI

struct JobsPipelineTabView: View {
    @ObservedObject var store: ClusterStore
    let onJumpToLog: (LogFileEntry) -> Void

    @State private var expandedPipelineIds: Set<String> = []
    @State private var didSeedExpansion = false
    @State private var selectedNodeIdByPipeline: [String: String] = [:]
    @State private var expandedSubjobsIds: Set<String> = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let snap = store.snapshot {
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
                        SectionHeader(title: "最近结束", trailing: "\(snap.recentFinishedJobs.count)")
                            .padding(.top, Metrics.sectionGap)
                        InsetGroup {
                            ForEach(Array(snap.recentFinishedJobs.prefix(5).enumerated()), id: \.element.id) { idx, job in
                                if idx > 0 { Divider() }
                                finishedRow(job: job)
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
                    trailingSummary(job: focused)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .frame(height: Metrics.rowHeight + 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(jobSubtitle(focused))

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text(jobSubtitle(focused))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)

                    switch focused.effectiveState {
                    case "R": runningDetail(job: focused)
                    case "Q": queuedDetail(job: focused, snapshot: snapshot)
                    case "H": heldDetail(job: focused, pipeline: pipeline)
                    default: EmptyView()
                    }

                    if pipeline.nodes.count > 1 {
                        chainBreadcrumb(pipeline: pipeline, focusedId: focused.id)
                    }

                    actions(job: focused)

                    if focused.isArray && expandedSubjobsIds.contains(focused.id) && !focused.subjobs.isEmpty {
                        subjobList(job: focused)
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
        parts.append(job.queue)
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func trailingSummary(job: PBSJobItem) -> some View {
        Group {
            switch job.effectiveState {
            case "R":
                if let p = job.walltimeProgress {
                    Text("\(Int((p * 100).rounded()))%")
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

    private func runningDetail(job: PBSJobItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let used = job.walltimeUsedSeconds {
                let progress = job.walltimeProgress ?? 0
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
        }
        .help(job.isArray ? String(localized: "子任务 \(job.arrayRunningCount) 运行 · \(job.arrayQueuedCount) 排队 · \(job.arrayExpiredCount) 结束") : "")
    }

    private func queuedDetail(job: PBSJobItem, snapshot: ClusterSnapshot) -> some View {
        let queueInfo = snapshot.queues.first { $0.name == job.queue }
        let headline: String = {
            guard let eta = job.estimatedStartDate else { return String(localized: "调度器计算中") }
            var s = String(localized: "\(TimeFormatting.formatClock(eta)) 开跑 · \(TimeFormatting.formatCountdown(to: eta, from: snapshot.fetchedAt))")
            if let node = job.estimatedNode { s += " · \(node)" }
            return s
        }()
        let tooltip = [
            job.eligibleTime.map { String(localized: "有效排队 \($0)") },
            queueInfo.map { String(localized: "\($0.name)：\($0.queued) 排队 / \($0.running) 在跑") },
            job.estimatedNode.map { _ in String(localized: "前序提前结束会自动插空") },
        ].compactMap { $0 }.joined(separator: "\n")

        return VStack(alignment: .leading, spacing: 2) {
            Text(headline)
                .font(.system(size: 12))
                .monospacedDigit()
            if let reason = job.localizedReason {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .help(tooltip)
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
        return Text(upstream.isEmpty ? relDesc : "\(relDesc) · \(upstream)")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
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
                            .help(node.incomingRelation == "afterok" ? String(localized: "afterok 收敛") : String(localized: "afterany 接力"))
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

    private func subjobList(job: PBSJobItem) -> some View {
        VStack(spacing: 0) {
            ForEach(job.subjobs) { sub in
                let subState = (job.effectiveState == "H" && sub.state == "Q") ? "H" : sub.state
                HStack(spacing: 8) {
                    StatusSymbol(state: subState, exitStatus: sub.exitStatus, size: 11)
                    Text("[\(sub.index)]")
                        .frame(width: 30, alignment: .leading)
                    Text(sub.execNode ?? "—")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let used = sub.walltimeUsed {
                        Text(used)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .frame(height: 20)
            }
        }
    }

    // MARK: - Finished Row

    private func finishedRow(job: PBSJobItem) -> some View {
        let facts = [
            job.displayIdBadge,
            job.walltimeUsed.map { String(localized: "耗时 \($0)") },
            job.exitStatus.map { StatusSymbol.label(for: "F", exitStatus: $0) },
            job.maxGpuMemoryUsed.map { String(localized: "显存峰值 \($0)") },
            job.avgGpuUtilization.map { "SM \($0)" },
        ].compactMap { $0 }

        return HStack(spacing: 8) {
            StatusSymbol(state: "F", exitStatus: job.exitStatus)
            Text(job.jobName)
                .font(.system(size: 12))
                .lineLimit(1)
            Spacer(minLength: 8)
            if let fin = job.finishedDate {
                Text(TimeFormatting.formatShortClock(fin))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: Metrics.rowHeight)
        .help(facts.joined(separator: " · "))
    }
}
