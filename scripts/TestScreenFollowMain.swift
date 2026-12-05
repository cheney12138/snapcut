import CoreGraphics
import Foundation

/// 跨屏跟随解析器纯 Core 单元测试入口（不依赖 AppKit）。
/// 由 scripts/test-screen-follow.sh 编译运行：ScreenFollowResolver.swift + 本文件。
@main
struct TestScreenFollowMain {
    static let primaryID: UInt32 = 1
    static let secondaryID: UInt32 = 2
    static let upperID: UInt32 = 3

    static func main() {
        do {
            try test1EmptyAndInvalidScreens()
            try test2InteriorHitsSideBySide()
            try test3SharedVerticalEdgeHalfOpen()
            try test4OuterBottomAndRightEdges()
            try test5SharedCornerRespectsPreferred()
            try test6VerticalStackedScreens()
            try test7DeadZoneNearestEuclideanFallback()
            try test8GlobalRectInteriorOnSecondaryScreens()
            try test9GlobalRectCrossSeamMaxIntersectionArea()
            try test10GlobalRectEqualAreaPrefersPreferredDisplay()
            try test11GlobalRectOffscreenMidpointFallback()
            try test12GlobalRectEmptyOrInvalidFallbacks()
            print("[TestScreenFollow] ALL PASS ✅")
        } catch {
            print("[TestScreenFollow] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：空屏幕列表与无效矩形

    static func test1EmptyAndInvalidScreens() throws {
        print("[TestScreenFollow] 场景1: 空屏幕列表与无效矩形过滤")
        try expectNil(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 100, y: 100), screens: []),
            "空列表应返回 nil"
        )
        let invalid = [
            ScreenFrameDescriptor(displayID: 10, frame: .zero),
            ScreenFrameDescriptor(displayID: 11, frame: CGRect(x: 0, y: 0, width: -100, height: 800)),
            ScreenFrameDescriptor(displayID: 12, frame: CGRect(x: 0, y: 0, width: 800, height: 0)),
        ]
        try expectNil(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 100, y: 100), screens: invalid, preferredDisplayID: 10),
            "仅包含零/负尺寸矩形时应返回 nil"
        )
    }

    // MARK: - 场景 2：左右双屏常规屏内命中

    static func test2InteriorHitsSideBySide() throws {
        print("[TestScreenFollow] 场景2: 左右双屏常规屏内点命中对应显示器")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 800, y: 500), screens: screens),
            primaryID,
            "左屏内部应命中主屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 2500, y: 500), screens: screens),
            secondaryID,
            "右屏内部应命中副屏"
        )
    }

    // MARK: - 场景 3：相邻双屏共享竖边精确归属半开区间

    static func test3SharedVerticalEdgeHalfOpen() throws {
        print("[TestScreenFollow] 场景3: 相邻双屏共享竖边 x == 1728 精确命中右侧屏 [1728, 3648)")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 1728, y: 500), screens: screens, preferredDisplayID: primaryID),
            secondaryID,
            "共享竖边 x == 1728 落入右屏半开区间，即使 preferred 为主屏也应命中副屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 1727.5, y: 500), screens: screens, preferredDisplayID: secondaryID),
            primaryID,
            "共享竖边左侧 0.5pt 落入左屏半开区间，应命中主屏"
        )
    }

    // MARK: - 场景 4：核心回归——副屏最底边 y == minY 与最右边 x == maxX

    static func test4OuterBottomAndRightEdges() throws {
        print("[TestScreenFollow] 场景4: 副屏最底缘 (y == minY) 与最右缘 (x == maxX) 不落空回退主屏")
        let alignedScreens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 2500, y: 0), screens: alignedScreens),
            secondaryID,
            "副屏最底缘 (2500, 0) 应命中副屏而非落空"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 3648, y: 500), screens: alignedScreens),
            secondaryID,
            "副屏最右缘 (3648, 500) 应命中副屏而非落空"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 3648, y: 0), screens: alignedScreens),
            secondaryID,
            "副屏右下角 (3648, 0) 应命中副屏"
        )

        let offsetScreens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: -120, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 2500, y: -120), screens: offsetScreens),
            secondaryID,
            "纵向偏移副屏最底缘 (2500, -120) 应命中副屏"
        )
    }

    // MARK: - 场景 5：共享角点保持 preferredDisplayID 防抖动

    static func test5SharedCornerRespectsPreferred() throws {
        print("[TestScreenFollow] 场景5: 共享角点 (1728, 0) 保持 preferredDisplayID 不乒乓跳屏")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        let sharedCorner = CGPoint(x: 1728, y: 0)
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: sharedCorner, screens: screens, preferredDisplayID: primaryID),
            primaryID,
            "当前在主屏时，共享角点 (1728, 0) 应保持主屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: sharedCorner, screens: screens, preferredDisplayID: secondaryID),
            secondaryID,
            "当前在副屏时，共享角点 (1728, 0) 应保持副屏"
        )
    }

    // MARK: - 场景 6：上下叠放双屏

    static func test6VerticalStackedScreens() throws {
        print("[TestScreenFollow] 场景6: 上下叠放双屏共享横边 y == 1117 与顶边 y == 2557 归属")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: upperID, frame: CGRect(x: 0, y: 1117, width: 2560, height: 1440)),
        ]
        // 主屏 (y: 0...1117) 与上屏 (y: 1117...2557) 在共享横边重合段 x=500 处，半开区间 y <= 1117 命中主屏
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 500, y: 1117), screens: screens),
            primaryID,
            "重叠共享横边 (500, 1117) 按半开区间归属主屏"
        )
        // 上屏独有的底缘延伸段 x=2000, y=1117 走闭区间精确命中上屏
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 2000, y: 1117), screens: screens),
            upperID,
            "上屏非重叠底缘 (2000, 1117) 应命中上屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 500, y: 1117.5), screens: screens),
            upperID,
            "越过共享横边进入上屏 (500, 1117.5) 应命中上屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 1200, y: 2557), screens: screens),
            upperID,
            "上屏最顶边 (1200, 2557) 应命中上屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 2560, y: 2557), screens: screens),
            upperID,
            "上屏右上角 (2560, 2557) 应命中上屏"
        )
    }

    // MARK: - 场景 7：异形错位死区与最近欧氏距离兜底

    static func test7DeadZoneNearestEuclideanFallback() throws {
        print("[TestScreenFollow] 场景7: 异形多屏错位死区按最近欧氏距离命中副屏")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 2500, y: -1.5), screens: screens, preferredDisplayID: primaryID),
            secondaryID,
            "副屏下方 1.5pt 死区 (2500, -1.5) 应按最近距离命中副屏"
        )

        // 等距缝隙（例如左右两屏中间留 10pt 逻辑间隙，落点恰好居中）时优先保持 preferredDisplayID
        let gappedScreens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1000, height: 800)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1010, y: 0, width: 1000, height: 800)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(at: CGPoint(x: 1005, y: 400), screens: gappedScreens, preferredDisplayID: secondaryID),
            secondaryID,
            "等距死区应优先保留 preferredDisplayID"
        )
    }

    // MARK: - 场景 8：全局矩形落在右侧 / 左侧负坐标 / 上方正 Y 副屏内部

    static func test8GlobalRectInteriorOnSecondaryScreens() throws {
        print("[TestScreenFollow] 场景8: 全局矩形落在右侧/左侧负坐标/上方副屏内部精确命中对应副屏")
        let rightScreens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: CGRect(x: 2000, y: 300, width: 400, height: 300), screens: rightScreens),
            secondaryID,
            "右侧副屏内部矩形应命中右侧副屏"
        )

        let leftScreens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: CGRect(x: -1200, y: 200, width: 320, height: 240), screens: leftScreens),
            secondaryID,
            "左侧负坐标副屏内部矩形应命中左侧副屏"
        )

        let upperScreens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: upperID, frame: CGRect(x: 0, y: 1117, width: 2560, height: 1440)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: CGRect(x: 400, y: 1500, width: 500, height: 400), screens: upperScreens),
            upperID,
            "上方正 Y 副屏内部矩形应命中上方副屏"
        )
    }

    // MARK: - 场景 9：跨接缝矩形（副屏占 95%、主屏擦边 5%）命中面积更大的副屏

    static func test9GlobalRectCrossSeamMaxIntersectionArea() throws {
        print("[TestScreenFollow] 场景9: 跨接缝矩形（95% 在副屏、5% 擦边主屏）命中副屏而非 screens[0]")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        // 宽度 100：[1723, 1823)，其中 [1723, 1728) 占主屏 5%，[1728, 1823) 占副屏 95%
        let seamRect = CGRect(x: 1723, y: 300, width: 100, height: 200)
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: seamRect, screens: screens),
            secondaryID,
            "副屏占比更大时不应被 screens[0] 主屏截胡"
        )
        // 即使擦边只有 1pt 也不应误判为主屏
        let onePtSeamRect = CGRect(x: 1727, y: 300, width: 300, height: 200)
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: onePtSeamRect, screens: screens, preferredDisplayID: primaryID),
            secondaryID,
            "1pt 擦边主屏、299pt 在副屏时应命中副屏"
        )
    }

    // MARK: - 场景 10：跨接缝面积相等时优先 preferredDisplayID

    static func test10GlobalRectEqualAreaPrefersPreferredDisplay() throws {
        print("[TestScreenFollow] 场景10: 跨接缝交集面积相等时优先 preferredDisplayID")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        // 对称跨越 x = 1728：左右各 50pt
        let symmetricRect = CGRect(x: 1678, y: 300, width: 100, height: 200)
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: symmetricRect, screens: screens, preferredDisplayID: secondaryID),
            secondaryID,
            "交集面积相等且 preferred 为副屏时应命中副屏"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: symmetricRect, screens: screens, preferredDisplayID: primaryID),
            primaryID,
            "交集面积相等且 preferred 为主屏时应命中主屏"
        )
    }

    // MARK: - 场景 11：完全出屏矩形按中点回退最近屏

    static func test11GlobalRectOffscreenMidpointFallback() throws {
        print("[TestScreenFollow] 场景11: 完全出屏矩形按中点回退到最近屏")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        let offscreenBelowSecondary = CGRect(x: 2400, y: -300, width: 200, height: 150)
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: offscreenBelowSecondary, screens: screens, preferredDisplayID: primaryID),
            secondaryID,
            "副屏下方完全出屏矩形按中点最近距离应回退命中副屏"
        )
        // 仅边界外接触（交集面积 0）同样走中点回退
        let touchingRightEdge = CGRect(x: 3648, y: 400, width: 100, height: 100)
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: touchingRightEdge, screens: screens),
            secondaryID,
            "仅触及副屏右边缘的出屏矩形应回退命中副屏"
        )
    }

    // MARK: - 场景 12：空/零尺寸/无效矩形优先 preferredDisplayID 兜底 screens[0]

    static func test12GlobalRectEmptyOrInvalidFallbacks() throws {
        print("[TestScreenFollow] 场景12: 空/零尺寸/无效矩形优先 preferredDisplayID 并兜底 screens[0]")
        let screens = [
            ScreenFrameDescriptor(displayID: primaryID, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117)),
            ScreenFrameDescriptor(displayID: secondaryID, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080)),
        ]
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: .zero, screens: screens, preferredDisplayID: secondaryID),
            secondaryID,
            "零尺寸矩形传入有效 preferredDisplayID 时应优先返回 preferredDisplayID"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: CGRect(x: 100, y: 100, width: 0, height: 50), screens: screens, preferredDisplayID: 999),
            primaryID,
            "无效 preferredDisplayID 且矩形零宽时应兜底返回 screens[0]"
        )
        try expectEqual(
            ScreenFollowResolver.resolveDisplayID(for: .null, screens: screens),
            primaryID,
            "CGRect.null 且无 preferredDisplayID 时应兜底返回 screens[0]"
        )
        try expectNil(
            ScreenFollowResolver.resolveDisplayID(for: CGRect(x: 10, y: 10, width: 100, height: 100), screens: []),
            "屏幕列表为空时应返回 nil"
        )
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

    private static func expectNil<T>(_ actual: T?, _ message: String) throws {
        guard actual == nil else {
            throw AssertionError.failed("\(message): 期望 nil，实际 \(String(describing: actual))")
        }
    }
}
