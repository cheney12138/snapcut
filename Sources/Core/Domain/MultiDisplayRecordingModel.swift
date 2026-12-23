import CoreGraphics
import Foundation

/// 参与双屏同时录制的单块显示器描述（纯领域值类型，承载 AppKit 全局 Y-up 逻辑坐标与缩放比例）
public struct DisplayRecordingDescriptor: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let displayName: String
    /// AppKit 全局逻辑坐标（Y-up）
    public let frameGlobal: CGRect
    public let backingScale: CGFloat
    public let isMain: Bool
    public let preferDisplayP3: Bool

    public init(
        displayID: CGDirectDisplayID,
        displayName: String,
        frameGlobal: CGRect,
        backingScale: CGFloat,
        isMain: Bool = false,
        preferDisplayP3: Bool = false
    ) {
        self.displayID = displayID
        self.displayName = displayName
        self.frameGlobal = frameGlobal
        self.backingScale = backingScale
        self.isMain = isMain
        self.preferDisplayP3 = preferDisplayP3
    }

    /// 显示器原生像素尺寸（至少 16×16）
    public var nativePixelSize: CGSize {
        let scale = backingScale.isFinite ? max(1, backingScale) : 1
        let rawWidth = (frameGlobal.width.isFinite ? frameGlobal.width : 0) * scale
        let rawHeight = (frameGlobal.height.isFinite ? frameGlobal.height : 0) * scale
        return CGSize(
            width: max(16, rawWidth.rounded()),
            height: max(16, rawHeight.rounded())
        )
    }

    fileprivate var isValidForPlanning: Bool {
        frameGlobal.origin.x.isFinite
            && frameGlobal.origin.y.isFinite
            && frameGlobal.width.isFinite
            && frameGlobal.height.isFinite
            && frameGlobal.width > 0
            && frameGlobal.height > 0
            && backingScale.isFinite
    }
}

/// 双屏合画拼接方向
public enum MultiDisplayArrangement: String, Codable, Sendable, CaseIterable {
    case horizontal
    case vertical
}

/// 双屏合画中单块显示器对应的采集与画布落位描述
public struct MultiDisplaySlotLayout: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let displayName: String
    public let sourceFrameGlobal: CGRect
    public let backingScale: CGFloat
    public let preferDisplayP3: Bool
    /// 采集像素宽（严格偶数，>= 16）
    public let capturePixelWidth: Int
    /// 采集像素高（严格偶数，>= 16）
    public let capturePixelHeight: Int
    /// 画布 Y-down 原点左上像素矩形（宽 == capturePixelWidth，高 == capturePixelHeight）
    public let destinationPixelRect: CGRect

    public init(
        displayID: CGDirectDisplayID,
        displayName: String,
        sourceFrameGlobal: CGRect,
        backingScale: CGFloat,
        preferDisplayP3: Bool,
        capturePixelWidth: Int,
        capturePixelHeight: Int,
        destinationPixelRect: CGRect
    ) {
        self.displayID = displayID
        self.displayName = displayName
        self.sourceFrameGlobal = sourceFrameGlobal
        self.backingScale = backingScale
        self.preferDisplayP3 = preferDisplayP3
        self.capturePixelWidth = capturePixelWidth
        self.capturePixelHeight = capturePixelHeight
        self.destinationPixelRect = destinationPixelRect
    }
}

/// 双屏同时录制合画布局（纯几何规划与坐标映射，不感知 ScreenCaptureKit / Metal / CoreImage）
public struct MultiDisplayRecordingLayout: Equatable, Sendable {
    public let arrangement: MultiDisplayArrangement
    /// 合成画布像素宽（严格偶数）
    public let canvasPixelWidth: Int
    /// 合成画布像素高（严格偶数）
    public let canvasPixelHeight: Int
    /// 两块屏之间的分隔缝像素宽/高（严格偶数，默认 4）
    public let separatorPixels: Int
    public let slots: [MultiDisplaySlotLayout]

    public init(
        arrangement: MultiDisplayArrangement,
        canvasPixelWidth: Int,
        canvasPixelHeight: Int,
        separatorPixels: Int = 4,
        slots: [MultiDisplaySlotLayout]
    ) {
        self.arrangement = arrangement
        self.canvasPixelWidth = canvasPixelWidth
        self.canvasPixelHeight = canvasPixelHeight
        self.separatorPixels = separatorPixels
        self.slots = slots
    }

    public var primaryDisplayID: CGDirectDisplayID {
        slots.first?.displayID ?? 0
    }

    public var displayIDs: [CGDirectDisplayID] {
        slots.map(\.displayID)
    }

    public var preferDisplayP3: Bool {
        slots.contains(where: \.preferDisplayP3)
    }

    public func slot(forDisplayID displayID: CGDirectDisplayID) -> MultiDisplaySlotLayout? {
        slots.first { $0.displayID == displayID }
    }

    /// 根据两块显示器在全局坐标系中的中心相对位置推断拼接方向
    public static func inferArrangement(
        first: DisplayRecordingDescriptor,
        second: DisplayRecordingDescriptor
    ) -> MultiDisplayArrangement {
        let dx = abs(first.frameGlobal.midX - second.frameGlobal.midX)
        let dy = abs(first.frameGlobal.midY - second.frameGlobal.midY)
        return dx >= dy ? .horizontal : .vertical
    }

    /// 从多块显示器中自动选出默认双屏组合 `[primaryID, nearestNeighborID]`
    public static func defaultPairSelection(
        from allDisplays: [DisplayRecordingDescriptor],
        preferredPrimaryDisplayID: CGDirectDisplayID?
    ) -> [CGDirectDisplayID] {
        var seenIDs = Set<CGDirectDisplayID>()
        var validDisplays: [DisplayRecordingDescriptor] = []
        validDisplays.reserveCapacity(allDisplays.count)
        for display in allDisplays where display.isValidForPlanning {
            if seenIDs.insert(display.displayID).inserted {
                validDisplays.append(display)
            }
        }
        guard validDisplays.count >= 2 else { return [] }

        let primary: DisplayRecordingDescriptor
        if let preferredPrimaryDisplayID,
           let matched = validDisplays.first(where: { $0.displayID == preferredPrimaryDisplayID }) {
            primary = matched
        } else if let mainDisplay = validDisplays.first(where: { $0.isMain }) {
            primary = mainDisplay
        } else {
            primary = validDisplays[0]
        }

        let candidates = validDisplays.filter { $0.displayID != primary.displayID }
        guard let second = candidates.min(by: { lhs, rhs in
            let lhsDX = lhs.frameGlobal.midX - primary.frameGlobal.midX
            let lhsDY = lhs.frameGlobal.midY - primary.frameGlobal.midY
            let lhsDistSq = lhsDX * lhsDX + lhsDY * lhsDY

            let rhsDX = rhs.frameGlobal.midX - primary.frameGlobal.midX
            let rhsDY = rhs.frameGlobal.midY - primary.frameGlobal.midY
            let rhsDistSq = rhsDX * rhsDX + rhsDY * rhsDY

            if abs(lhsDistSq - rhsDistSq) > 1e-6 {
                return lhsDistSq < rhsDistSq
            }

            let lhsArea = lhs.frameGlobal.width * lhs.frameGlobal.height
            let rhsArea = rhs.frameGlobal.width * rhs.frameGlobal.height
            if abs(lhsArea - rhsArea) > 1e-6 {
                return lhsArea > rhsArea
            }

            return lhs.displayID < rhs.displayID
        }) else {
            return []
        }

        return [primary.displayID, second.displayID]
    }

    /// 规划双屏合画布局（保证 H.264 偶数宽高、等高/等宽对齐不拉扯变形、异构缩放不虚糊放大、长边受画质档位封顶）
    public static func plan(
        displays: [DisplayRecordingDescriptor],
        quality: RecordingQuality,
        arrangementOverride: MultiDisplayArrangement? = nil,
        swappedOrder: Bool = false,
        separatorPixels: Int = 4
    ) -> MultiDisplayRecordingLayout? {
        guard displays.count == 2 else { return nil }
        guard displays[0].displayID != displays[1].displayID else { return nil }
        guard displays[0].isValidForPlanning, displays[1].isValidForPlanning else { return nil }

        let arrangement = arrangementOverride ?? inferArrangement(first: displays[0], second: displays[1])

        var ordered = displays.sorted { lhs, rhs in
            switch arrangement {
            case .horizontal:
                if lhs.frameGlobal.minX != rhs.frameGlobal.minX {
                    return lhs.frameGlobal.minX < rhs.frameGlobal.minX
                }
                if lhs.frameGlobal.maxY != rhs.frameGlobal.maxY {
                    return lhs.frameGlobal.maxY > rhs.frameGlobal.maxY
                }
                return lhs.displayID < rhs.displayID
            case .vertical:
                if lhs.frameGlobal.maxY != rhs.frameGlobal.maxY {
                    return lhs.frameGlobal.maxY > rhs.frameGlobal.maxY
                }
                if lhs.frameGlobal.minX != rhs.frameGlobal.minX {
                    return lhs.frameGlobal.minX < rhs.frameGlobal.minX
                }
                return lhs.displayID < rhs.displayID
            }
        }
        if swappedOrder {
            ordered.swapAt(0, 1)
        }

        let d0 = ordered[0]
        let d1 = ordered[1]
        let size0 = d0.nativePixelSize
        let size1 = d1.nativePixelSize
        let w0 = Double(size0.width)
        let h0 = Double(size0.height)
        let w1 = Double(size1.width)
        let h1 = Double(size1.height)

        let sep = max(0, separatorPixels - (separatorPixels % 2))
        let capInt = quality.dualDisplayMaxLongEdge
        let cap = Double(capInt)

        switch arrangement {
        case .horizontal:
            let hRef = min(h0, h1)
            let rw0 = w0 * hRef / h0
            let rw1 = w1 * hRef / h1
            let scale = min(
                1.0,
                (cap - Double(sep)) / max(1.0, rw0 + rw1),
                cap / max(1.0, hRef)
            )
            let slotH = min(evenDown(capInt, min: 16), evenDown(Int((hRef * scale).rounded()), min: 16))
            var slot0W = evenDown(Int((rw0 * scale).rounded()), min: 16)
            var slot1W = evenDown(Int((rw1 * scale).rounded()), min: 16)

            while slot0W + sep + slot1W > capInt {
                if slot0W >= slot1W, slot0W > 16 {
                    slot0W -= 2
                } else if slot1W > 16 {
                    slot1W -= 2
                } else {
                    break
                }
            }

            let rect0 = CGRect(x: 0, y: 0, width: slot0W, height: slotH)
            let rect1 = CGRect(x: slot0W + sep, y: 0, width: slot1W, height: slotH)
            let slot0 = MultiDisplaySlotLayout(
                displayID: d0.displayID,
                displayName: d0.displayName,
                sourceFrameGlobal: d0.frameGlobal,
                backingScale: d0.backingScale,
                preferDisplayP3: d0.preferDisplayP3,
                capturePixelWidth: slot0W,
                capturePixelHeight: slotH,
                destinationPixelRect: rect0
            )
            let slot1 = MultiDisplaySlotLayout(
                displayID: d1.displayID,
                displayName: d1.displayName,
                sourceFrameGlobal: d1.frameGlobal,
                backingScale: d1.backingScale,
                preferDisplayP3: d1.preferDisplayP3,
                capturePixelWidth: slot1W,
                capturePixelHeight: slotH,
                destinationPixelRect: rect1
            )
            return MultiDisplayRecordingLayout(
                arrangement: .horizontal,
                canvasPixelWidth: slot0W + sep + slot1W,
                canvasPixelHeight: slotH,
                separatorPixels: sep,
                slots: [slot0, slot1]
            )

        case .vertical:
            let wRef = min(w0, w1)
            let rh0 = h0 * wRef / w0
            let rh1 = h1 * wRef / w1
            let scale = min(
                1.0,
                (cap - Double(sep)) / max(1.0, rh0 + rh1),
                cap / max(1.0, wRef)
            )
            let slotW = min(evenDown(capInt, min: 16), evenDown(Int((wRef * scale).rounded()), min: 16))
            var slot0H = evenDown(Int((rh0 * scale).rounded()), min: 16)
            var slot1H = evenDown(Int((rh1 * scale).rounded()), min: 16)

            while slot0H + sep + slot1H > capInt {
                if slot0H >= slot1H, slot0H > 16 {
                    slot0H -= 2
                } else if slot1H > 16 {
                    slot1H -= 2
                } else {
                    break
                }
            }

            let rect0 = CGRect(x: 0, y: 0, width: slotW, height: slot0H)
            let rect1 = CGRect(x: 0, y: slot0H + sep, width: slotW, height: slot1H)
            let slot0 = MultiDisplaySlotLayout(
                displayID: d0.displayID,
                displayName: d0.displayName,
                sourceFrameGlobal: d0.frameGlobal,
                backingScale: d0.backingScale,
                preferDisplayP3: d0.preferDisplayP3,
                capturePixelWidth: slotW,
                capturePixelHeight: slot0H,
                destinationPixelRect: rect0
            )
            let slot1 = MultiDisplaySlotLayout(
                displayID: d1.displayID,
                displayName: d1.displayName,
                sourceFrameGlobal: d1.frameGlobal,
                backingScale: d1.backingScale,
                preferDisplayP3: d1.preferDisplayP3,
                capturePixelWidth: slotW,
                capturePixelHeight: slot1H,
                destinationPixelRect: rect1
            )
            return MultiDisplayRecordingLayout(
                arrangement: .vertical,
                canvasPixelWidth: slotW,
                canvasPixelHeight: slot0H + sep + slot1H,
                separatorPixels: sep,
                slots: [slot0, slot1]
            )
        }
    }

    /// 将 AppKit 全局逻辑坐标（Y-up）映射为合成画布上的归一化坐标（Y-down，各分量钳制在 [0, 1]）
    ///
    /// 用于把双屏录制期间的鼠标点击坐标映射为统一的点击涟漪/遥测归一化坐标；不在任一录制屏内返回 `nil`。
    public func mapGlobalPointToNormalizedCanvas(_ globalPoint: CGPoint) -> CGPoint? {
        guard globalPoint.x.isFinite, globalPoint.y.isFinite else { return nil }
        guard canvasPixelWidth > 0, canvasPixelHeight > 0 else { return nil }

        let matchedSlot = slots.first(where: { $0.sourceFrameGlobal.contains(globalPoint) })
            ?? slots.first(where: { slot in
                let f = slot.sourceFrameGlobal
                return globalPoint.x >= f.minX
                    && globalPoint.x <= f.maxX
                    && globalPoint.y >= f.minY
                    && globalPoint.y <= f.maxY
            })

        guard let slot = matchedSlot else { return nil }
        let frame = slot.sourceFrameGlobal
        guard frame.width > 0, frame.height > 0 else { return nil }

        let u = min(1.0, max(0.0, (globalPoint.x - frame.minX) / frame.width))
        let v = min(1.0, max(0.0, (frame.maxY - globalPoint.y) / frame.height))

        let canvasX = slot.destinationPixelRect.minX + u * slot.destinationPixelRect.width
        let canvasY = slot.destinationPixelRect.minY + v * slot.destinationPixelRect.height

        let normX = min(1.0, max(0.0, canvasX / CGFloat(canvasPixelWidth)))
        let normY = min(1.0, max(0.0, canvasY / CGFloat(canvasPixelHeight)))
        return CGPoint(x: normX, y: normY)
    }

    private static func evenDown(_ value: Int, min minValue: Int) -> Int {
        let clamped = max(minValue, value)
        return clamped - (clamped % 2)
    }
}
