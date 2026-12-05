import AppKit
import SwiftUI

enum WinGPUSubTab: String, CaseIterable, Identifiable, TitledOption {
    case queue = "任务与排序"
    case logs = "日志"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .queue: return String(localized: "任务与排序")
        case .logs: return String(localized: "日志")
        }
    }
}

struct WinGPUPanelView: View {
    @ObservedObject var winStore: WinGPUStore
    @Binding var showComposer: Bool

    @State private var subTab: WinGPUSubTab = .queue
    @State private var expandedTaskIds: Set<Int> = []
    @State private var expandedProcPids: Set<Int> = []

    // Quick task composer fields
    @State private var draftName: String = ""
    @State private var draftWorkdir: String = "~"
    @State private var draftCommand: String = ""
    @State private var draftTop: Bool = false
    @State private var draftHold: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let snap = winStore.snapshot {
                TabSwitcher(tabs: WinGPUSubTab.allCases, selection: $subTab)
                    .padding(.horizontal, Metrics.edge - 8)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                if let err = winStore.actionError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .padding(.horizontal, Metrics.edge + 2)
                        .padding(.bottom, 4)
                }

                switch subTab {
                case .queue:
                    queueScrollContent(snap: snap)
                case .logs:
                    logView(snap: snap)
                }
            } else {
                emptyOrOfflineState
            }
        }
    }

    // MARK: - Queue & Hardware Scroll View

    private func queueScrollContent(snap: WinGPUSnapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hardwareSection(snap: snap)

                if showComposer {
                    composerSection
                        .padding(.top, Metrics.sectionGap)
                }

                runningSection(snap: snap)
                    .padding(.top, Metrics.sectionGap)

                pendingQueueSection(snap: snap)
                    .padding(.top, Metrics.sectionGap)

                if !snap.finishedQueueTasks.isEmpty {
                    finishedSection(tasks: snap.finishedQueueTasks)
                        .padding(.top, Metrics.sectionGap)
                }
            }
            .padding(.horizontal, Metrics.edge)
            .padding(.vertical, 10)
        }
    }

    private var emptyOrOfflineState: some View {
        VStack(spacing: 8) {
            if winStore.isRefreshing {
                ProgressView().controlSize(.small)
                Text("正在连接本地服务器…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Text("无法连接本地服务器（请确认处于同一局域网）")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Metrics.edge)
    }

    // MARK: - Hardware Section

    @ViewBuilder
    private func hardwareSection(snap: WinGPUSnapshot) -> some View {
        SectionHeader(title: "硬件负载", trailing: snap.hostname)
        InsetGroup {
            ForEach(Array(snap.gpus.enumerated()), id: \.element.id) { idx, gpu in
                if idx > 0 { Divider() }
                let vramPct = gpu.vramFraction
                let tint: Color = vramPct >= 0.90 ? .red : (vramPct >= 0.78 ? .orange : .unswYellow)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(gpu.shortName)
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("SM \(gpu.utilizationPercent)% · \(gpu.temperatureC)°C · \(Int(gpu.powerDrawW.rounded()))W")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    CapacityBar(fraction: vramPct, tint: tint)
                    HStack {
                        Text("显存")
                        Spacer()
                        Text(String(format: "%.1f / %.1f GB", gpu.vramUsedGB, gpu.vramTotalGB))
                            .monospacedDigit()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }

            Divider()
            HStack {
                Text("CPU \(snap.cpuCores) 核 · 负载 \(String(format: "%.1f", snap.load1m))")
                Spacer()
                Text(String(format: "内存 %.1f/%.0fG · 磁盘 %d%%", snap.memUsedGB, snap.memTotalGB, Int((snap.diskFraction * 100).rounded())))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11))
            .frame(height: Metrics.rowHeight)
        }
    }

    // MARK: - Inline Composer

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "安排新任务")
            InsetGroup {
                TextField(String(localized: "任务名称（可选）"), text: $draftName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(height: Metrics.rowHeight)
                Divider()
                TextField(String(localized: "工作目录（如 ~/projects/exp）"), text: $draftWorkdir)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: Metrics.rowHeight)
                Divider()
                TextField(String(localized: "执行命令（如 uv run python train.py）"), text: $draftCommand)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: Metrics.rowHeight)
                Divider()
                HStack(spacing: 10) {
                    Toggle("插队置顶", isOn: $draftTop)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))
                    Toggle("先挂起", isOn: $draftHold)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))
                    Spacer()
                    QuietButton(title: "取消") {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showComposer = false
                        }
                    }
                    Button(String(localized: "入队")) {
                        let cmd = draftCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cmd.isEmpty else { return }
                        Task {
                            let ok = await winStore.enqueue(
                                name: draftName,
                                workdir: draftWorkdir,
                                command: cmd,
                                atTop: draftTop,
                                hold: draftHold
                            )
                            if ok {
                                draftName = ""
                                draftCommand = ""
                                draftTop = false
                                draftHold = false
                                showComposer = false
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(draftCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || winStore.isMutatingQueue)
                }
                .frame(height: Metrics.rowHeight + 4)
            }
        }
    }

    // MARK: - Running Section (wgq + Unmanaged Processes)

    @ViewBuilder
    private func runningSection(snap: WinGPUSnapshot) -> some View {
        let count = snap.activeRunningCount
        SectionHeader(title: "正在运行", trailing: count > 0 ? "\(count)" : nil)
        InsetGroup {
            if count == 0 {
                HStack {
                    Text("当前无运行任务")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if snap.wgqInstalled {
                        QuietButton(title: "安排任务", systemImage: "plus") {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showComposer = true
                            }
                        }
                    }
                }
                .font(.system(size: 12))
                .frame(height: Metrics.rowHeight + 2)
            } else {
                ForEach(Array(snap.runningQueueTasks.enumerated()), id: \.element.id) { idx, task in
                    if idx > 0 { Divider() }
                    runningTaskRow(task)
                }
                ForEach(Array(snap.unmanagedProcesses.enumerated()), id: \.element.id) { idx, proc in
                    if idx > 0 || !snap.runningQueueTasks.isEmpty { Divider() }
                    unmanagedProcessRow(proc)
                }
            }
        }
    }

    private func runningTaskRow(_ task: WinGPUTask) -> some View {
        let isExpanded = expandedTaskIds.contains(task.id)
        let vramStr = task.gpuMemoryMiB.map { mib in
            mib >= 1024 ? String(format: "%.1f GB", Double(mib) / 1024.0) : "\(mib) MB"
        }
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                toggleTaskExpansion(task.id)
            } label: {
                HStack(spacing: 8) {
                    StatusSymbol(state: "R")
                    Text(task.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let vramStr {
                        Text(vramStr)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let elap = task.elapsedSeconds {
                        Text(TimeFormatting.formatHMS(elap))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .frame(height: Metrics.rowHeight + 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(task.workdir) · #\(task.id)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(task.command)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    HStack(spacing: 14) {
                        QuietButton(title: "日志", systemImage: "arrow.right") {
                            subTab = .logs
                            Task { await winStore.loadLog(for: task) }
                        }
                        QuietButton(title: "终止任务", systemImage: "xmark") {
                            Task { await winStore.cancelTask(id: task.id) }
                        }
                    }
                }
                .padding(.leading, 22)
                .padding(.bottom, 8)
            }
        }
    }

    private func unmanagedProcessRow(_ proc: WinGPUProcess) -> some View {
        let isExpanded = expandedProcPids.contains(proc.pid)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isExpanded { expandedProcPids.remove(proc.pid) }
                    else { expandedProcPids.insert(proc.pid) }
                }
            } label: {
                HStack(spacing: 8) {
                    StatusSymbol(state: "R")
                    Text(proc.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    Text("终端")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                    Spacer(minLength: 6)
                    Text(proc.vramLabel ?? String(format: "%.0f%% CPU", proc.cpuPercent))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .frame(height: Metrics.rowHeight + 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    Text([proc.workdir, "PID \(proc.pid)", TimeFormatting.formatHMS(Double(proc.elapsedSeconds))].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    Text(proc.command)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.leading, 22)
                .padding(.bottom, 8)
            }
        }
    }

    // MARK: - Pending Queue & Ordering Section

    @ViewBuilder
    private func pendingQueueSection(snap: WinGPUSnapshot) -> some View {
        let pending = snap.pendingQueueTasks
        SectionHeader(
            title: "待跑队列",
            trailing: pending.isEmpty ? nil : String(localized: "共 \(pending.count) 项 · 单卡顺序执行")
        )
        InsetGroup {
            if !snap.wgqInstalled {
                HStack {
                    Text("未检测到 wgq 队列脚本")
                        .foregroundStyle(.secondary)
                    Spacer()
                    QuietButton(title: "一键部署", systemImage: "arrow.down.circle") {
                        Task { await winStore.installPlugin() }
                    }
                }
                .font(.system(size: 12))
                .frame(height: Metrics.rowHeight + 4)
            } else if pending.isEmpty {
                HStack {
                    Text("没有排队中的任务")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !showComposer {
                        QuietButton(title: "新建", systemImage: "plus") {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showComposer = true
                            }
                        }
                    }
                }
                .font(.system(size: 12))
                .frame(height: Metrics.rowHeight + 2)
            } else {
                ForEach(Array(pending.enumerated()), id: \.element.id) { idx, task in
                    if idx > 0 { Divider() }
                    pendingTaskRow(task: task, index: idx, totalCount: pending.count)
                }
            }
        }
    }

    private func pendingTaskRow(task: WinGPUTask, index: Int, totalCount: Int) -> some View {
        let isExpanded = expandedTaskIds.contains(task.id)
        let pos = task.queuePosition ?? (index + 1)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    toggleTaskExpansion(task.id)
                } label: {
                    HStack(spacing: 7) {
                        Text("#\(pos)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 20, alignment: .leading)
                        StatusSymbol(state: task.state)
                        Text(task.name)
                            .font(.system(size: 13))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .frame(height: Metrics.rowHeight + 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Direct inline reorder & hold controls
                HStack(spacing: 2) {
                    orderIconButton("arrow.up", help: String(localized: "上移一位"), disabled: index == 0) {
                        Task { await winStore.moveTask(id: task.id, direction: "up") }
                    }
                    orderIconButton("arrow.down", help: String(localized: "下移一位"), disabled: index >= totalCount - 1) {
                        Task { await winStore.moveTask(id: task.id, direction: "down") }
                    }
                    orderIconButton(
                        task.state == "H" ? "play.fill" : "pause.fill",
                        help: task.state == "H" ? String(localized: "恢复排队") : String(localized: "暂停挂起"),
                        disabled: false
                    ) {
                        Task { await winStore.toggleHold(task: task) }
                    }
                }
                .disabled(winStore.isMutatingQueue)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(task.workdir) · #\(task.id)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(task.command)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    HStack(spacing: 14) {
                        if index > 0 {
                            QuietButton(title: "置顶优先", systemImage: "arrow.up.to.line") {
                                Task { await winStore.moveTask(id: task.id, direction: "top") }
                            }
                        }
                        QuietButton(title: task.state == "H" ? "恢复排队" : "挂起", systemImage: task.state == "H" ? "play" : "pause") {
                            Task { await winStore.toggleHold(task: task) }
                        }
                        QuietButton(title: "移除", systemImage: "trash") {
                            Task { await winStore.cancelTask(id: task.id) }
                        }
                    }
                    .disabled(winStore.isMutatingQueue)
                }
                .padding(.leading, 26)
                .padding(.bottom, 8)
            }
        }
    }

    private func orderIconButton(_ symbol: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(disabled ? .quaternary : .secondary)
        .disabled(disabled)
        .floatingHelp(help)
    }

    // MARK: - Finished Section

    @ViewBuilder
    private func finishedSection(tasks: [WinGPUTask]) -> some View {
        HStack(alignment: .firstTextBaseline) {
            SectionHeader(title: "最近结束", trailing: "\(tasks.count)")
            QuietButton(title: "清空") {
                Task { await winStore.clearFinished() }
            }
            .padding(.leading, 6)
        }
        InsetGroup {
            ForEach(Array(tasks.prefix(5).enumerated()), id: \.element.id) { idx, task in
                if idx > 0 { Divider() }
                Button {
                    subTab = .logs
                    Task { await winStore.loadLog(for: task) }
                } label: {
                    HStack(spacing: 8) {
                        StatusSymbol(state: "F", exitStatus: task.exitStatus)
                        Text(task.name)
                            .font(.system(size: 12))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let dur = task.elapsedSeconds {
                            Text(TimeFormatting.formatHMS(dur))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if let fin = task.finishedDate {
                            Text(TimeFormatting.formatShortClock(fin))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(height: Metrics.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .floatingHelp(task.command)
            }
        }
    }

    // MARK: - Log Sub-tab

    private func logView(snap: WinGPUSnapshot) -> some View {
        let logCandidates = snap.queueTasks.filter { $0.state == "R" || $0.state == "F" }.reversed()
        let candidates = Array(logCandidates)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SectionHeader(title: "任务日志")
                    .fixedSize()
                Spacer()
                if !candidates.isEmpty {
                    let current = candidates.first(where: { $0.id == winStore.selectedLogTaskId }) ?? candidates[0]
                    Menu {
                        ForEach(candidates) { item in
                            Button("#\(item.id) · \(item.name)") {
                                Task { await winStore.loadLog(for: item) }
                            }
                        }
                    } label: {
                        Text("#\(current.id) · \(current.name)")
                            .font(.system(size: 11))
                            .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.visible)
                    .tint(.secondary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 180, alignment: .trailing)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(winStore.logContent, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .floatingHelp(String(localized: "复制日志内容"))

                    Button {
                        Task { await winStore.loadLog(for: current) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(winStore.isLoadingLog)
                    .floatingHelp(String(localized: "重新拉取日志"))
                }
            }

            if candidates.isEmpty {
                Text("暂无队列任务日志")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100)
                Spacer()
            } else {
                ZStack(alignment: .bottomTrailing) {
                    ScrollView([.vertical, .horizontal]) {
                        Text(winStore.logContent.isEmpty ? String(localized: "正在拉取最后 90 行…") : winStore.logContent)
                            .font(.system(size: 10.5, design: .monospaced))
                            .lineSpacing(2)
                            .foregroundStyle(winStore.logContent.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    if winStore.isLoadingLog {
                        ProgressView().controlSize(.mini).padding(8)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.groupStroke, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onAppear {
                    let target = candidates.first(where: { $0.id == winStore.selectedLogTaskId }) ?? candidates[0]
                    if winStore.logContent.isEmpty && !winStore.isLoadingLog {
                        Task { await winStore.loadLog(for: target) }
                    }
                }
                .onChange(of: winStore.snapshot?.fetchedAt) { _, _ in
                    guard !winStore.isLoadingLog else { return }
                    let target = candidates.first(where: { $0.id == winStore.selectedLogTaskId }) ?? candidates[0]
                    Task { await winStore.loadLog(for: target) }
                }
            }
        }
        .padding(.horizontal, Metrics.edge)
        .padding(.vertical, 10)
    }

    private func toggleTaskExpansion(_ id: Int) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if expandedTaskIds.contains(id) {
                expandedTaskIds.remove(id)
            } else {
                expandedTaskIds.insert(id)
            }
        }
    }
}
