import AppKit
import SwiftUI

enum NodeFilterOption: String, CaseIterable, Identifiable, TitledOption {
    case freeOnly = "空闲"
    case h200Only = "H200"
    case public12h = "12h"
    case all = "全部"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .freeOnly: return String(localized: "空闲")
        case .h200Only: return "H200"
        case .public12h: return "12h"
        case .all: return String(localized: "全部")
        }
    }
}

struct GPUPoolsTabView: View {
    let snapshot: ClusterSnapshot?
    var fairshare: FairshareSummary? = nil
    @State private var nodeFilter: NodeFilterOption = .freeOnly
    @State private var copiedPBS: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let snap = snapshot {
                    strategyHint(snapshot: snap)
                        .padding(.bottom, Metrics.sectionGap)

                    poolTable(summaries: snap.gpuPoolSummaries)

                    SectionHeader(title: "队列", trailing: String(localized: "运行 / 排队"))
                        .padding(.top, Metrics.sectionGap)
                    queueList(queues: snap.queues)

                    nodeSection(nodes: snap.gpuNodes)
                        .padding(.top, Metrics.sectionGap)
                } else {
                    Text("暂无显卡池数据")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .padding(.horizontal, Metrics.edge)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Strategy Hint

    private func strategyHint(snapshot: ClusterSnapshot) -> some View {
        let (headline, detail, color) = snapshot.schedulingHint
        let pbsSnippet = snapshot.recommendedPBSSnippet(fairshare: fairshare)

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(headline)
                        .font(.system(size: 12, weight: .medium))
                    Spacer(minLength: 6)
                    QuietButton(
                        title: copiedPBS ? "已复制" : "复制 #PBS",
                        systemImage: copiedPBS ? "checkmark" : "doc.on.doc"
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pbsSnippet, forType: .string)
                        copiedPBS = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedPBS = false
                        }
                    }
                    .floatingHelp(pbsSnippet)
                }
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 2)
    }

    // MARK: - Pool Table

    private func poolTable(summaries: [GPUPoolSummary]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 0) {
                GridRow {
                    Text("空闲 GPU")
                    Text("≤2h 全校池")
                    Text("12h 公共池")
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)
                .padding(.bottom, 4)

                PoolRows(summaries: summaries)
            }
        }
    }

    // MARK: - Queues

    private func queueList(queues: [QueueSummary]) -> some View {
        InsetGroup {
            ForEach(Array(queues.enumerated()), id: \.element.id) { idx, q in
                if idx > 0 { Divider() }
                HStack(spacing: 6) {
                    Text(q.name)
                    if q.isUserFacultyQueue {
                        Text("本院")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    Spacer()
                    Text("\(q.running)")
                    Text("/ \(q.queued)")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 40, alignment: .leading)
                }
                .font(.system(size: 12))
                .monospacedDigit()
                .frame(height: Metrics.rowHeight)
            }
        }
    }

    // MARK: - Nodes

    private func nodeSection(nodes: [GPUNodeItem]) -> some View {
        let filtered = nodes.filter { n in
            switch nodeFilter {
            case .freeOnly: return n.freeAllocatableGPUs > 0
            case .h200Only: return n.gpuModel == "H200"
            case .public12h: return n.isPublic12hPool
            case .all: return true
            }
        }

        return VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "节点", trailing: "\(filtered.count)")
            TabSwitcher(tabs: NodeFilterOption.allCases, selection: $nodeFilter)
                .padding(.leading, -8)
                .padding(.bottom, 4)

            InsetGroup {
                if filtered.isEmpty {
                    Text("没有符合条件的节点")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(height: Metrics.rowHeight + 4)
                } else {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { idx, n in
                        if idx > 0 { Divider() }
                        nodeRow(n)
                    }
                }
            }
        }
    }

    private func nodeRow(_ n: GPUNodeItem) -> some View {
        let free = n.freeAllocatableGPUs
        let dot: Color = n.isOfflineOrReserved ? .orange : (free > 0 ? .green : .secondary.opacity(0.4))
        return HStack(spacing: 8) {
            Circle()
                .fill(dot)
                .frame(width: 6, height: 6)
                .accessibilityLabel(n.isOfflineOrReserved ? String(localized: "离线或预留") : (free > 0 ? String(localized: "有空闲") : String(localized: "已满")))
            Text(n.name)
                .frame(width: 40, alignment: .leading)
            Text(n.gpuModel)
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .leading)
            Text(n.isPublic12hPool ? "12h" : "2h · \(n.ownerGroup)")
                .foregroundStyle(.tertiary)
            Spacer()
            if n.isOfflineOrReserved {
                Text("预留")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                Text("\(free)/\(n.ngpusTotal)")
                    .foregroundStyle(free > 0 ? .primary : .secondary)
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .frame(height: Metrics.rowHeight)
        .floatingHelp(String(localized: "CPU \(n.ncpusUsed)/\(n.ncpusTotal) · GPU 已用 \(n.ngpusUsed)/\(n.ngpusTotal) · \(n.state)"))
    }
}

/// The pool rows, wrapped so the header row above shares the same Grid columns.
private struct PoolRows: View {
    let summaries: [GPUPoolSummary]

    var body: some View {
        ForEach(Array(summaries.enumerated()), id: \.element.id) { idx, item in
            if idx > 0 {
                Divider()
                    .gridCellUnsizedAxes(.horizontal)
            }
            GridRow {
                HStack(spacing: 5) {
                    Text(item.gpuModel)
                    if item.isLegacyFP16Only {
                        Text("FP16")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .floatingHelp(String(localized: "不支持 BF16"))
                    }
                }
                .frame(width: 70, alignment: .leading)

                cell(free: item.free2h, total: item.total2h)

                if item.total12h > 0 {
                    cell(free: item.free12h, total: item.total12h)
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 12))
            .frame(height: Metrics.rowHeight)
        }
        .padding(.horizontal, 2)
    }

    private func cell(free: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            CapacityBar(fraction: total > 0 ? Double(free) / Double(total) : 0)
            Text("\(free)/\(total)")
                .foregroundStyle(free > 0 ? .primary : .secondary)
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("空闲 \(free)，共 \(total)")
    }
}

// MARK: - Scheduling Hint (shared by the panel and the details window)

extension ClusterSnapshot {
    var schedulingHint: (headline: String, detail: String, color: Color) {
        let f2h = modernFree2hGPUs
        let f12h = modernFree12hGPUs
        let h200_2h = h200Summary?.free2h ?? 0
        let h200_12h = h200Summary?.free12h ?? 0

        if h200_12h > 0 {
            return (String(localized: "12h 池有 \(h200_12h) 张 H200 空闲"), String(localized: "长训练可直接提交 walltime=12:00:00 立即上卡。"), .green)
        } else if h200_2h > 0 {
            return (String(localized: "≤2h 池有 \(h200_2h) 张 H200 空闲"), String(localized: "12h 池已满。切成 walltime=02:00:00 的接力链即可开跑。"), .orange)
        } else if f2h > 0 && f12h == 0 {
            let bestAlt = bestAlternativeModernPool?.gpuModel ?? "L40S"
            return (
                String(localized: "H200 全满 · ≤2h 池还有 \(f2h) 张现代卡"),
                String(localized: "非同构任务可指定 gpu_model=\(bestAlt) + walltime<=02:00:00 立即抢卡。"),
                .blue
            )
        } else {
            return (String(localized: "现代卡负载高 · ≤2h \(f2h) / 12h \(f12h)"), String(localized: "建议挂好 ≤2h 接力链排队等回填，单用户最高并发 16 卡。"), .secondary)
        }
    }
}
