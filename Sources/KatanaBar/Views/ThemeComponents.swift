import AppKit
import SwiftUI

// MARK: - Palette & Metrics

extension Color {
    /// Official UNSW Yellow (#FFDC00), applied once as the app-wide tint (accent) on the popover root.
    static let unswYellow = Color(red: 1.0, green: 0.8627, blue: 0.0)

    /// Inset-group fill: slightly lighter than the popover material in Light,
    /// a faint lift in Dark — the System Settings / Control Center module look.
    static let groupFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.05)
            : NSColor(white: 1.0, alpha: 0.55)
    })

    static let groupStroke = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.07)
            : NSColor(white: 0.0, alpha: 0.05)
    })
}

enum Metrics {
    static let edge: CGFloat = 14        // popover side margin
    static let rowHeight: CGFloat = 28   // single-line list row
    static let sectionGap: CGFloat = 14  // space above a section header
}

// MARK: - Inset Group

struct InsetGroup<Content: View>: View {
    var horizontalPadding: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, horizontalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.groupFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.groupStroke, lineWidth: 0.5)
        )
    }
}

// MARK: - Section Header (sidebar-style small caps label)

struct SectionHeader: View {
    let title: LocalizedStringKey
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 2)
        .padding(.bottom, 2)
    }
}

// MARK: - Tab Switcher (quiet text tabs)

/// Anything shown in a `TabSwitcher`: a stable id plus a localized title.
protocol TitledOption: Hashable, Identifiable {
    var title: String { get }
}

struct TabSwitcher<Tab: TitledOption>: View {
    let tabs: [Tab]
    @Binding var selection: Tab

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let isOn = tab == selection
                Button {
                    selection = tab
                } label: {
                    Text(tab.title)
                        .font(.system(size: 12, weight: isOn ? .semibold : .regular))
                        .foregroundStyle(isOn ? .primary : .secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isOn ? Color.primary.opacity(0.08) : .clear)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}

// MARK: - Status Symbol (SF Symbols .circle.fill family)

struct StatusSymbol: View {
    let state: String
    var exitStatus: Int? = nil
    var size: CGFloat = 14

    private var config: (symbol: String, color: Color) {
        switch state {
        case "R", "B":
            return ("play.circle.fill", .green)
        case "Q":
            return ("clock.circle.fill", .blue)
        case "H":
            return ("pause.circle.fill", .gray)
        case "E":
            return ("ellipsis.circle.fill", .orange)
        case "F":
            if let code = exitStatus {
                if code == 0 { return ("checkmark.circle.fill", .green) }
                if code == 75 { return ("arrow.triangle.2.circlepath.circle.fill", .blue) }
                return ("xmark.circle.fill", .red)
            }
            return ("checkmark.circle.fill", .gray)
        default:
            return ("questionmark.circle.fill", .gray)
        }
    }

    var body: some View {
        let cfg = config
        Group {
            if cfg.color == .gray {
                // Neutral states: a solid gray disc vanishes into the vibrant
                // popover material, so let the system derive the layers.
                Image(systemName: cfg.symbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: cfg.symbol)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, cfg.color)
            }
        }
        .font(.system(size: size))
        .accessibilityLabel(StatusSymbol.label(for: state, exitStatus: exitStatus))
    }

    static func label(for state: String, exitStatus: Int?) -> String {
        switch state {
        case "R", "B": return String(localized: "运行中")
        case "Q": return String(localized: "排队中")
        case "H": return String(localized: "依赖挂起")
        case "E": return String(localized: "收尾中")
        case "F":
            guard let code = exitStatus else { return String(localized: "已结束") }
            if code == 0 { return String(localized: "完成") }
            if code == 75 { return String(localized: "限时换棒 (75)") }
            return String(localized: "退出码 \(code)")
        default: return state
        }
    }
}

// MARK: - Capacity Bar (native linear ProgressView; Gauge ignores tint on macOS)

struct CapacityBar: View {
    let fraction: Double
    var tint: Color = .unswYellow

    var body: some View {
        ProgressView(value: min(max(fraction, 0), 1))
            .progressViewStyle(.linear)
            .controlSize(.small)
            .tint(tint)
    }
}

// MARK: - Quiet Text Button (footer / inline actions)

struct QuietButton: View {
    let title: LocalizedStringKey
    var systemImage: String? = nil
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(isHovering ? .primary : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Menu-style Panel Building Blocks
//
// The menu bar panel follows the system status menus (Wi‑Fi, Bluetooth, Battery):
// content sits directly on the material, sections are split by separators,
// rows get a rounded hover highlight inset 5 pt from the panel edge.

enum PanelMetrics {
    static let inset: CGFloat = 5          // highlight inset from the panel edge
    static let textInset: CGFloat = 9      // text inset inside a highlight
    static let width: CGFloat = 320
}

/// Circular status badge, like the network icons in the Wi‑Fi menu.
struct StatusBadge: View {
    let state: String
    var exitStatus: Int? = nil
    var size: CGFloat = 24

    private var config: (symbol: String, color: Color?) {
        switch state {
        case "R", "B": return ("play.fill", .green)
        case "Q": return ("clock", .blue)
        case "H": return ("pause.fill", nil)
        case "E": return ("ellipsis", .orange)
        case "F":
            guard let code = exitStatus else { return ("checkmark", nil) }
            if code == 0 { return ("checkmark", .green) }
            if code == 75 { return ("arrow.triangle.2.circlepath", .blue) }
            return ("xmark", .red)
        default: return ("questionmark", nil)
        }
    }

    var body: some View {
        let cfg = config
        ZStack {
            Circle()
                .fill(cfg.color ?? Color.primary.opacity(0.1))
            Image(systemName: cfg.symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(cfg.color == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
        }
        .frame(width: size, height: size)
        .accessibilityLabel(StatusSymbol.label(for: state, exitStatus: exitStatus))
    }
}

/// A full-width row with the system-menu hover highlight. Pass nil for a static row.
struct HoverRow<Content: View>: View {
    var action: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    @State private var isHovering = false

    var body: some View {
        let body = content()
            .padding(.horizontal, PanelMetrics.textInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering && action != nil ? Color.primary.opacity(0.09) : .clear)
            )
        if let action {
            Button(action: action) { body }
                .buttonStyle(.plain)
                .onHover { isHovering = $0 }
        } else {
            body
        }
    }
}

/// A plain menu item: title on the left, key equivalent hint on the right.
struct MenuItemRow: View {
    let title: LocalizedStringKey
    var trailingSymbol: String? = nil
    var shortcut: KeyEquivalent? = nil
    let action: () -> Void

    var body: some View {
        HoverRow(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let trailingSymbol {
                    Image(systemName: trailingSymbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                if let shortcut {
                    Text("⌘\(String(shortcut.character).uppercased())")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 13))
            .frame(height: 22)
        }
        .modifier(OptionalShortcut(key: shortcut))
    }
}

private struct OptionalShortcut: ViewModifier {
    let key: KeyEquivalent?

    func body(content: Content) -> some View {
        if let key {
            content.keyboardShortcut(key, modifiers: .command)
        } else {
            content
        }
    }
}

/// Small bold secondary section title, as in the system status menus.
struct PanelSectionHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer()
            trailing()
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, PanelMetrics.textInset)
        .frame(height: 20)
    }
}

extension PanelSectionHeader where Trailing == EmptyView {
    init(title: LocalizedStringKey) {
        self.title = title
        self.trailing = { EmptyView() }
    }
}

struct PanelSeparator: View {
    var body: some View {
        Divider()
            .padding(.horizontal, PanelMetrics.textInset)
            .padding(.vertical, 5)
    }
}

// MARK: - Subpage Header (Control Center–style drill-in)

/// Title bar for a page pushed inside the menu bar panel: back chevron + title,
/// optional trailing control. Escape also goes back.
struct SubpageHeader<Trailing: View>: View {
    let title: String
    let onBack: () -> Void
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(.system(size: 13, weight: .bold))
                }
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(String(localized: "返回"))
            .accessibilityValue(title)

            Spacer()
            trailing()
        }
        .padding(.horizontal, PanelMetrics.textInset)
        .frame(height: 28)
    }
}

extension SubpageHeader where Trailing == EmptyView {
    init(title: String, onBack: @escaping () -> Void) {
        self.title = title
        self.onBack = onBack
        self.trailing = { EmptyView() }
    }
}
