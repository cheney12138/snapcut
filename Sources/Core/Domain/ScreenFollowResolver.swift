import CoreGraphics
import Foundation

struct ScreenFrameDescriptor: Equatable, Sendable {
    let displayID: UInt32
    let frame: CGRect

    init(displayID: UInt32, frame: CGRect) {
        self.displayID = displayID
        self.frame = frame
    }
}

enum ScreenFollowResolver {
    /// 根据全局鼠标坐标（AppKit 全局坐标，Y 向上）解析目标显示器 ID：
    /// 1. 半开区间精确命中：`mouse.x >= frame.minX && mouse.x < frame.maxX && mouse.y > frame.minY && mouse.y <= frame.maxY`
    ///    （与 Cocoa `NSMouseInRect(..., false)` 口径一致，相邻屏幕共享边互不重叠）；
    /// 2. 外沿闭区间命中（覆盖光标停在屏幕最底缘 `y == minY` 或最右缘 `x == maxX` 时的 1px 边界，彻底杜绝落空回退到主屏）：
    ///    若传入 `preferredDisplayID` 且该屏闭区间（`minX...maxX`、`minY...maxY`）包含 `mouse`，优先返回 `preferredDisplayID`（防共享角点抖动）；
    ///    否则返回首个闭区间包含 `mouse` 的屏幕；
    /// 3. 最近屏幕兜底（缩放取整或异形多屏错位死区）：计算点到各屏矩形的欧氏距离平方（`dx*dx + dy*dy`），返回最近屏幕（距离相同时优先 `preferredDisplayID`）。
    static func resolveDisplayID(
        at mouse: CGPoint,
        screens: [ScreenFrameDescriptor],
        preferredDisplayID: UInt32? = nil
    ) -> UInt32? {
        let validScreens = screens.filter {
            !$0.frame.isNull && !$0.frame.isInfinite
                && $0.frame.size.width > 0 && $0.frame.size.height > 0
        }
        guard !validScreens.isEmpty else { return nil }

        // 1. 半开区间精确命中（等价 NSMouseInRect(mouse, frame, false)）
        if let exact = validScreens.first(where: { halfOpenContains(mouse, in: $0.frame) }) {
            return exact.displayID
        }

        // 2. 闭区间命中（覆盖最底缘 y == minY 与最右缘 x == maxX）
        if let preferredDisplayID,
           let preferred = validScreens.first(where: {
               $0.displayID == preferredDisplayID && closedContains(mouse, in: $0.frame)
           }) {
            return preferred.displayID
        }
        if let closed = validScreens.first(where: { closedContains(mouse, in: $0.frame) }) {
            return closed.displayID
        }

        // 3. 最近屏幕欧氏距离平方兜底
        var bestID = validScreens[0].displayID
        var bestDistSq = distanceSquared(from: mouse, to: validScreens[0].frame)
        for screen in validScreens.dropFirst() {
            let distSq = distanceSquared(from: mouse, to: screen.frame)
            if distSq < bestDistSq || (distSq == bestDistSq && screen.displayID == preferredDisplayID) {
                bestDistSq = distSq
                bestID = screen.displayID
            }
        }
        return bestID
    }

    /// 根据全局矩形（AppKit 全局坐标，Y 向上）解析所属显示器 ID：
    /// 1. 优先选交集面积最大的有效屏（面积差 <= 1e-6 时优先 `preferredDisplayID`），避免接缝 1pt 擦边误命中主屏；
    /// 2. 所有屏交集面积均为 0（完全出屏或仅边界相接）时，按矩形中点回退到点解析；
    /// 3. 矩形无效或宽高 <= 0 时优先返回 `preferredDisplayID`（若有效），否则返回首个有效屏。
    static func resolveDisplayID(
        for globalRect: CGRect,
        screens: [ScreenFrameDescriptor],
        preferredDisplayID: UInt32? = nil
    ) -> UInt32? {
        let validScreens = screens.filter {
            !$0.frame.isNull && !$0.frame.isInfinite
                && $0.frame.size.width > 0 && $0.frame.size.height > 0
        }
        guard !validScreens.isEmpty else { return nil }

        let rectValid = !globalRect.isNull && !globalRect.isInfinite
            && globalRect.size.width > 0 && globalRect.size.height > 0
        guard rectValid else {
            if let preferredDisplayID,
               validScreens.contains(where: { $0.displayID == preferredDisplayID }) {
                return preferredDisplayID
            }
            return validScreens[0].displayID
        }

        let areas: [(displayID: UInt32, area: CGFloat)] = validScreens.map { screen in
            let inter = screen.frame.intersection(globalRect)
            let area: CGFloat = (!inter.isNull && !inter.isEmpty) ? (inter.width * inter.height) : 0
            return (screen.displayID, area)
        }
        let maxArea = areas.map(\.area).max() ?? 0
        if maxArea > 0 {
            if let preferredDisplayID,
               areas.contains(where: { $0.displayID == preferredDisplayID && (maxArea - $0.area) <= 1e-6 }) {
                return preferredDisplayID
            }
            if let best = areas.first(where: { $0.area == maxArea }) {
                return best.displayID
            }
        }

        return resolveDisplayID(
            at: CGPoint(x: globalRect.midX, y: globalRect.midY),
            screens: validScreens,
            preferredDisplayID: preferredDisplayID
        )
    }

    private static func halfOpenContains(_ point: CGPoint, in frame: CGRect) -> Bool {
        point.x >= frame.minX && point.x < frame.maxX
            && point.y > frame.minY && point.y <= frame.maxY
    }

    private static func closedContains(_ point: CGPoint, in frame: CGRect) -> Bool {
        point.x >= frame.minX && point.x <= frame.maxX
            && point.y >= frame.minY && point.y <= frame.maxY
    }

    private static func distanceSquared(from point: CGPoint, to frame: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < frame.minX {
            dx = frame.minX - point.x
        } else if point.x > frame.maxX {
            dx = point.x - frame.maxX
        } else {
            dx = 0
        }

        let dy: CGFloat
        if point.y < frame.minY {
            dy = frame.minY - point.y
        } else if point.y > frame.maxY {
            dy = point.y - frame.maxY
        } else {
            dy = 0
        }

        return dx * dx + dy * dy
    }
}
