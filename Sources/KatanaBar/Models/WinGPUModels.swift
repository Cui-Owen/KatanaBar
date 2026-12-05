import Foundation

struct WinGPUSnapshot: Codable, Sendable, Equatable {
    var fetchedAt: Date
    var hostname: String
    var wgqInstalled: Bool
    var gpus: [LocalGPUDevice]
    var cpuCores: Int
    var load1m: Double
    var memUsedMiB: Int
    var memTotalMiB: Int
    var diskUsedBytes: Int64
    var diskTotalBytes: Int64
    var queueTasks: [WinGPUTask]
    var unmanagedProcesses: [WinGPUProcess]

    var primaryGPU: LocalGPUDevice? { gpus.first }

    var runningQueueTasks: [WinGPUTask] {
        queueTasks.filter { $0.state == "R" }
    }

    var pendingQueueTasks: [WinGPUTask] {
        queueTasks.filter { $0.state == "Q" || $0.state == "H" }
    }

    var finishedQueueTasks: [WinGPUTask] {
        queueTasks
            .filter { $0.state == "F" }
            .sorted { ($0.finishedAtEpoch ?? 0) > ($1.finishedAtEpoch ?? 0) }
    }

    var activeRunningCount: Int {
        runningQueueTasks.count + unmanagedProcesses.count
    }

    var queuedCount: Int {
        queueTasks.filter { $0.state == "Q" }.count
    }

    var heldCount: Int {
        queueTasks.filter { $0.state == "H" }.count
    }

    var memUsedGB: Double { Double(memUsedMiB) / 1024.0 }
    var memTotalGB: Double { Double(memTotalMiB) / 1024.0 }
    var diskUsedGB: Double { Double(diskUsedBytes) / 1_073_741_824.0 }
    var diskTotalGB: Double { Double(diskTotalBytes) / 1_073_741_824.0 }
    var diskFraction: Double {
        guard diskTotalBytes > 0 else { return 0 }
        return min(max(Double(diskUsedBytes) / Double(diskTotalBytes), 0), 1)
    }
}

struct LocalGPUDevice: Codable, Sendable, Identifiable, Equatable {
    var id: Int { index }
    var index: Int
    var name: String
    var utilizationPercent: Int
    var memoryUsedMiB: Int
    var memoryTotalMiB: Int
    var temperatureC: Int
    var powerDrawW: Double
    var powerLimitW: Double

    var shortName: String {
        name
            .replacingOccurrences(of: "NVIDIA GeForce ", with: "")
            .replacingOccurrences(of: "NVIDIA ", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    var vramUsedGB: Double { Double(memoryUsedMiB) / 1024.0 }
    var vramTotalGB: Double { Double(memoryTotalMiB) / 1024.0 }
    var vramFraction: Double {
        guard memoryTotalMiB > 0 else { return 0 }
        return min(max(Double(memoryUsedMiB) / Double(memoryTotalMiB), 0), 1)
    }
}

struct WinGPUTask: Codable, Sendable, Identifiable, Equatable {
    var id: Int
    var name: String
    var command: String
    var workdir: String
    var state: String           // "R", "Q", "H", "F"
    var queuePosition: Int?     // 1-based position among pending ("Q" / "H") tasks
    var createdAtEpoch: Double
    var startedAtEpoch: Double?
    var finishedAtEpoch: Double?
    var pid: Int?
    var exitStatus: Int?
    var logPath: String
    var gpuMemoryMiB: Int?

    func elapsedSeconds(at referenceDate: Date = Date()) -> Double? {
        guard let st = startedAtEpoch, st > 0 else { return nil }
        if let fin = finishedAtEpoch, fin >= st {
            return fin - st
        }
        if state == "R" {
            return max(referenceDate.timeIntervalSince1970 - st, 0)
        }
        return nil
    }

    var elapsedSeconds: Double? {
        elapsedSeconds(at: Date())
    }

    var finishedDate: Date? {
        guard let fin = finishedAtEpoch, fin > 0 else { return nil }
        return Date(timeIntervalSince1970: fin)
    }

    var shortWorkdir: String {
        if workdir.isEmpty { return "~" }
        let parts = workdir.split(separator: "/")
        if parts.count >= 2 {
            return parts.suffix(2).joined(separator: "/")
        }
        return workdir
    }
}

struct WinGPUProcess: Codable, Sendable, Identifiable, Equatable {
    var id: Int { pid }
    var pid: Int
    var name: String
    var command: String
    var workdir: String?
    var elapsedSeconds: Int
    var cpuPercent: Double
    var gpuMemoryMiB: Int?

    var vramLabel: String? {
        guard let mib = gpuMemoryMiB, mib > 0 else { return nil }
        if mib >= 1024 {
            return String(format: "%.1f GB", Double(mib) / 1024.0)
        }
        return "\(mib) MB"
    }
}
