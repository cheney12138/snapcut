import CoreGraphics
import Foundation

/// 工具栏与二级属性浮条的三层布局策略（纯 Core，坐标口径为 AppKit 全局坐标：Y 轴向上）。
struct ToolbarPlacementPolicy: Sendable {
    static let mainGap: CGFloat = 12
    static let screenInset: CGFloat = 8
    /// 为二级属性胶囊（34pt 高 + 8pt 间距）预留的垂直外侧空间
    static let secondaryReserve: CGFloat = 42

    struct SecondaryPlacement: Sendable, Equatable {
        let y: CGFloat
        let openedBelowBar: Bool
    }

    /// 截图选区编辑态主工具栏原点（未含 shadowMargin 的面板本体坐标）：
    /// 1. 下方能完整放下「主栏 + 二级浮条」→ 放框下方；
    /// 2. 否则若上方能完整放下「主栏 + 二级浮条」→ 直接翻到框上方（避免点击工具时主栏跳动）；
    /// 3. 否则回退单主栏逻辑（下 → 上 → 贴底 visible.minY + 16）。
    static func mainOriginBelow(
        selection: CGRect,
        visible: CGRect,
        panelSize: CGSize,
        secondaryReserve: CGFloat = secondaryReserve
    ) -> CGPoint {
        let clampedX = selection.intersection(visible)
        let anchorMidX = (!clampedX.isNull && clampedX.width > 1) ? clampedX.midX : selection.midX
        let rawX = anchorMidX - panelSize.width / 2

        let belowY = selection.minY - mainGap - panelSize.height
        let aboveY = selection.maxY + mainGap
        let minAllowedY = visible.minY + screenInset
        let maxAllowedY = visible.maxY - panelSize.height - screenInset

        let rawY: CGFloat
        if belowY - secondaryReserve >= minAllowedY {
            rawY = belowY
        } else if aboveY + panelSize.height + secondaryReserve <= visible.maxY - screenInset {
            rawY = aboveY
        } else if belowY >= minAllowedY {
            rawY = belowY
        } else if aboveY <= maxAllowedY {
            rawY = aboveY
        } else {
            rawY = visible.minY + 16
        }

        return clampOrigin(CGPoint(x: rawX, y: rawY), panelSize: panelSize, visible: visible)
    }

    /// 拼贴编辑窗主工具栏原点（未含 shadowMargin 的面板本体坐标）：
    /// 1. 上方能完整放下「主栏 + 二级浮条」→ 贴宿主窗顶上方；
    /// 2. 否则若下方能完整放下「主栏 + 二级浮条」→ 翻到宿主窗底下方；
    /// 3. 否则回退单主栏逻辑（上 → 下 → 贴底 visible.minY + 16）。
    static func mainOriginAbove(
        hostRect: CGRect,
        visible: CGRect,
        panelSize: CGSize,
        secondaryReserve: CGFloat = secondaryReserve
    ) -> CGPoint {
        let clampedX = hostRect.intersection(visible)
        let anchorMidX = (!clampedX.isNull && clampedX.width > 1) ? clampedX.midX : hostRect.midX
        let rawX = anchorMidX - panelSize.width / 2

        let aboveY = hostRect.maxY + mainGap
        let belowY = hostRect.minY - mainGap - panelSize.height
        let minAllowedY = visible.minY + screenInset
        let maxAllowedY = visible.maxY - panelSize.height - screenInset

        let rawY: CGFloat
        if aboveY + panelSize.height + secondaryReserve <= visible.maxY - screenInset {
            rawY = aboveY
        } else if belowY - secondaryReserve >= minAllowedY {
            rawY = belowY
        } else if aboveY <= maxAllowedY {
            rawY = aboveY
        } else if belowY >= minAllowedY {
            rawY = belowY
        } else {
            rawY = visible.minY + 16
        }

        return clampOrigin(CGPoint(x: rawX, y: rawY), panelSize: panelSize, visible: visible)
    }

    /// 判定二级浮条/菜单是否优先向主工具栏下方展开（外侧优先，远离截图框）：
    /// - 主栏在框下方 (`barRect.maxY <= selection.minY + 2`) → `true`（向下远离框）
    /// - 主栏在框上方 (`barRect.minY >= selection.maxY - 2`) → `false`（向上远离框）
    /// - 主栏压在框内部（如全屏截图）→ 下方空间足够则向下 (`true`)，否则向上 (`false`)
    static func prefersSecondaryBelowBar(
        barRect: CGRect,
        selection: CGRect?,
        visible: CGRect,
        pillHeight: CGFloat,
        gap: CGFloat
    ) -> Bool {
        guard let selection, !selection.isNull, !selection.isEmpty else {
            return true
        }
        if barRect.maxY <= selection.minY + 2 {
            return true
        }
        if barRect.minY >= selection.maxY - 2 {
            return false
        }
        return barRect.minY - gap - pillHeight >= visible.minY + screenInset
    }

    /// 计算二级浮条（属性胶囊 / 画框胶囊 / 更多菜单）的垂直位置与展开方向：
    /// 优先朝 `preferBelow` 指定的外侧展开（同侧已有 `avoidRect` 时顺势向外堆叠 `stackGap`）；
    /// 若首选侧超出 `visible` 安全区则安全翻转至另一侧；最终保证夹紧在 `visible` 内。
    static func secondaryVerticalPlacement(
        barRect: CGRect,
        pillHeight: CGFloat,
        gap: CGFloat,
        preferBelow: Bool,
        avoidRect: CGRect?,
        stackGap: CGFloat,
        visible: CGRect
    ) -> SecondaryPlacement {
        let minAllowedY = visible.minY + screenInset
        let maxAllowedY = max(minAllowedY, visible.maxY - pillHeight - screenInset)

        func candidateY(below: Bool) -> CGFloat {
            if below {
                var y = barRect.minY - gap - pillHeight
                if let avoidRect, !avoidRect.isNull, avoidRect.maxY <= barRect.minY + 1 {
                    y = min(y, avoidRect.minY - stackGap - pillHeight)
                }
                return y
            } else {
                var y = barRect.maxY + gap
                if let avoidRect, !avoidRect.isNull, avoidRect.minY >= barRect.maxY - 1 {
                    y = max(y, avoidRect.maxY + stackGap)
                }
                return y
            }
        }

        func overflow(for y: CGFloat) -> CGFloat {
            if y < minAllowedY { return minAllowedY - y }
            if y > maxAllowedY { return y - maxAllowedY }
            return 0
        }

        let primaryY = candidateY(below: preferBelow)
        var finalY = primaryY
        var openedBelowBar = preferBelow

        let primaryOverflow = overflow(for: primaryY)
        if primaryOverflow > 0 {
            let fallbackBelow = !preferBelow
            let fallbackY = candidateY(below: fallbackBelow)
            if overflow(for: fallbackY) < primaryOverflow {
                finalY = fallbackY
                openedBelowBar = fallbackBelow
            }
        }

        finalY = min(max(finalY, minAllowedY), maxAllowedY)
        return SecondaryPlacement(y: finalY, openedBelowBar: openedBelowBar)
    }

    /// 判断浮窗本体是否与当前选区（含 `tolerance` 外扩容差）相交，供画布拖拽自动淡隐判断。
    static func overlapsSelection(
        _ panelRect: CGRect,
        selection: CGRect?,
        tolerance: CGFloat = 4
    ) -> Bool {
        guard let selection,
              !selection.isNull,
              !selection.isEmpty,
              !panelRect.isNull,
              !panelRect.isEmpty else {
            return false
        }
        return panelRect.intersects(selection.insetBy(dx: -tolerance, dy: -tolerance))
    }

    private static func clampOrigin(_ origin: CGPoint, panelSize: CGSize, visible: CGRect) -> CGPoint {
        let minX = visible.minX + screenInset
        let maxX = max(minX, visible.maxX - panelSize.width - screenInset)
        let minY = visible.minY + screenInset
        let maxY = max(minY, visible.maxY - panelSize.height - screenInset)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }
}
