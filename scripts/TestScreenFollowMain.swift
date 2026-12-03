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
