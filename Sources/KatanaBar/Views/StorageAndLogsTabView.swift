import AppKit
import SwiftUI

struct StorageAndLogsTabView: View {
    @ObservedObject var store: ClusterStore
    var refreshIntervalSeconds: Int = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let snap = store.snapshot {
                SectionHeader(title: "配额")
                quotaGroup(quotas: snap.quotas)

                logHeader(logs: snap.recentLogs)
                    .padding(.top, Metrics.sectionGap)
                logViewer(logs: snap.recentLogs)
            } else {
                Text("等待集群数据同步…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
                Spacer()
            }
        }
        .padding(.horizontal, Metrics.edge)
        .padding(.vertical, 12)
    }

    // MARK: - Quotas

    private func quotaGroup(quotas: [StorageQuota]) -> some View {
        InsetGroup {
            ForEach(Array(quotas.enumerated()), id: \.element.id) { idx, q in
                if idx > 0 { Divider() }
                let pct = q.fractionUsed
                let tint: Color = pct >= 0.90 ? .red : (pct >= 0.78 ? .orange : .unswYellow)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(q.shortLabel)
                        Spacer()
                        Text(String(format: "%.1f / %.0f GB", q.usedGB, q.totalGB))
                            .monospacedDigit()
                            .foregroundStyle(pct >= 0.78 ? tint : .secondary)
                    }
                    .font(.system(size: 12))
                    CapacityBar(fraction: pct, tint: tint)
                }
                .padding(.vertical, 8)
                .floatingHelp(String(localized: "\(q.mountPath) · 已用 \(Int((pct * 100).rounded()))%") + (pct >= 0.78 ? String(localized: "，写满会中断训练") : ""))
            }
        }
    }

    // MARK: - Log Viewer

    private func logHeader(logs: [LogFileEntry]) -> some View {
        HStack(spacing: 6) {
            SectionHeader(title: "日志")
                .fixedSize()
            Spacer()
            if !logs.isEmpty {
                let currentPath = store.selectedLogPath ?? logs[0].path
                let current = logs.first { $0.path == currentPath } ?? logs[0]
                Menu {
                    ForEach(logs) { item in
                        Button("\(item.projectName) / \(item.name)") {
                            Task { await store.loadLogTail(for: item.path) }
                        }
                    }
                } label: {
                    Text(current.name)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .tint(.secondary)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 220, alignment: .trailing)
                .fixedSize(horizontal: false, vertical: true)
                .floatingHelp("\(current.projectName) / \(current.name)")
                .accessibilityLabel("日志文件")

                iconButton("doc.on.doc", label: String(localized: "复制日志内容")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(store.logContent, forType: .string)
                }
                iconButton("arrow.clockwise", label: String(localized: "重新拉取日志")) {
                    if let path = store.selectedLogPath ?? logs.first?.path {
                        Task { await store.loadLogTail(for: path) }
                    }
                }
                .disabled(store.isLoadingLog)
            }
        }
        .padding(.bottom, 2)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .floatingHelp(label)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func logViewer(logs: [LogFileEntry]) -> some View {
        if logs.isEmpty {
            Text("未在 /srv/scratch 下找到日志文件")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 80)
            Spacer()
        } else {
            ZStack(alignment: .bottomTrailing) {
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        Text(store.logContent.isEmpty ? String(localized: "正在拉取最后 90 行…") : store.logContent)
                            .font(.system(size: 10.5, design: .monospaced))
                            .lineSpacing(2)
                            .foregroundStyle(store.logContent.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .id("LOG_BOTTOM")
                    }
                    .onChange(of: store.logContent) { _, _ in
                        proxy.scrollTo("LOG_BOTTOM", anchor: .bottomLeading)
                    }
                }

                if store.isLoadingLog {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(8)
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
            .floatingHelp(refreshIntervalSeconds > 0 ? String(localized: "最后 90 行 · 每 \(refreshIntervalSeconds) 秒刷新") : String(localized: "最后 90 行 · 手动刷新"))
            .onAppear {
                let target = store.selectedLogPath ?? logs[0].path
                if store.logContent.isEmpty && !store.isLoadingLog {
                    Task { await store.loadLogTail(for: target) }
                }
            }
            .onChange(of: store.snapshot?.fetchedAt) { _, _ in
                guard !store.isLoadingLog, let target = store.selectedLogPath ?? logs.first?.path else { return }
                Task { await store.loadLogTail(for: target) }
            }
        }
    }
}
