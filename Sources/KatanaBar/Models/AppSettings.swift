import Foundation

enum MenuBarDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    case compactWithETA = "compact_eta"
    case countsOnly = "counts_only"
    case includeH200 = "include_h200"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compactWithETA:
            return String(localized: "任务数 + 最早预计开跑时间")
        case .countsOnly:
            return String(localized: "仅显示任务计数 (R / Q / H)")
        case .includeH200:
            return String(localized: "任务数 + H200 实时空闲数")
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var sshHostAlias: String {
        didSet { UserDefaults.standard.set(sshHostAlias, forKey: "sshHostAlias") }
    }

    @Published var refreshIntervalSeconds: Int {
        didSet { UserDefaults.standard.set(refreshIntervalSeconds, forKey: "refreshIntervalSeconds") }
    }

    @Published var menuBarStyle: MenuBarDisplayStyle {
        didSet { UserDefaults.standard.set(menuBarStyle.rawValue, forKey: "menuBarStyle") }
    }

    @Published var notificationsEnabled: Bool {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }

    @Published var useSSHControlMaster: Bool {
        didSet { UserDefaults.standard.set(useSSHControlMaster, forKey: "useSSHControlMaster") }
    }

    @Published var winGPUEnabled: Bool {
        didSet { UserDefaults.standard.set(winGPUEnabled, forKey: "winGPUEnabled") }
    }

    @Published var winGPUHostAlias: String {
        didSet { UserDefaults.standard.set(winGPUHostAlias, forKey: "winGPUHostAlias") }
    }

    init() {
        let defaults = UserDefaults.standard
        self.sshHostAlias = defaults.string(forKey: "sshHostAlias") ?? "katana"
        let savedInterval = defaults.integer(forKey: "refreshIntervalSeconds")
        self.refreshIntervalSeconds = savedInterval > 0 ? savedInterval : 60
        let rawStyle = defaults.string(forKey: "menuBarStyle") ?? MenuBarDisplayStyle.compactWithETA.rawValue
        self.menuBarStyle = MenuBarDisplayStyle(rawValue: rawStyle) ?? .compactWithETA
        if defaults.object(forKey: "notificationsEnabled") == nil {
            self.notificationsEnabled = true
        } else {
            self.notificationsEnabled = defaults.bool(forKey: "notificationsEnabled")
        }
        if defaults.object(forKey: "useSSHControlMaster") == nil {
            self.useSSHControlMaster = true
        } else {
            self.useSSHControlMaster = defaults.bool(forKey: "useSSHControlMaster")
        }
        if defaults.object(forKey: "winGPUEnabled") == nil {
            self.winGPUEnabled = false
        } else {
            self.winGPUEnabled = defaults.bool(forKey: "winGPUEnabled")
        }
        self.winGPUHostAlias = defaults.string(forKey: "winGPUHostAlias") ?? "win-gpu"
    }
}
