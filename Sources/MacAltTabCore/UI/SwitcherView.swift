import AppKit
import Combine
import CoreGraphics
import SwiftUI

@MainActor
public final class SwitcherViewModel: ObservableObject {
    @Published public var items: [SwitcherWindowItem] = []
    @Published public var selectedIndex: Int = 0
    @Published public var hoveredWindowID: CGWindowID?
    @Published public var isPointerHoverActive: Bool = false
    @Published public var columns: Int = 1
    @Published public var cardSize: CardSizePreset = .regular
    @Published public var showThumbnails: Bool = true
    @Published public var triggerSymbol: String = "⌘"

    public var onCommitIndex: ((Int) -> Void)?
    public var onCloseIndex: ((Int) -> Void)?

    public init() {}

    public func updateThumbnail(_ image: NSImage, for windowID: CGWindowID) {
        guard let idx = items.firstIndex(where: { $0.id == windowID }) else { return }
        items[idx].thumbnail = image
    }

    /// Applies multiple refreshed thumbnails in a single `@Published` mutation to avoid N redundant SwiftUI diffs.
    public func updateThumbnails(_ updates: [CGWindowID: NSImage]) {
        guard !updates.isEmpty, !items.isEmpty else { return }
        var updated = items
        var didChange = false
        for idx in updated.indices {
            if let image = updates[updated[idx].id] {
                updated[idx].thumbnail = image
                didChange = true
            }
        }
        if didChange {
            items = updated
        }
    }

    /// Updates app icon asynchronously for any visible items belonging to `pid` after a cold cache backfill.
    public func updateAppIcon(_ icon: NSImage, for pid: pid_t) {
        guard !items.isEmpty else { return }
        var updated = items
        var didChange = false
        for idx in updated.indices where updated[idx].info.pid == pid {
            updated[idx] = SwitcherWindowItem(
                info: updated[idx].info,
                appIcon: icon,
                thumbnail: updated[idx].thumbnail
            )
            didChange = true
        }
        if didChange {
            items = updated
        }
    }

    /// Applies session state while avoiding redundant `@Published` notifications for unchanged fields.
    public func applySession(
        items newItems: [SwitcherWindowItem],
        selectedIndex newSelectedIndex: Int,
        columns newColumns: Int,
        cardSize newCardSize: CardSizePreset,
        showThumbnails newShowThumbnails: Bool,
        triggerSymbol newTriggerSymbol: String
    ) {
        if columns != newColumns { columns = newColumns }
        if cardSize != newCardSize { cardSize = newCardSize }
        if showThumbnails != newShowThumbnails { showThumbnails = newShowThumbnails }
        if triggerSymbol != newTriggerSymbol { triggerSymbol = newTriggerSymbol }
        if hoveredWindowID != nil { hoveredWindowID = nil }
        if isPointerHoverActive { isPointerHoverActive = false }
        if selectedIndex != newSelectedIndex { selectedIndex = newSelectedIndex }
        items = newItems
    }

    public func setHovered(windowID: CGWindowID, isHovering: Bool) {
        if isHovering {
            if hoveredWindowID != windowID {
                hoveredWindowID = windowID
            }
        } else if hoveredWindowID == windowID {
            hoveredWindowID = nil
        }
    }

    public func clearHoverState() {
        if hoveredWindowID != nil {
            hoveredWindowID = nil
        }
        if isPointerHoverActive {
            isPointerHoverActive = false
        }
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

/// Shared deterministic layout constants and sizing math used by both SwitcherView and SwitcherPanelController
/// to guarantee the floating HUD panel is always mathematically centered without AppKit/SwiftUI resize races.
public enum SwitcherLayout {
    public static let spacing: CGFloat = 12
    public static let outerPadding: CGFloat = 18
    public static let gridInset: CGFloat = 4
    public static let footerSpacing: CGFloat = 12
    public static let footerHeight: CGFloat = 26
    public static let maxVisibleRows: Int = 3

    public static func cardHeight(cardSize: CardSizePreset, showThumbnails: Bool) -> CGFloat {
        // 9pt top + 9pt bottom padding + 32pt header (+ 8pt spacing + thumbnailHeight)
        showThumbnails ? (cardSize.thumbnailHeight + 58) : 50
    }

    public static func computeColumns(
        itemCount: Int,
        visibleFrame: CGRect,
        cardSize: CardSizePreset
    ) -> Int {
        let maxUsableWidth = visibleFrame.width * 0.88 - (outerPadding * 2 + gridInset)
        let slotWidth = cardSize.cardWidth + spacing
        let maxCols = max(1, min(6, Int(floor((maxUsableWidth + spacing) / slotWidth))))
        let clampedCount = max(1, itemCount)
        guard clampedCount > maxCols else {
            return clampedCount
        }

        let rows = Int(ceil(Double(clampedCount) / Double(maxCols)))
        guard rows <= maxVisibleRows else {
            return maxCols
        }

        return max(1, min(maxCols, Int(ceil(Double(clampedCount) / Double(rows)))))
    }

    public static func rowRanges(itemCount: Int, columns: Int) -> [Range<Int>] {
        guard itemCount > 0 else { return [] }
        let cols = max(1, min(columns, itemCount))
        return stride(from: 0, to: itemCount, by: cols).map { start in
            start..<min(start + cols, itemCount)
        }
    }

    public static func gridHeight(
        itemCount: Int,
        columns: Int,
        cardSize: CardSizePreset,
        showThumbnails: Bool
    ) -> CGFloat {
        let cols = max(1, min(columns, max(1, itemCount)))
        let rows = min(maxVisibleRows, max(1, Int(ceil(Double(itemCount) / Double(cols)))))
        let cardH = cardHeight(cardSize: cardSize, showThumbnails: showThumbnails)
        return CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * spacing + gridInset
    }

    public static func panelSize(
        itemCount: Int,
        columns: Int,
        cardSize: CardSizePreset,
        showThumbnails: Bool,
        visibleFrame: CGRect
    ) -> CGSize {
        guard itemCount > 0 else {
            return CGSize(width: 296, height: 146)
        }

        let cols = max(1, min(columns, itemCount))
        let contentGridWidth = CGFloat(cols) * cardSize.cardWidth
            + CGFloat(max(0, cols - 1)) * spacing
            + gridInset
        let contentGridHeight = gridHeight(
            itemCount: itemCount,
            columns: cols,
            cardSize: cardSize,
            showThumbnails: showThumbnails
        )

        let rawWidth = max(contentGridWidth + outerPadding * 2, 320)
        let rawHeight = contentGridHeight + footerSpacing + footerHeight + outerPadding * 2

        let clampedWidth = min(rawWidth, visibleFrame.width * 0.92)
        let clampedHeight = min(rawHeight, visibleFrame.height * 0.86)
        return CGSize(width: ceil(clampedWidth), height: ceil(clampedHeight))
    }

    public static func centeredFrame(
        size: CGSize,
        in visibleFrame: CGRect
    ) -> CGRect {
        let width = min(size.width, visibleFrame.width)
        let height = min(size.height, visibleFrame.height)
        let x = round(visibleFrame.midX - width / 2)
        let y = round(visibleFrame.midY - height / 2)
        return CGRect(x: x, y: y, width: round(width), height: round(height))
    }
}

/// Windows Alt+Tab inspired floating window switcher grid.
public struct SwitcherView: View {
    @ObservedObject var viewModel: SwitcherViewModel

    private let spacing: CGFloat = SwitcherLayout.spacing
    private let outerPadding: CGFloat = SwitcherLayout.outerPadding

    public init(viewModel: SwitcherViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: SwitcherLayout.footerSpacing) {
            if viewModel.items.isEmpty {
                emptyState
            } else {
                windowGrid
                footerBar
            }
        }
        .padding(outerPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
    }

    private var windowGrid: some View {
        let cols = max(1, min(viewModel.columns, max(1, viewModel.items.count)))
        let rows = SwitcherLayout.rowRanges(itemCount: viewModel.items.count, columns: cols)
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: viewModel.items.count > cols * SwitcherLayout.maxVisibleRows) {
                LazyVStack(alignment: .center, spacing: spacing) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, rowRange in
                        HStack(alignment: .top, spacing: spacing) {
                            ForEach(Array(zip(rowRange, viewModel.items[rowRange])), id: \.1.id) { index, item in
                                WindowCardView(
                                    item: item,
                                    isSelected: index == viewModel.selectedIndex,
                                    isHovered: viewModel.isPointerHoverActive && viewModel.hoveredWindowID == item.id,
                                    cardSize: viewModel.cardSize,
                                    showThumbnail: viewModel.showThumbnails,
                                    onHoverChanged: { hovering in
                                        viewModel.setHovered(windowID: item.id, isHovering: hovering)
                                    },
                                    onClick: {
                                        viewModel.onCommitIndex?(index)
                                    },
                                    onClose: {
                                        viewModel.onCloseIndex?(index)
                                    }
                                )
                            }
                        }
                        .id(rowIndex)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(2)
            }
            .frame(maxHeight: maxGridHeight)
            .onChange(of: viewModel.selectedIndex) { _, newIndex in
                if viewModel.items.indices.contains(newIndex) {
                    let rowIndex = newIndex / cols
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(rowIndex, anchor: .center)
                    }
                }
            }
        }
    }

    private var maxGridHeight: CGFloat {
        SwitcherLayout.gridHeight(
            itemCount: viewModel.items.count,
            columns: viewModel.columns,
            cardSize: viewModel.cardSize,
            showThumbnails: viewModel.showThumbnails
        )
    }

    private var showFullHints: Bool {
        let cols = max(1, min(viewModel.columns, max(1, viewModel.items.count)))
        let estWidth = CGFloat(cols) * viewModel.cardSize.cardWidth + CGFloat(max(0, cols - 1)) * spacing
        return estWidth >= 560
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            if viewModel.items.indices.contains(viewModel.selectedIndex) {
                let current = viewModel.items[viewModel.selectedIndex].info
                HStack(spacing: 6) {
                    Text(current.appName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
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

            if showFullHints {
                HStack(spacing: 10) {
                    shortcutHint("Tab", "切换")
                    shortcutHint("⇧Tab", "反向")
                    shortcutHint("\(viewModel.triggerSymbol)W", "关闭")
                    shortcutHint("\(viewModel.triggerSymbol)M", "最小化")
                    shortcutHint("Esc", "取消")
                }
                .fixedSize()
            } else {
                HStack(spacing: 8) {
                    shortcutHint("Tab", "切换")
                    shortcutHint("Esc", "取消")
                }
                .fixedSize()
            }
        }
        .frame(height: SwitcherLayout.footerHeight)
        .padding(.horizontal, 4)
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
    let isHovered: Bool
    let cardSize: CardSizePreset
    let showThumbnail: Bool
    let onHoverChanged: (Bool) -> Void
    let onClick: () -> Void
    let onClose: () -> Void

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
            .frame(height: 32)

            // Live Thumbnail or Fallback Card
            if showThumbnail {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.24))

                    if let thumb = item.thumbnail {
                        Image(nsImage: thumb)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: cardSize.cardWidth - 18, height: cardSize.thumbnailHeight, alignment: .top)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
            onHoverChanged(hovering)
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
