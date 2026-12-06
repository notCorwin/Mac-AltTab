import AppKit
import Combine
import CoreGraphics
import SwiftUI

@MainActor
public final class SwitcherViewModel: ObservableObject {
    @Published public var items: [SwitcherWindowItem] = []
    @Published public var selectedIndex: Int = 0
    @Published public var columns: Int = 1
    @Published public var cardSize: CardSizePreset = .regular
    @Published public var showThumbnails: Bool = true
    @Published public var triggerSymbol: String = "⌘"

    public var onSelectIndex: ((Int) -> Void)?
    public var onCommitIndex: ((Int) -> Void)?
    public var onCloseIndex: ((Int) -> Void)?

    public init() {}

    public func updateThumbnail(_ image: NSImage, for windowID: CGWindowID) {
        guard let idx = items.firstIndex(where: { $0.id == windowID }) else { return }
        items[idx].thumbnail = image
    }
}

/// Native macOS frosted glass background backed by NSVisualEffectView.
struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

/// Windows Alt+Tab inspired floating window switcher grid.
public struct SwitcherView: View {
    @ObservedObject var viewModel: SwitcherViewModel

    private let spacing: CGFloat = 12
    private let outerPadding: CGFloat = 18

    public init(viewModel: SwitcherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 12) {
            if viewModel.items.isEmpty {
                emptyState
            } else {
                windowGrid
                footerBar
            }
        }
        .padding(outerPadding)
        .background(
            VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.42), radius: 28, x: 0, y: 12)
        .fixedSize()
    }

    private var gridColumns: [GridItem] {
        let cols = max(1, min(viewModel.columns, max(1, viewModel.items.count)))
        return Array(
            repeating: GridItem(.fixed(viewModel.cardSize.cardWidth), spacing: spacing, alignment: .top),
            count: cols
        )
    }

    private var windowGrid: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: viewModel.items.count > viewModel.columns * 3) {
                LazyVGrid(columns: gridColumns, spacing: spacing) {
                    ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                        WindowCardView(
                            item: item,
                            isSelected: index == viewModel.selectedIndex,
                            cardSize: viewModel.cardSize,
                            showThumbnail: viewModel.showThumbnails,
                            onHover: {
                                viewModel.onSelectIndex?(index)
                            },
                            onClick: {
                                viewModel.onCommitIndex?(index)
                            },
                            onClose: {
                                viewModel.onCloseIndex?(index)
                            }
                        )
                        .id(item.id)
                    }
                }
                .padding(2)
            }
            .frame(maxHeight: maxGridHeight)
            .onChange(of: viewModel.selectedIndex) { _, newIndex in
                if viewModel.items.indices.contains(newIndex) {
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(viewModel.items[newIndex].id, anchor: .center)
                    }
                }
            }
        }
    }

    private var maxGridHeight: CGFloat {
        let rows = min(3, max(1, Int(ceil(Double(viewModel.items.count) / Double(max(1, viewModel.columns))))))
        let cardHeight = viewModel.showThumbnails ? (viewModel.cardSize.thumbnailHeight + 52) : 64
        return CGFloat(rows) * cardHeight + CGFloat(max(0, rows - 1)) * spacing + 8
    }

    private var footerBar: some View {
        HStack(spacing: 14) {
            if viewModel.items.indices.contains(viewModel.selectedIndex) {
                let current = viewModel.items[viewModel.selectedIndex].info
                HStack(spacing: 6) {
                    Text(current.appName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let sub = current.subtitle, !sub.isEmpty {
                        Text("—")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Text(current.displayTitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                shortcutHint("Tab", "切换")
                shortcutHint("⇧Tab", "反向")
                shortcutHint("\(viewModel.triggerSymbol)W", "关闭")
                shortcutHint("\(viewModel.triggerSymbol)M", "最小化")
                shortcutHint("Esc", "取消")
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private func shortcutHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("没有可切换的窗口")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(width: 260, height: 110)
    }
}

private struct WindowCardView: View {
    let item: SwitcherWindowItem
    let isSelected: Bool
    let cardSize: CardSizePreset
    let showThumbnail: Bool
    let onHover: () -> Void
    let onClick: () -> Void
    let onClose: () -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Card Header: App icon + Window title + Status badges + Close button on hover
            HStack(spacing: 7) {
                Image(nsImage: item.appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.info.displayTitle)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let subtitle = item.info.subtitle {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                statusBadges

                if isHovered || isSelected {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .background(Color.primary.opacity(0.1), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("关闭窗口")
                }
            }

            // Live Thumbnail or Fallback Card
            if showThumbnail {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.24))

                    if let thumb = item.thumbnail {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .padding(3)
                    } else {
                        VStack(spacing: 6) {
                            Image(nsImage: item.appIcon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 44, height: 44)
                                .opacity(item.info.isMinimized || item.info.isHidden ? 0.55 : 0.9)

                            if item.info.isMinimized {
                                Text("已最小化")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            } else if item.info.isHidden {
                                Text("已隐藏")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            } else if !item.info.isOnActiveSpace {
                                Text("其他桌面空间")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(height: cardSize.thumbnailHeight)
                .opacity(item.info.isMinimized || item.info.isHidden ? 0.72 : 1.0)
            }
        }
        .padding(9)
        .frame(width: cardSize.cardWidth)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(cardBackgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(cardBorderColor, lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                onHover()
            }
        }
        .onTapGesture {
            onClick()
        }
    }

    @ViewBuilder
    private var statusBadges: some View {
        if item.info.isMinimized {
            badge(systemName: "minus", tint: .orange, tooltip: "已最小化")
        } else if item.info.isHidden {
            badge(systemName: "eye.slash", tint: .gray, tooltip: "已隐藏")
        } else if item.info.isFullscreen {
            badge(systemName: "arrow.up.left.and.arrow.down.right", tint: .purple, tooltip: "全屏空间")
        } else if !item.info.isOnActiveSpace {
            badge(systemName: "rectangle.on.rectangle", tint: .blue, tooltip: "其他桌面")
        }
    }

    private func badge(systemName: String, tint: Color, tooltip: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 17, height: 17)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
            .help(tooltip)
    }

    private var cardBackgroundColor: Color {
        if isSelected {
            return Color.accentColor.opacity(0.24)
        }
        if isHovered {
            return Color.primary.opacity(0.08)
        }
        return Color.primary.opacity(0.04)
    }

    private var cardBorderColor: Color {
        if isSelected {
            return Color.accentColor.opacity(0.95)
        }
        if isHovered {
            return Color.white.opacity(0.2)
        }
        return Color.white.opacity(0.08)
    }
}
