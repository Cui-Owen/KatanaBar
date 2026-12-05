import Foundation

// MARK: - Top-level Snapshot

struct ClusterSnapshot: Codable, Sendable, Equatable {
    var fetchedAt: Date
    var serverTimestamp: Int
    var username: String
    var primaryGroup: String
    var pbsVersion: String
    var activeJobs: [PBSJobItem]
    var recentFinishedJobs: [PBSJobItem]
    var gpuNodes: [GPUNodeItem]
    var queues: [QueueSummary]
    var quotas: [StorageQuota]
    var recentLogs: [LogFileEntry]

    // MARK: Computed KPIs

    /// Active running subjobs (or standalone jobs)
    var runningTaskCount: Int {
        activeJobs.reduce(0) { acc, job in
            if job.isArray {
                return acc + job.arrayRunningCount
            }
            return acc + (job.effectiveState == "R" ? 1 : 0)
        }
    }

    /// GPUs currently occupied by user's running tasks
    var occupiedGPUCount: Int {
        activeJobs.reduce(0) { acc, job in
            let perTaskGPUs = max(job.ngpus, 0)
            if job.isArray {
                return acc + job.arrayRunningCount * perTaskGPUs
            }
            return acc + (job.effectiveState == "R" ? perTaskGPUs : 0)
        }
    }

    /// Eligible queued jobs (state == Q, not held by dependency)
    var queuedJobCount: Int {
        activeJobs.filter { $0.effectiveState == "Q" }.count
    }

    var queuedTaskCount: Int {
        activeJobs.reduce(0) { acc, job in
            guard job.effectiveState == "Q" || job.rawState == "B" else { return acc }
            if job.isArray {
                return acc + job.arrayQueuedCount
            }
            return acc + (job.effectiveState == "Q" ? 1 : 0)
        }
    }

    /// Dependency-held jobs (state == H)
    var heldJobCount: Int {
        activeJobs.filter { $0.effectiveState == "H" }.count
    }

    var heldTaskCount: Int {
        activeJobs.reduce(0) { acc, job in
            guard job.effectiveState == "H" else { return acc }
            return acc + max(job.totalArrayTaskCount, 1)
        }
    }

    /// Earliest estimated start date across jobs that actually still have queued tasks
    var earliestEstimatedStart: Date? {
        activeJobs
            .filter { $0.effectiveState == "Q" || ($0.rawState == "B" && $0.arrayQueuedCount > 0) }
            .compactMap { $0.estimatedStartDate }
            .filter { $0.timeIntervalSince(fetchedAt) > -300 }
            .min()
    }

    var gpuPoolSummaries: [GPUPoolSummary] {
        let modelOrder = ["H200", "H100", "A100", "L40S", "RP6000", "V100"]
        var grouped: [String: [GPUNodeItem]] = [:]
        for node in gpuNodes {
            let model = node.gpuModel.isEmpty ? "Other" : node.gpuModel
            grouped[model, default: []].append(node)
        }
        let sortedModels = grouped.keys.sorted { a, b in
            let ia = modelOrder.firstIndex(of: a) ?? 999
            let ib = modelOrder.firstIndex(of: b) ?? 999
            if ia != ib { return ia < ib }
            return a < b
        }
        return sortedModels.compactMap { model in
            guard let nodes = grouped[model] else { return nil }
            var total2h = 0
            var free2h = 0
            var offline2h = 0
            var total12h = 0
            var free12h = 0
            var offline12h = 0

            for n in nodes {
                let isDown = n.isOfflineOrReserved
                if isDown {
                    offline2h += n.ngpusTotal
                } else {
                    total2h += n.ngpusTotal
                    free2h += n.freeAllocatableGPUs
                }

                if n.isPublic12hPool {
                    if isDown {
                        offline12h += n.ngpusTotal
                    } else {
                        total12h += n.ngpusTotal
                        free12h += n.freeAllocatableGPUs
                    }
                }
            }

            return GPUPoolSummary(
                gpuModel: model,
                free2h: free2h,
                total2h: total2h,
                offlineOrResv2h: offline2h,
                free12h: free12h,
                total12h: total12h,
                offlineOrResv12h: offline12h,
                isLegacyFP16Only: model == "V100"
            )
        }
    }

    var h200Summary: GPUPoolSummary? {
        gpuPoolSummaries.first { $0.gpuModel == "H200" }
    }

    var bestAlternativeModernPool: GPUPoolSummary? {
        gpuPoolSummaries
            .filter { !$0.isLegacyFP16Only && $0.gpuModel != "H200" && $0.free2h > 0 }
            .max { a, b in
                if a.free2h != b.free2h { return a.free2h < b.free2h }
                return a.free12h < b.free12h
            }
    }

    var modernFree2hGPUs: Int {
        gpuPoolSummaries.filter { !$0.isLegacyFP16Only }.reduce(0) { $0 + $1.free2h }
    }

    var modernFree12hGPUs: Int {
        gpuPoolSummaries.filter { !$0.isLegacyFP16Only }.reduce(0) { $0 + $1.free12h }
    }

    /// Synthesizes a valid `#PBS -l` resource snippet aligned with `unsw-katana-hpc` rules and live pool availability.
    func recommendedPBSSnippet(fairshare: FairshareSummary? = nil) -> String {
        let h200_12h = h200Summary?.free12h ?? 0
        let h200_2h = h200Summary?.free2h ?? 0
        let isHeavyLoad = fairshare?.loadTier == .heavy

        if h200_12h > 0 && !isHeavyLoad {
            return """
            #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=H200
            #PBS -l walltime=12:00:00
            """
        } else if h200_2h > 0 {
            return """
            #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=H200
            #PBS -l walltime=02:00:00
            """
        } else if let alt = bestAlternativeModernPool {
            let wall = (alt.free12h > 0 && !isHeavyLoad) ? "12:00:00" : (isHeavyLoad ? "00:45:00" : "02:00:00")
            return """
            #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=\(alt.gpuModel)
            #PBS -l walltime=\(wall)
            """
        } else {
            let wall = isHeavyLoad ? "00:45:00" : "02:00:00"
            return """
            #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=H200
            #PBS -l walltime=\(wall)
            """
        }
    }
}

// MARK: - Job & Subjob Models

struct PBSJobItem: Codable, Sendable, Identifiable, Equatable {
    var id: String                  // e.g. "1000001[]" or "1000002"
    var fullId: String              // e.g. "1000001[].pbs-server"
    var jobName: String
    var queue: String
    var rawState: String            // R, Q, H, B, E, F
    var holdTypes: String           // n, s, u, o
    var isArray: Bool
    var arrayIndicesSubmitted: String?   // e.g. "0-1"
    var arrayIndicesRemaining: String?
    var arrayQueuedCount: Int
    var arrayRunningCount: Int
    var arrayExitingCount: Int
    var arrayExpiredCount: Int
    var totalArrayTaskCount: Int

    var ncpus: Int
    var ngpus: Int
    var memRequested: String        // e.g. "64gb"
    var gpuModelRequested: String?  // e.g. "H200" or "Modern (>=62G)" or "Any"
    var walltimeRequested: String   // e.g. "02:00:00"
    var walltimeUsed: String?       // e.g. "00:23:08"

    var createdTimeEpoch: Double?
    var startTimeEpoch: Double?
    var finishedTimeEpoch: Double?
    var eligibleTime: String?       // e.g. "00:17:28"

    var estimatedStartEpoch: Double?
    var estimatedStartRaw: String?
    var estimatedNode: String?      // e.g. "k100"
    var execNode: String?           // e.g. "k096"

    var comment: String?
    var dependRaw: String?
    var upstreamDependencies: [DependencyEdge]
    var workdir: String?
    var outputPath: String?
    var exitStatus: Int?
    var fsUsage: Int? = nil         // OpenPBS resources_used.fs_usage (= minutes * ncpus)
    var cpuPercent: Int?
    var maxGpuMemoryUsed: String?   // e.g. "17.52GB"
    var avgGpuUtilization: String?  // e.g. "70%"

    var subjobs: [PBSSubjobItem]

    /// True state accounting for OpenPBS hold_types & array begun states
    var effectiveState: String {
        if rawState == "B" {
            return arrayRunningCount > 0 ? "R" : "Q"
        }
        if holdTypes.contains("s") || holdTypes.contains("u") || holdTypes.contains("o") {
            if rawState == "Q" || rawState == "H" {
                return "H"
            }
        }
        return rawState
    }

    /// Requested GPU model for display; the collector's generic labels are localized here.
    var gpuModelLabel: String {
        switch gpuModelRequested {
        case nil: return "GPU"
        case "现代卡(无V100)": return String(localized: "现代卡(无V100)")
        case "任意GPU": return String(localized: "任意GPU")
        case let model?: return model
        }
    }

    var estimatedStartDate: Date? {
        guard let ts = estimatedStartEpoch, ts > 0 else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    var startDate: Date? {
        guard let ts = startTimeEpoch, ts > 0 else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    var finishedDate: Date? {
        guard let ts = finishedTimeEpoch, ts > 0 else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    var walltimeRequestedSeconds: Double {
        TimeFormatting.parseHMS(walltimeRequested)
    }

    func walltimeUsedSeconds(referenceDate: Date = Date()) -> Double? {
        // For active array jobs, track currently running shards rather than already-finished earlier waves
        if isArray && effectiveState == "R" {
            let runningElapsed = subjobs
                .filter { $0.state == "R" }
                .compactMap { $0.elapsedSeconds(now: referenceDate) }
            if let subMax = runningElapsed.max(), subMax > 0 {
                return min(subMax, max(walltimeRequestedSeconds, subMax))
            }
        }
        if let used = walltimeUsed {
            let s = TimeFormatting.parseHMS(used)
            if s > 0 { return s }
        }
        // Fallback for active jobs before PBS flushes resources_used.walltime
        if effectiveState == "R" {
            if let subMax = subjobs.compactMap({ $0.elapsedSeconds(now: referenceDate) }).max(), subMax > 0 {
                return min(subMax, max(walltimeRequestedSeconds, subMax))
            }
            if let st = startDate {
                return max(referenceDate.timeIntervalSince(st), 0)
            }
        }
        return nil
    }

    var walltimeUsedSeconds: Double? {
        walltimeUsedSeconds(referenceDate: Date())
    }

    func walltimeProgress(referenceDate: Date = Date()) -> Double? {
        let req = walltimeRequestedSeconds
        guard req > 0, let used = walltimeUsedSeconds(referenceDate: referenceDate) else { return nil }
        return min(max(used / req, 0.0), 1.0)
    }

    var walltimeProgress: Double? {
        walltimeProgress(referenceDate: Date())
    }

    var shortNumericId: String {
        id.replacingOccurrences(of: "[]", with: "")
    }

    var numericJobIdValue: Int {
        Int(shortNumericId) ?? Int.max
    }

    var displayIdBadge: String {
        if isArray, let range = arrayIndicesSubmitted, !range.isEmpty {
            return "\(shortNumericId)[\(range)]"
        }
        return id
    }

    // MARK: Fairshare & Formula Priority Metrics

    /// Real or live-accrued fairshare usage (`fs_usage = floor(minutes) * ncpus`) across standalone or array tasks.
    func liveFsUsage(referenceDate: Date = Date()) -> Int {
        if isArray && !subjobs.isEmpty {
            return subjobs.reduce(0) { $0 + $1.liveFsUsage(ncpus: ncpus, now: referenceDate) }
        }
        if let reported = fsUsage {
            return reported
        }
        if effectiveState == "R" || effectiveState == "F" {
            let elapsed = walltimeUsedSeconds(referenceDate: referenceDate) ?? 0
            return Int(floor(elapsed / 60.0)) * max(ncpus, 1)
        }
        return 0
    }

    var liveFsUsage: Int {
        liveFsUsage(referenceDate: Date())
    }

    /// Upper-bound `fs_usage` if all tasks in this job run for their full requested walltime.
    var maxPossibleFsUsage: Int {
        let perTaskMinutes = Int(floor(walltimeRequestedSeconds / 60.0))
        return perTaskMinutes * max(ncpus, 1) * max(totalArrayTaskCount, 1)
    }

    /// Current `fs_usage` burn rate (points per hour) contributed by running tasks in this job.
    var runningBurnRatePerHour: Int {
        let runningTasks = isArray ? arrayRunningCount : (effectiveState == "R" ? 1 : 0)
        return max(runningTasks, 0) * max(ncpus, 1) * 60
    }

    /// Requested memory in GiB for OpenPBS `job_sort_formula` (`mem / 524288kb = 2 * GiB`).
    var requestedMemoryGB: Double {
        FairshareFormatting.parseMemoryGB(memRequested)
    }

    /// Static resource component of Katana `job_sort_formula`: `16 * ncpus + 2 * mem(GB)`.
    var formulaBaseResourceBonus: Int {
        let perTask = Double(max(ncpus, 1)) * 16.0 + requestedMemoryGB * 2.0
        return Int(perTask.rounded())
    }

    /// Dynamic queue wait component of Katana `job_sort_formula`: `eligible_time(s) / 30`.
    var formulaEligibleWaitBonus: Int {
        guard let elig = eligibleTime else { return 0 }
        return Int((TimeFormatting.parseHMS(elig) / 30.0).rounded())
    }

    /// Known deterministic bonus in `job_sort_formula` (excluding server-private `5000 * fairshare_factor`).
    var formulaKnownBonus: Int {
        formulaBaseResourceBonus + formulaEligibleWaitBonus
    }

    /// Actionable hint when a finished GPU job requested >=8 CPUs while using <=3.2 cores.
    var overAllocatedCPUHint: String? {
        guard effectiveState == "F",
              ngpus > 0,
              ncpus >= 8,
              liveFsUsage >= 120,
              let pct = cpuPercent,
              pct > 0,
              pct <= 320 else {
            return nil
        }
        let savePct = max(Int((100.0 - 400.0 / Double(ncpus)).rounded()), 25)
        return String(localized: "CPU 峰值仅 \(pct)% · 改设 ncpus=4 可省约 \(savePct)% 公平分")
    }

    var localizedReason: String? {
        guard let c = comment?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else {
            return nil
        }
        if c.contains("Insufficient amount of resource: ngpus") {
            return String(localized: "目标显卡满载排队中（等待空闲 GPU 释放）")
        }
        if c.contains("Insufficient amount of resource: mem") {
            return String(localized: "目标节点可用内存不足")
        }
        if c.contains("Insufficient amount of resource: ncpus") {
            return String(localized: "目标节点可用 CPU 核数不足")
        }
        if c.contains("max_run_res") {
            return String(localized: "已达单用户最高并发上限（16 张 GPU）")
        }
        if c.contains("Dependency") || effectiveState == "H" {
            return String(localized: "等待前序接力棒或上游阶段解锁")
        }
        if c == "Job held" {
            return String(localized: "依赖锁挂起中，等待上游任务触发")
        }
        return c
    }
}

struct DependencyEdge: Codable, Sendable, Equatable, Hashable {
    var relation: String     // "afterany", "afterok", "afternotok"
    var targetJobId: String  // normalized short ID e.g. "1000001[]"
}

struct PBSSubjobItem: Codable, Sendable, Identifiable, Equatable {
    var id: String                  // e.g. "1000001[0]"
    var index: Int
    var state: String               // R, Q, H, F, E
    var execNode: String?
    var walltimeUsed: String?
    var fsUsage: Int? = nil
    var startTimeEpoch: Double?
    var exitStatus: Int?
    var comment: String?

    func elapsedSeconds(now: Date) -> Double? {
        if let used = walltimeUsed {
            let s = TimeFormatting.parseHMS(used)
            if s > 0 { return s }
        }
        if state == "R", let st = startTimeEpoch, st > 0 {
            return max(now.timeIntervalSince1970 - st, 0)
        }
        return nil
    }

    func liveFsUsage(ncpus: Int, now: Date = Date()) -> Int {
        if let reported = fsUsage {
            return reported
        }
        if state == "R", let elapsed = elapsedSeconds(now: now), elapsed > 0 {
            return Int(floor(elapsed / 60.0)) * max(ncpus, 1)
        }
        if state == "F", let used = walltimeUsed {
            return Int(floor(TimeFormatting.parseHMS(used) / 60.0)) * max(ncpus, 1)
        }
        return 0
    }
}

// MARK: - Dependency Pipeline Grouping

struct JobPipeline: Identifiable, Sendable, Equatable {
    var id: String
    var title: String
    var nodes: [PipelineNode]

    var leadJob: PBSJobItem {
        nodes.first(where: { $0.job.effectiveState == "R" })?.job
            ?? nodes.first(where: { $0.job.effectiveState == "Q" })?.job
            ?? nodes[0].job
    }

    var totalTasks: Int {
        nodes.reduce(0) { $0 + max($1.job.totalArrayTaskCount, 1) }
    }
}

struct PipelineNode: Identifiable, Sendable, Equatable {
    var id: String { job.id }
    var job: PBSJobItem
    var incomingRelation: String?   // nil for root, "afterany" (换棒接力), "afterok" (收敛解锁)
}

enum PipelineBuilder {
    private static func numericId(_ idStr: String) -> Int {
        Int(idStr.replacingOccurrences(of: "[]", with: "")) ?? Int.max
    }

    static func buildPipelines(from jobs: [PBSJobItem]) -> [JobPipeline] {
        guard !jobs.isEmpty else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        let byNumeric = Dictionary(uniqueKeysWithValues: jobs.map { ($0.shortNumericId, $0.id) })

        // Map parent -> [(childId, relation)]
        var childrenMap: [String: [(String, String)]] = [:]
        var hasActiveParent: Set<String> = []

        for job in jobs {
            for edge in job.upstreamDependencies {
                let normTarget = byId[edge.targetJobId] != nil
                    ? edge.targetJobId
                    : (byNumeric[edge.targetJobId.replacingOccurrences(of: "[]", with: "")] ?? edge.targetJobId)
                if byId[normTarget] != nil {
                    childrenMap[normTarget, default: []].append((job.id, edge.relation))
                    hasActiveParent.insert(job.id)
                }
            }
        }

        // Roots are jobs whose upstream parent is not among activeJobs (numeric sort prevents 10M ID rollover bugs)
        let roots = jobs.filter { !hasActiveParent.contains($0.id) }.sorted { a, b in
            let rankA = stateSortRank(a.effectiveState)
            let rankB = stateSortRank(b.effectiveState)
            if rankA != rankB { return rankA < rankB }
            return a.numericJobIdValue < b.numericJobIdValue
        }

        var visited: Set<String> = []
        var pipelines: [JobPipeline] = []
        var branchQueue: [(startId: String, incomingRelation: String?)] = roots.map { ($0.id, nil) }

        while !branchQueue.isEmpty {
            let seed = branchQueue.removeFirst()
            guard !visited.contains(seed.startId) else { continue }

            var chain: [PipelineNode] = []
            var currentOpt: (id: String, rel: String?)? = (id: seed.startId, rel: seed.incomingRelation)

            while let curr = currentOpt {
                guard !visited.contains(curr.id), let job = byId[curr.id] else { break }
                visited.insert(curr.id)
                chain.append(PipelineNode(job: job, incomingRelation: curr.rel))

                let kids = (childrenMap[curr.id] ?? [])
                    .filter { !visited.contains($0.0) }
                    .sorted { numericId($0.0) < numericId($1.0) }

                if let primary = kids.first {
                    currentOpt = (primary.0, primary.1)
                    // Forked parallel branches become distinct pipelines instead of flattening into a false single chain
                    for extra in kids.dropFirst() {
                        branchQueue.append((extra.0, extra.1))
                    }
                } else {
                    currentOpt = nil
                }
            }

            if !chain.isEmpty {
                let title = derivePipelineTitle(from: chain.map(\.job.jobName))
                pipelines.append(JobPipeline(id: chain[0].job.id, title: title, nodes: chain))
            }
        }

        // Catch any cycles or orphans
        for job in jobs.sorted(by: { $0.numericJobIdValue < $1.numericJobIdValue }) where !visited.contains(job.id) {
            visited.insert(job.id)
            pipelines.append(
                JobPipeline(
                    id: job.id,
                    title: job.jobName,
                    nodes: [PipelineNode(job: job, incomingRelation: nil)]
                )
            )
        }

        return pipelines
    }

    private static func stateSortRank(_ s: String) -> Int {
        switch s {
        case "R", "B": return 0
        case "Q": return 1
        case "E": return 2
        case "H": return 3
        default: return 4
        }
    }

    private static func derivePipelineTitle(from names: [String]) -> String {
        guard let first = names.first else { return String(localized: "未命名作业") }
        guard names.count > 1 else { return first }
        let splitTokens = names.map { $0.split(separator: "_").map(String.init) }
        var commonTokens: [String] = []
        if let firstTokens = splitTokens.first {
            for (idx, tok) in firstTokens.enumerated() {
                if splitTokens.dropFirst().allSatisfy({ idx < $0.count && $0[idx] == tok }) {
                    commonTokens.append(tok)
                } else {
                    break
                }
            }
        }
        let prefix = commonTokens.joined(separator: "_")
        if !prefix.isEmpty {
            return String(localized: "\(prefix) 管线 (\(names.count) 棒)")
        }
        return String(localized: "\(first) 等 (\(names.count) 棒)")
    }
}

// MARK: - GPU Node & Pool Models

struct GPUNodeItem: Codable, Sendable, Identifiable, Equatable {
    var id: String { name }
    var name: String            // e.g. "k201"
    var state: String           // e.g. "free", "job-busy", "offline,resv"
    var ownerGroup: String      // e.g. "general", "eng", "mwac"
    var gpuModel: String        // e.g. "H200"
    var ngpusUsed: Int
    var ngpusTotal: Int
    var ncpusUsed: Int
    var ncpusTotal: Int
    var memUsedBytes: Int64
    var memTotalBytes: Int64
    var cpuPerGpuBin: Int?
    var memPerGpuBin: Int?
    var runningJobCount: Int

    var isPublic12hPool: Bool {
        ownerGroup.lowercased() == "general"
    }

    var isOfflineOrReserved: Bool {
        let s = state.lowercased()
        return s.contains("offline")
            || s.contains("down")
            || s.contains("resv")
            || s.contains("job-exclusive")
            || s.contains("stale")
            || s.contains("provisioning")
    }

    /// Free GPUs that actually have sufficient free host CPUs (>=4) and RAM (>=31 GiB) to start a standard job.
    var freeAllocatableGPUs: Int {
        guard !isOfflineOrReserved else { return 0 }
        let rawFreeGPUs = max(ngpusTotal - ngpusUsed, 0)
        guard rawFreeGPUs > 0 else { return 0 }
        let freeCPUs = max(ncpusTotal - ncpusUsed, 0)
        let freeMemBytes = max(memTotalBytes - memUsedBytes, 0)
        let maxByCPU = freeCPUs / 4
        let maxByMem = Int(freeMemBytes / 33_285_996_544) // 31 GiB
        return min(rawFreeGPUs, maxByCPU, maxByMem)
    }
}

struct GPUPoolSummary: Sendable, Identifiable, Equatable {
    var id: String { gpuModel }
    var gpuModel: String
    var free2h: Int
    var total2h: Int
    var offlineOrResv2h: Int
    var free12h: Int
    var total12h: Int
    var offlineOrResv12h: Int
    var isLegacyFP16Only: Bool

    var utilization2h: Double {
        guard total2h > 0 else { return 0 }
        return Double(max(total2h - free2h, 0)) / Double(total2h)
    }

    var utilization12h: Double {
        guard total12h > 0 else { return 0 }
        return Double(max(total12h - free12h, 0)) / Double(total12h)
    }
}

// MARK: - Queue & Storage & Logs

struct QueueSummary: Codable, Sendable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var priority: Int
    var running: Int
    var queued: Int
    var held: Int
    var total: Int
    var assignedNodes: Int
    var isUserFacultyQueue: Bool
}

struct StorageQuota: Codable, Sendable, Identifiable, Equatable {
    var id: String { mountPath }
    var label: String           // e.g. "Scratch 工作区" / "Home 主目录"
    var mountPath: String
    var usedBytes: Int64
    var totalBytes: Int64

    var usedGB: Double {
        Double(usedBytes) / 1_073_741_824.0
    }

    var totalGB: Double {
        Double(totalBytes) / 1_073_741_824.0
    }

    /// "Scratch 工作区 (128G 上限)" → "Scratch"; path and limit go in tooltips.
    var shortLabel: String {
        label.split(separator: " ").first.map(String.init) ?? label
    }

    var fractionUsed: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0.0), 1.0)
    }
}

struct LogFileEntry: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { path }
    var name: String
    var path: String
    var projectName: String
    var sizeBytes: Int64
    var modifiedEpoch: Double
}

// MARK: - Time & Formatting Helpers

enum TimeFormatting {
    static func parseHMS(_ str: String) -> Double {
        let parts = str.trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0) }
        if parts.count == 3 {
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        } else if parts.count == 2 {
            return parts[0] * 3600 + parts[1] * 60
        }
        return 0
    }

    static func formatHMS(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded()), 0)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    static func formatCountdown(to target: Date, from now: Date = Date()) -> String {
        let diff = Int(target.timeIntervalSince(now))
        if diff <= 0 {
            return String(localized: "即将启动 / 等待调度刷新")
        }
        let h = diff / 3600
        let m = (diff % 3600) / 60
        if h > 0 {
            return String(localized: "约 \(h)h \(m)m 后")
        }
        return String(localized: "约 \(max(m, 1))m 后")
    }

    static func formatClock(_ date: Date) -> String {
        let fmt = DateFormatter()
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            fmt.dateFormat = "HH:mm"
            return String(localized: "今日 \(fmt.string(from: date))")
        } else if cal.isDateInTomorrow(date) {
            fmt.dateFormat = "HH:mm"
            return String(localized: "明日 \(fmt.string(from: date))")
        } else {
            fmt.dateFormat = "MM-dd HH:mm"
            return fmt.string(from: date)
        }
    }

    static func formatShortClock(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: date)
    }
}

// MARK: - Fairshare Ledger & Summary Models

enum FairshareLoadTier: String, Codable, Sendable, Equatable {
    case light      // < 2,400 decayed pts (< 10 4-core GPU-hours)
    case moderate   // 2,400 ..< 12,000 decayed pts (10–50 4-core GPU-hours)
    case heavy      // >= 12,000 decayed pts (>= 50 4-core GPU-hours)

    var label: String {
        switch self {
        case .light: return String(localized: "充沛")
        case .moderate: return String(localized: "正常")
        case .heavy: return String(localized: "偏紧")
        }
    }
}

struct FairshareLedgerEntry: Codable, Sendable, Equatable, Identifiable {
    var id: String { "\(username):\(jobId)" }
    var username: String
    var jobId: String
    var jobName: String
    var finishedEpoch: Double
    var fsUsage: Int
    var ncpus: Int
    var ngpus: Int
    var totalTasks: Int
}

struct FairshareSummary: Sendable, Equatable {
    static let windowSeconds: Double = 14.0 * 86_400.0
    static let halfLifeSeconds: Double = 3.5 * 86_400.0   // 84h half-life -> 6.25% residual at 14d

    /// Finished jobs within the past 24h plus live usage of running jobs
    var usage24h: Int
    /// Live usage accrued so far by currently running (R) jobs
    var activeRunningUsage: Int
    /// Current burn rate (points/hour) from running tasks
    var burnRatePerHour: Int
    /// Exponentially decayed 14-day personal load
    var decayedLoad14d: Int
    /// Number of finished job entries stored in the 14-day local ledger for this user
    var archivedJobCount14d: Int

    /// Equivalent hours of a standard `ncpus=4` GPU job (`240` fs_usage/hour)
    var equivalentFourCoreGPUHours24h: Double {
        Double(usage24h) / 240.0
    }

    var loadTier: FairshareLoadTier {
        if decayedLoad14d < 2_400 {
            return .light
        } else if decayedLoad14d < 12_000 {
            return .moderate
        } else {
            return .heavy
        }
    }

    static func compute(snapshot: ClusterSnapshot, ledger: [FairshareLedgerEntry]) -> FairshareSummary {
        let refEpoch = snapshot.fetchedAt.timeIntervalSince1970
        let activeIds = Set(snapshot.activeJobs.map(\.id))

        let activeRunning = snapshot.activeJobs.reduce(0) { acc, job in
            guard job.effectiveState == "R" || job.arrayRunningCount > 0 else { return acc }
            return acc + job.liveFsUsage(referenceDate: snapshot.fetchedAt)
        }
        let burnRate = snapshot.activeJobs.reduce(0) { $0 + $1.runningBurnRatePerHour }

        // Merge ledger entries for this user with any recentFinishedJobs in the snapshot
        var byJobId: [String: (epoch: Double, fsUsage: Int)] = [:]
        for entry in ledger where entry.username == snapshot.username && !activeIds.contains(entry.jobId) {
            let age = refEpoch - entry.finishedEpoch
            if age <= windowSeconds {
                byJobId[entry.jobId] = (entry.finishedEpoch, entry.fsUsage)
            }
        }
        for fin in snapshot.recentFinishedJobs where !activeIds.contains(fin.id) {
            let ep = fin.finishedTimeEpoch ?? refEpoch
            if (refEpoch - ep) <= windowSeconds {
                let usage = fin.liveFsUsage(referenceDate: snapshot.fetchedAt)
                if let existing = byJobId[fin.id] {
                    byJobId[fin.id] = (ep, max(existing.fsUsage, usage))
                } else {
                    byJobId[fin.id] = (ep, usage)
                }
            }
        }

        var finished24h = 0
        var decayedSum = Double(activeRunning)
        for (_, record) in byJobId {
            let age = max(refEpoch - record.epoch, 0)
            if age <= 86_400.0 {
                finished24h += record.fsUsage
            }
            let weight = pow(0.5, age / halfLifeSeconds)
            decayedSum += Double(record.fsUsage) * weight
        }

        return FairshareSummary(
            usage24h: finished24h + activeRunning,
            activeRunningUsage: activeRunning,
            burnRatePerHour: burnRate,
            decayedLoad14d: Int(decayedSum.rounded()),
            archivedJobCount14d: byJobId.count
        )
    }
}

enum FairshareFormatting {
    private static let intFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        return f
    }()

    static func formatPoints(_ value: Int) -> String {
        intFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func parseMemoryGB(_ raw: String) -> Double {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasSuffix("tb"), let v = Double(s.dropLast(2)) { return v * 1024.0 }
        if s.hasSuffix("gb"), let v = Double(s.dropLast(2)) { return v }
        if s.hasSuffix("mb"), let v = Double(s.dropLast(2)) { return v / 1024.0 }
        if s.hasSuffix("kb"), let v = Double(s.dropLast(2)) { return v / 1_048_576.0 }
        if s.hasSuffix("b"), let v = Double(s.dropLast(1)) { return v / 1_073_741_824.0 }
        return Double(s) ?? 0
    }
}
