import CoreGraphics
import Foundation

/// 工具栏与二级浮条布局策略纯 Core 单元测试入口（不依赖 AppKit）。
/// 由 scripts/test-toolbar-placement.sh 编译运行：ToolbarPlacementPolicy.swift + 本文件。
@main
struct TestToolbarPlacementMain {
    static let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    static let panelSize = CGSize(width: 620, height: 40)
    static let pillHeight: CGFloat = 34
    static let pillGap: CGFloat = 8
    static let stackGap: CGFloat = 6

    static func main() {
        do {
            try test1CenteredSelectionBelowWithZeroOverlap()
            try test2DualPillsStackBelowWithZeroOverlap()
            try test3NearBottomFlipsAboveWithSecondaryReserve()
            try test4CollageHostPlacesAboveWithZeroOverlap()
            try test5TightTopCollageFlipsBelowWithZeroOverlap()
            try test6FullscreenClampsBottomAndTriggersFade()
            try test7SecondaryFlipAndScreenEdgeClamping()
            print("[TestToolbarPlacement] ALL PASS ✅")
        } catch {
            print("[TestToolbarPlacement] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：普通居中截图（下方空间充足）

    static func test1CenteredSelectionBelowWithZeroOverlap() throws {
        print("[TestToolbarPlacement] 场景1: 普通居中截图主栏在框下、属性浮条在主栏下方且与选区 0 重叠")
        let selection = CGRect(x: 320, y: 260, width: 800, height: 400)
        let barOrigin = ToolbarPlacementPolicy.mainOriginBelow(
            selection: selection,
            visible: visible,
            panelSize: panelSize
        )
        let barRect = CGRect(origin: barOrigin, size: panelSize)
        try expectEqual(barRect.maxY, selection.minY - ToolbarPlacementPolicy.mainGap, "主栏应落在选区下方 12pt")

        let preferBelow = ToolbarPlacementPolicy.prefersSecondaryBelowBar(
            barRect: barRect,
            selection: selection,
            visible: visible,
            pillHeight: pillHeight,
            gap: pillGap
        )
        try expectTrue(preferBelow, "主栏在选区下方时，二级属性浮条应优先向下展开")

        let attrPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectTrue(attrPlacement.openedBelowBar, "空间充足时属性浮条应朝主栏下方展开")
        try expectEqual(attrPlacement.y, barRect.minY - pillGap - pillHeight, "属性浮条应贴在主栏下方 8pt")

        let attrRect = CGRect(x: barRect.minX, y: attrPlacement.y, width: 220, height: pillHeight)
        try expectFalse(barRect.intersects(selection), "主栏不得与截图框重叠")
        try expectFalse(attrRect.intersects(selection), "属性浮条不得与截图框重叠")
        try expectFalse(
            ToolbarPlacementPolicy.overlapsSelection(barRect, selection: selection),
            "正常无遮挡场景主栏不应触发拖拽淡隐"
        )
        try expectFalse(
            ToolbarPlacementPolicy.overlapsSelection(attrRect, selection: selection),
            "正常无遮挡场景属性浮条不应触发拖拽淡隐"
        )
    }

    // MARK: - 场景 2：画框浮条与属性浮条同时展开（普通居中截图）

    static func test2DualPillsStackBelowWithZeroOverlap() throws {
        print("[TestToolbarPlacement] 场景2: 画框浮条与属性浮条同时向下堆叠且与选区 0 重叠")
        let selection = CGRect(x: 300, y: 300, width: 840, height: 380)
        let barOrigin = ToolbarPlacementPolicy.mainOriginBelow(
            selection: selection,
            visible: visible,
            panelSize: panelSize
        )
        let barRect = CGRect(origin: barOrigin, size: panelSize)
        let preferBelow = ToolbarPlacementPolicy.prefersSecondaryBelowBar(
            barRect: barRect,
            selection: selection,
            visible: visible,
            pillHeight: pillHeight,
            gap: pillGap
        )
        try expectTrue(preferBelow, "主栏在框下时双胶囊均优先向下")

        let attrPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        let attrRect = CGRect(x: barRect.minX + 40, y: attrPlacement.y, width: 220, height: pillHeight)

        let backdropPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: attrRect,
            stackGap: stackGap,
            visible: visible
        )
        try expectTrue(backdropPlacement.openedBelowBar, "画框浮条应顺着属性浮条继续向下展开")
        try expectEqual(backdropPlacement.y, attrRect.minY - stackGap - pillHeight, "画框浮条应位于属性浮条下方 6pt")

        let backdropRect = CGRect(x: barRect.minX + 60, y: backdropPlacement.y, width: 460, height: pillHeight)
        try expectFalse(backdropRect.intersects(attrRect), "画框浮条不得与属性浮条重叠")
        try expectFalse(backdropRect.intersects(barRect), "画框浮条不得与主栏重叠")
        try expectFalse(backdropRect.intersects(selection), "画框浮条不得与截图框重叠")
    }

    // MARK: - 场景 3：近底边截图（下方只够单主栏 60pt，不够主栏+浮条，上方空间充足）

    static func test3NearBottomFlipsAboveWithSecondaryReserve() throws {
        print("[TestToolbarPlacement] 场景3: 近底边截图下方仅够 60pt 时主栏直接翻到框上方，避免二次遮挡")
        // visible.minY = 0, screenInset = 8 -> selection.minY = 68 时下方剩余 60pt，
        // 放单主栏 (12 + 40 = 52pt <= 60pt) 勉强够，但放主栏+浮条 (52 + 42 = 94pt > 60pt) 不够；
        // 上方 selection.maxY = 468，到 900 有 432pt 充足空间。
        let selection = CGRect(x: 320, y: 68, width: 800, height: 400)
        let barOrigin = ToolbarPlacementPolicy.mainOriginBelow(
            selection: selection,
            visible: visible,
            panelSize: panelSize
        )
        let barRect = CGRect(origin: barOrigin, size: panelSize)
        try expectEqual(barRect.minY, selection.maxY + ToolbarPlacementPolicy.mainGap, "主栏应预留二级浮条高度并提前翻到选区上方")

        let preferBelow = ToolbarPlacementPolicy.prefersSecondaryBelowBar(
            barRect: barRect,
            selection: selection,
            visible: visible,
            pillHeight: pillHeight,
            gap: pillGap
        )
        try expectFalse(preferBelow, "主栏在选区上方时属性浮条应优先向上远离选区")

        let attrPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectFalse(attrPlacement.openedBelowBar, "属性浮条应顺势向上展开")
        try expectEqual(attrPlacement.y, barRect.maxY + pillGap, "属性浮条应位于主栏上方 8pt")

        let attrRect = CGRect(x: barRect.minX, y: attrPlacement.y, width: 240, height: pillHeight)
        try expectFalse(barRect.intersects(selection), "主栏不得与截图框重叠")
        try expectFalse(attrRect.intersects(selection), "属性浮条不得与截图框重叠")
    }

    // MARK: - 场景 4：拼贴窗模式（mainOriginAbove）

    static func test4CollageHostPlacesAboveWithZeroOverlap() throws {
        print("[TestToolbarPlacement] 场景4: 拼贴窗模式主栏在窗顶上方、属性浮条继续向上且 0 重叠")
        let hostRect = CGRect(x: 300, y: 200, width: 840, height: 500)
        let barOrigin = ToolbarPlacementPolicy.mainOriginAbove(
            hostRect: hostRect,
            visible: visible,
            panelSize: panelSize
        )
        let barRect = CGRect(origin: barOrigin, size: panelSize)
        try expectEqual(barRect.minY, hostRect.maxY + ToolbarPlacementPolicy.mainGap, "拼贴窗上方空间充足时主栏应落在窗顶上方 12pt")

        let preferBelow = ToolbarPlacementPolicy.prefersSecondaryBelowBar(
            barRect: barRect,
            selection: hostRect,
            visible: visible,
            pillHeight: pillHeight,
            gap: pillGap
        )
        try expectFalse(preferBelow, "主栏在宿主窗上方时属性浮条应向上远离宿主窗")

        let attrPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectFalse(attrPlacement.openedBelowBar, "属性浮条应向上展开")
        let attrRect = CGRect(x: barRect.minX, y: attrPlacement.y, width: 240, height: pillHeight)
        try expectFalse(barRect.intersects(hostRect), "主栏不得与宿主窗重叠")
        try expectFalse(attrRect.intersects(hostRect), "属性浮条不得与宿主窗重叠")
    }

    // MARK: - 场景 5：顶边很紧的拼贴窗（上方空间不足、下方充足）

    static func test5TightTopCollageFlipsBelowWithZeroOverlap() throws {
        print("[TestToolbarPlacement] 场景5: 顶边很紧的拼贴窗主栏翻到窗底下方、属性浮条继续向下且 0 重叠")
        // hostRect.maxY = 830 -> 顶部仅剩 62pt（< 52 + 42），下方 minY = 330 空间充足
        let hostRect = CGRect(x: 300, y: 330, width: 840, height: 500)
        let barOrigin = ToolbarPlacementPolicy.mainOriginAbove(
            hostRect: hostRect,
            visible: visible,
            panelSize: panelSize
        )
        let barRect = CGRect(origin: barOrigin, size: panelSize)
        try expectEqual(barRect.maxY, hostRect.minY - ToolbarPlacementPolicy.mainGap, "上方放不下主栏+浮条时主栏应翻到宿主窗下方")

        let preferBelow = ToolbarPlacementPolicy.prefersSecondaryBelowBar(
            barRect: barRect,
            selection: hostRect,
            visible: visible,
            pillHeight: pillHeight,
            gap: pillGap
        )
        try expectTrue(preferBelow, "翻到宿主窗下方后，属性浮条应顺势向下展开")

        let attrPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectTrue(attrPlacement.openedBelowBar, "属性浮条应向主栏下方展开")
        let attrRect = CGRect(x: barRect.minX, y: attrPlacement.y, width: 240, height: pillHeight)
        try expectFalse(barRect.intersects(hostRect), "主栏不得与宿主窗重叠")
        try expectFalse(attrRect.intersects(hostRect), "属性浮条不得与宿主窗重叠")
    }

    // MARK: - 场景 6：全屏截图（上下空间均不足）

    static func test6FullscreenClampsBottomAndTriggersFade() throws {
        print("[TestToolbarPlacement] 场景6: 全屏截图主栏贴屏底 visible.minY+16、属性浮条向内翻到主栏上方且触发拖拽淡隐")
        let selection = visible
        let barOrigin = ToolbarPlacementPolicy.mainOriginBelow(
            selection: selection,
            visible: visible,
            panelSize: panelSize
        )
        let barRect = CGRect(origin: barOrigin, size: panelSize)
        try expectEqual(barRect.minY, visible.minY + 16, "全屏截图上下空间均不足时主栏应贴屏底 visible.minY + 16")

        let preferBelow = ToolbarPlacementPolicy.prefersSecondaryBelowBar(
            barRect: barRect,
            selection: selection,
            visible: visible,
            pillHeight: pillHeight,
            gap: pillGap
        )
        try expectFalse(preferBelow, "贴底主栏下方空间不足时应向内翻到主栏上方")

        let attrPlacement = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: barRect,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: preferBelow,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectFalse(attrPlacement.openedBelowBar, "属性浮条应向上展开且保持在可见屏幕内")
        try expectEqual(attrPlacement.y, barRect.maxY + pillGap, "属性浮条应位于主栏上方 8pt")
        try expectTrue(attrPlacement.y + pillHeight <= visible.maxY - ToolbarPlacementPolicy.screenInset, "属性浮条不得超出屏幕顶部")
        try expectTrue(attrPlacement.y >= visible.minY + ToolbarPlacementPolicy.screenInset, "属性浮条不得超出屏幕底部")

        let attrRect = CGRect(x: barRect.minX, y: attrPlacement.y, width: 240, height: pillHeight)
        try expectTrue(ToolbarPlacementPolicy.overlapsSelection(barRect, selection: selection), "全屏截图主栏应触发拖拽淡隐")
        try expectTrue(ToolbarPlacementPolicy.overlapsSelection(attrRect, selection: selection), "全屏截图属性浮条应触发拖拽淡隐")
    }

    // MARK: - 场景 7：外侧空间不足时的安全翻转与屏幕边界夹紧

    static func test7SecondaryFlipAndScreenEdgeClamping() throws {
        print("[TestToolbarPlacement] 场景7: 外侧空间不足时安全翻转与屏幕安全区边界夹紧")
        // 主栏刚好压在屏幕底缘安全线（minY = 8），即使外界传入 preferBelow = true，下方已无空间，必须翻到主栏上方
        let bottomBar = CGRect(x: 410, y: visible.minY + 8, width: panelSize.width, height: panelSize.height)
        let flippedUp = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: bottomBar,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: true,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectFalse(flippedUp.openedBelowBar, "下方不足时必须安全翻至主栏上方")
        try expectEqual(flippedUp.y, bottomBar.maxY + pillGap, "翻至上方后应紧贴主栏上方 8pt")

        // 主栏压在屏幕顶缘安全线（maxY = visible.maxY - 8），即使传入 preferBelow = false，上方无空间，必须翻到主栏下方
        let topBar = CGRect(x: 410, y: visible.maxY - panelSize.height - 8, width: panelSize.width, height: panelSize.height)
        let flippedDown = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: topBar,
            pillHeight: pillHeight,
            gap: pillGap,
            preferBelow: false,
            avoidRect: nil,
            stackGap: 0,
            visible: visible
        )
        try expectTrue(flippedDown.openedBelowBar, "上方不足时必须安全翻至主栏下方")
        try expectEqual(flippedDown.y, topBar.minY - pillGap - pillHeight, "翻至下方后应紧贴主栏下方 8pt")

        // 极窄可见高度下，二级高菜单（140pt）两侧都放不下时，最终坐标也必须夹紧在 [visible.minY + 8, visible.maxY - pillHeight - 8]
        let tinyVisible = CGRect(x: 0, y: 100, width: 1440, height: 180)
        let centerBar = CGRect(x: 410, y: 160, width: panelSize.width, height: panelSize.height)
        let clampedMenu = ToolbarPlacementPolicy.secondaryVerticalPlacement(
            barRect: centerBar,
            pillHeight: 140,
            gap: pillGap,
            preferBelow: true,
            avoidRect: nil,
            stackGap: stackGap,
            visible: tinyVisible
        )
        try expectTrue(clampedMenu.y >= tinyVisible.minY + ToolbarPlacementPolicy.screenInset, "夹紧后不得低于 visible.minY + 8")
        try expectTrue(clampedMenu.y + 140 <= tinyVisible.maxY - ToolbarPlacementPolicy.screenInset, "夹紧后不得高于 visible.maxY - 8")
    }

    // MARK: - 断言辅助

    private enum AssertionError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case .failed(let msg): return msg
            }
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
        guard actual == expected else {
            throw AssertionError.failed("\(message): 期望 \(expected)，实际 \(actual)")
        }
    }

    private static func expectTrue(_ condition: Bool, _ message: String) throws {
        guard condition else {
            throw AssertionError.failed("\(message): 期望 true，实际 false")
        }
    }

    private static func expectFalse(_ condition: Bool, _ message: String) throws {
        guard !condition else {
            throw AssertionError.failed("\(message): 期望 false，实际 true")
        }
    }
}
