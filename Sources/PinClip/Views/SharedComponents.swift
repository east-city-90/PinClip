import SwiftUI
import AppKit

// magpie 基础组件（色值/字重/圆角/阴影均按 magpie-ui-design-reference 实测令牌）

/// 来源图标：App 图标 / favicon；无图时回退首字母徽标（accentSoft + accent）
struct SourceIconView: View {
    let image: NSImage?
    let fallbackText: String?

    var body: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .interpolation(.medium)
                .frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            ZStack {
                Circle().fill(Theme.accentSoft)
                Text((fallbackText ?? "?").prefix(1))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            .frame(width: 16, height: 16)
        }
    }
}

/// 弹层 Toast（Liquid Glass 胶囊：系统玻璃 / 旧系统毛玻璃 + 高光边）
struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .glassSurface(in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 22, y: 8)
            .shadow(color: .black.opacity(0.06), radius: 4, y: 2)
            .shadow(color: .black.opacity(0.10), radius: 0.5)
    }
}

/// 置顶徽标（强调色图钉）
struct PinBadge: View {
    var body: some View {
        Image(systemName: "pin.fill")
            .font(.system(size: 8))
            .foregroundStyle(Theme.accent)
    }
}

/// 分组微标签（magpie 签名手法：11px / 600 / .05em 字距 / muted）
struct SectionHeader: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            if title == "★ 置顶" {
                PinBadge()
                Text("置顶")
            } else {
                Text(title)
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .tracking(0.5)
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Liquid Glass 表面（macOS 26+ 系统液态玻璃；旧系统回退毛玻璃）

/// 真实的后方取样毛玻璃（旧系统）：窗口透明时采样桌面与后方窗口
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active
    var emphasized = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = emphasized
        view.autoresizingMask = [.width, .height]
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = emphasized
    }
}

/// 内容卡片玻璃底：旧系统用 ultraThinMaterial + 轻染色，保留发丝高光边与柔影
struct GlassCardBackground: View {
    var cornerRadius: CGFloat = 12
    var tint: Color = Theme.glassCardTint
    var showsShadow = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(.ultraThinMaterial)
            .overlay(shape.fill(tint))
            .overlay(shape.strokeBorder(Theme.glassRim, lineWidth: 0.7))
            .shadow(color: .black.opacity(showsShadow ? 0.07 : 0), radius: 10, y: 3)
    }
}

extension View {
    /// 整窗/浮层玻璃：macOS 26+ 使用系统 Liquid Glass，旧系统使用 NSVisualEffectView 后方毛玻璃
    @ViewBuilder
    func glassSurface<S: InsettableShape>(in shape: S, tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            self
                .clipShape(shape)
                .glassEffect(.regular.tint(tint), in: shape)
                .overlay(shape.strokeBorder(Theme.glassRim, lineWidth: 0.8))
        } else {
            self
                .background {
                    ZStack {
                        VisualEffectBackground(material: .popover, blendingMode: .behindWindow, state: .active)
                        shape.fill(Theme.glassVeil)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(Theme.glassRim, lineWidth: 0.8))
        }
    }

    /// 玻璃控件胶囊（搜索框 / 工具按钮 / 键帽）；interactive 会在悬停时产生玻璃形变
    @ViewBuilder
    func glassChip<S: InsettableShape>(in shape: S,
                                       tint: Color? = nil,
                                       interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            let glass: Glass = interactive ? .regular.interactive() : .regular
            self
                .clipShape(shape)
                .glassEffect(glass.tint(tint), in: shape)
                .overlay(shape.strokeBorder(Theme.glassRim, lineWidth: 0.6))
        } else {
            self
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(tint ?? Theme.glassChipTint)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(Theme.glassRim, lineWidth: 0.6))
        }
    }

    /// 内容卡片玻璃底（设置卡片 / 文件行 / 引导卡）
    func glassCard(cornerRadius: CGFloat = 12,
                   tint: Color = Theme.glassCardTint,
                   showsShadow: Bool = true) -> some View {
        background(GlassCardBackground(cornerRadius: cornerRadius, tint: tint, showsShadow: showsShadow))
    }
}

// MARK: - 元信息行（11px muted 层级）

struct MetaLine: View {
    let parts: [String?]

    var body: some View {
        let texts = parts.compactMap { $0 }.filter { !$0.isEmpty }
        HStack(spacing: 4) {
            ForEach(texts.indices, id: \.self) { i in
                if i > 0 {
                    Text("·").foregroundStyle(Theme.faint)
                }
                Text(texts[i])
                    .lineLimit(1)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.muted)
    }
}
