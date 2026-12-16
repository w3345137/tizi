import AppKit
import SwiftUI

// MARK: - 莫兰迪低饱和专业色卡（复刻 BinDrive 视觉语言，自动适配浅色/深色模式）

enum TiziPalette {
    /// 雾霾蓝 · 主品牌色（主出口 / 默认操作 / 活跃状态）
    static let slateBlue = dynamic(light: (0.290, 0.420, 0.510), dark: (0.510, 0.650, 0.745))
    /// 鼠尾草绿 · 健康就绪（已接管 / 低延迟 / 双端通过）
    static let sage = dynamic(light: (0.337, 0.490, 0.408), dark: (0.525, 0.686, 0.600))
    /// 青黛灰青 · 冷静辅助（TUN 模式 / 订阅 / 测速）
    static let dustyTeal = dynamic(light: (0.298, 0.478, 0.490), dark: (0.494, 0.678, 0.690))
    /// 暮色烟紫蓝 · 精致中性色（AI 分流 / 规则 / 连接）
    static let mutedIndigo = dynamic(light: (0.376, 0.392, 0.537), dark: (0.576, 0.592, 0.745))
    /// 暖陶砂金 · 温和提示（旁路运行 / 中延迟 / 注意告警）
    static let warmOchre = dynamic(light: (0.659, 0.467, 0.278), dark: (0.816, 0.635, 0.447))
    /// 干枯玫瑰红 · 克制报错（离线 / 高延迟 / 测速失败）
    static let mutedRose = dynamic(light: (0.686, 0.333, 0.333), dark: (0.835, 0.494, 0.494))

    static func latencyColor(_ ms: Int?) -> Color {
        guard let ms, ms > 0 else { return .secondary }
        if ms < 220 { return sage }
        if ms < 550 { return warmOchre }
        return mutedRose
    }

    private static func dynamic(
        light: (Double, Double, Double),
        dark: (Double, Double, Double)
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }
}

// MARK: - 轻现代视觉基础组件（与 BinDrive 统一）

struct LightModernCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 11
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if let tint {
                    shape.fill(tint.opacity(0.075))
                } else {
                    shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.56))
                }
            }
            .overlay {
                shape.strokeBorder(
                    tint.map { $0.opacity(0.22) } ?? Color.primary.opacity(0.075),
                    lineWidth: 0.5
                )
            }
    }
}

extension View {
    func lightModernCard(cornerRadius: CGFloat = 11, tint: Color? = nil) -> some View {
        modifier(LightModernCardModifier(cornerRadius: cornerRadius, tint: tint))
    }

    func lightModernPill(cornerRadius: CGFloat = 8) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.80), in: shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.5)
            }
    }
}

/// 统一 40×40 连续圆角页头图标徽标（莫兰迪柔和低饱和色底 + 同色系描边与图标）。
struct LightModernHeaderIcon: View {
    let systemName: String
    var tint: Color = TiziPalette.slateBlue

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack {
            shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            shape.fill(tint.opacity(0.12))
            shape.strokeBorder(tint.opacity(0.24), lineWidth: 0.5)
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: 40, height: 40)
    }
}

/// 20×20 卡片内莫兰迪小图标徽标（复刻 BinDrive HomePageView tintedIcon）。
struct TintedMiniIcon: View {
    let systemName: String
    let tint: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5.5, style: .continuous)
        ZStack {
            shape.fill(tint.opacity(0.14))
            shape.strokeBorder(tint.opacity(0.24), lineWidth: 0.5)
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: 20, height: 20)
    }
}

/// 轻现代页头辅助图标按钮（26×26 柔和悬浮底）。
struct HeaderIconButton: View {
    let systemName: String
    var tint: Color = .secondary
    let help: String
    var disabled: Bool = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : (hovering ? Color.primary : tint))
                .frame(width: 26, height: 26)
                .background(
                    (hovering && !disabled ? Color.primary.opacity(0.08) : Color(nsColor: .controlBackgroundColor).opacity(0.65)),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// 莫兰迪筛选胶囊按钮（复刻 BinDrive filterPill）。
struct MorandiFilterPill: View {
    let title: String
    let selected: Bool
    var tint: Color = TiziPalette.slateBlue
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? tint : Color.secondary)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 2.5)
                .background(
                    selected ? tint.opacity(0.13) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 紧凑指标小卡（复刻 BinDrive compactMetricTile）。
struct CompactMetricTile: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                TintedMiniIcon(systemName: icon, tint: tint)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
            }
            Text(value)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let subtitle {
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lightModernCard(cornerRadius: 10)
    }
}

/// 轻量内嵌 Toast 提示条（替代打断焦点的 NSAlert）。
struct TiziToastBanner: View {
    let toast: ToastMessage
    let onDismiss: () -> Void

    private var tint: Color {
        switch toast.kind {
        case .info: return TiziPalette.slateBlue
        case .success: return TiziPalette.sage
        case .warning: return TiziPalette.warmOchre
        case .error: return TiziPalette.mutedRose
        }
    }

    private var symbol: String {
        switch toast.kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(tint)
            Text(toast.text)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6.5)
        .lightModernCard(cornerRadius: 9, tint: tint)
    }
}
