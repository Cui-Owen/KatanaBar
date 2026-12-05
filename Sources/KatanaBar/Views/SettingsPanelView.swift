import SwiftUI

/// Settings, pushed inside the menu bar panel. Rows follow the grouped-form look
/// of System Settings, sized for the narrow panel. Changes apply immediately.
struct SettingsPanelView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var winStore: WinGPUStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "连接")
                InsetGroup {
                    row {
                        Text("SSH 主机别名")
                        Spacer()
                        TextField(String(localized: "SSH 主机别名"), text: $settings.sshHostAlias, prompt: Text(verbatim: "katana"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.system(size: 12, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                            .frame(width: 112)
                    }
                    Divider()
                    row {
                        Text("自动刷新")
                        Spacer()
                        Menu {
                            ForEach(Self.intervals, id: \.seconds) { option in
                                Button {
                                    settings.refreshIntervalSeconds = option.seconds
                                } label: {
                                    if settings.refreshIntervalSeconds == option.seconds {
                                        Label(option.title, systemImage: "checkmark")
                                    } else {
                                        Text(option.title)
                                    }
                                }
                            }
                        } label: {
                            Text(Self.intervals.first { $0.seconds == settings.refreshIntervalSeconds }?.title
                                 ?? Self.intervals[1].title)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.visible)
                        .tint(.secondary)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityLabel(String(localized: "自动刷新"))
                    }
                    Divider()
                    toggleRow(
                        "连接复用",
                        detail: "SSH ControlMaster，刷新更快",
                        isOn: $settings.useSSHControlMaster
                    )
                }

                SectionHeader(title: "本地服务器")
                    .padding(.top, Metrics.sectionGap)
                InsetGroup {
                    toggleRow(
                        "显示本地 GPU 服务器",
                        detail: "在同一面板查看本地显卡进程与队列排序",
                        isOn: $settings.winGPUEnabled
                    )
                    if settings.winGPUEnabled {
                        Divider()
                        row {
                            Text("本地主机别名")
                            Spacer()
                            TextField(String(localized: "本地主机别名"), text: $settings.winGPUHostAlias, prompt: Text(verbatim: "win-gpu"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .font(.system(size: 12, design: .monospaced))
                                .multilineTextAlignment(.trailing)
                                .frame(width: 112)
                        }
                        Divider()
                        row {
                            Text("队列脚本 (wgq)")
                            Spacer()
                            if winStore.snapshot?.wgqInstalled == true {
                                Text("已就绪")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            QuietButton(
                                title: winStore.snapshot?.wgqInstalled == true ? "同步更新" : "部署至远端",
                                systemImage: "arrow.down.circle"
                            ) {
                                Task { await winStore.installPlugin() }
                            }
                            .disabled(winStore.isMutatingQueue)
                        }
                    }
                }

                SectionHeader(title: "菜单栏显示")
                    .padding(.top, Metrics.sectionGap)
                InsetGroup {
                    ForEach(Array(MenuBarDisplayStyle.allCases.enumerated()), id: \.element.id) { idx, style in
                        if idx > 0 { Divider() }
                        Button {
                            settings.menuBarStyle = style
                        } label: {
                            row {
                                Text(style.label)
                                Spacer()
                                if settings.menuBarStyle == style {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(settings.menuBarStyle == style ? .isSelected : [])
                    }
                }

                SectionHeader(title: "通知")
                    .padding(.top, Metrics.sectionGap)
                InsetGroup {
                    toggleRow(
                        "作业状态通知",
                        detail: "上卡开跑、完成、换棒 (75) 与异常退出",
                        isOn: $settings.notificationsEnabled
                    )
                }

                Text("KatanaBar 只通过一次只读 SSH 请求读取集群状态，不会在 $HOME 或 /srv/scratch 写入任何文件。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
                    .padding(.top, 10)
            }
            .padding(.horizontal, Metrics.edge)
            .padding(.vertical, 12)
        }
    }

    private static let intervals: [(seconds: Int, title: String)] = [
        (30, String(localized: "每 30 秒")),
        (60, String(localized: "每 60 秒")),
        (90, String(localized: "每 90 秒")),
        (180, String(localized: "每 3 分钟")),
        (0, String(localized: "仅手动")),
    ]

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
        }
        .font(.system(size: 13))
        .frame(minHeight: Metrics.rowHeight + 4)
    }

    private func toggleRow(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: isOn) { Text(title) }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .padding(.vertical, 7)
    }
}
