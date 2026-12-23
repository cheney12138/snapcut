import CoreGraphics
import CoreVideo
import Foundation

@main
struct TestMultiDisplayCompositorMain {
    enum TestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case .failed(let msg): return msg
            }
        }
    }

    private struct BGRAPixel {
        let b: UInt8
        let g: UInt8
        let r: UInt8
        let a: UInt8
    }

    static func main() {
        do {
            try runAll()
            print("[TestMultiDisplayCompositor] ALL 5 SCENARIOS PASS ✅")
        } catch {
            print("[TestMultiDisplayCompositor] FAILED ❌: \(error)")
            exit(1)
        }
    }

    private static func runAll() throws {
        try test1HorizontalCompositionAndSeparator()
        try test2VerticalCompositionTopRedBottomBlueNoFlip()
        try test3PartialFrameSlot1NilFallback()
        try test4SlightlyMismatchedInputFrameAspectFit()
        try test5MakeThumbnailValidDimensions()
    }

    // MARK: - 场景

    private static func test1HorizontalCompositionAndSeparator() throws {
        let layout = makeHorizontalLayout(slot0W: 100, slot1W: 120, height: 80, separator: 4)
        let compositor = MultiDisplayFrameCompositor(layout: layout)

        let redBuf = try makeSolidBGRAPixelBuffer(width: 100, height: 80, b: 0, g: 0, r: 255, a: 255)
        let blueBuf = try makeSolidBGRAPixelBuffer(width: 120, height: 80, b: 255, g: 0, r: 0, a: 255)
        let outBuf = try makeOutputBGRAPixelBuffer(width: layout.canvasPixelWidth, height: layout.canvasPixelHeight)

        try assertTrue(compositor.compose(frames: [redBuf, blueBuf], into: outBuf), "横向合成应返回 true")
        try assertEqual(CVPixelBufferGetWidth(outBuf), 224, "横向画布宽")
        try assertEqual(CVPixelBufferGetHeight(outBuf), 80, "横向画布高")

        // Slot 0：左侧应为纯红（验证 BGRA 通道无反转）
        try assertPixelClose(outBuf, x: 2, y: 2, r: 255, g: 0, b: 0, label: "横向 Slot 0 左上角应为红色")
        try assertPixelClose(outBuf, x: 50, y: 40, r: 255, g: 0, b: 0, label: "横向 Slot 0 中心应为红色")
        try assertPixelClose(outBuf, x: 98, y: 78, r: 255, g: 0, b: 0, label: "横向 Slot 0 右下角应为红色")

        // 4px 垂直分隔缝：x = 100...103 应为深炭色 #141416 (20, 20, 22)
        for sx in 100...103 {
            try assertPixelClose(outBuf, x: sx, y: 10, r: 20, g: 20, b: 22, tolerance: 3, label: "分隔缝 x=\(sx) y=10")
            try assertPixelClose(outBuf, x: sx, y: 70, r: 20, g: 20, b: 22, tolerance: 3, label: "分隔缝 x=\(sx) y=70")
        }

        // Slot 1：右侧应为纯蓝
        try assertPixelClose(outBuf, x: 105, y: 2, r: 0, g: 0, b: 255, label: "横向 Slot 1 左上角应为蓝色")
        try assertPixelClose(outBuf, x: 164, y: 40, r: 0, g: 0, b: 255, label: "横向 Slot 1 中心应为蓝色")
        try assertPixelClose(outBuf, x: 222, y: 78, r: 0, g: 0, b: 255, label: "横向 Slot 1 右下角应为蓝色")
    }

    private static func test2VerticalCompositionTopRedBottomBlueNoFlip() throws {
        // Y-down 布局：Slot 0 在顶部 y=0..<80，分隔缝 y=80..<84，Slot 1 在底部 y=84..<144
        let layout = makeVerticalLayout(width: 100, slot0H: 80, slot1H: 60, separator: 4)
        let compositor = MultiDisplayFrameCompositor(layout: layout)

        let redBuf = try makeSolidBGRAPixelBuffer(width: 100, height: 80, b: 0, g: 0, r: 255, a: 255)
        let blueBuf = try makeSolidBGRAPixelBuffer(width: 100, height: 60, b: 255, g: 0, r: 0, a: 255)
        let outBuf = try makeOutputBGRAPixelBuffer(width: layout.canvasPixelWidth, height: layout.canvasPixelHeight)

        try assertTrue(compositor.compose(frames: [redBuf, blueBuf], into: outBuf), "纵向合成应返回 true")
        try assertEqual(CVPixelBufferGetWidth(outBuf), 100, "纵向画布宽")
        try assertEqual(CVPixelBufferGetHeight(outBuf), 144, "纵向画布高")

        // CVPixelBuffer 内存行 0 在画布顶部：上红下蓝严格证明 CoreImage Y-up ↔ Y-down 翻转无倒置
        try assertPixelClose(outBuf, x: 50, y: 10, r: 255, g: 0, b: 0, label: "纵向顶部 y=10 应为红色 (Slot 0)")
        try assertPixelClose(outBuf, x: 50, y: 78, r: 255, g: 0, b: 0, label: "纵向顶部底缘 y=78 应为红色 (Slot 0)")

        for sy in 80...83 {
            try assertPixelClose(outBuf, x: 20, y: sy, r: 20, g: 20, b: 22, tolerance: 3, label: "纵向水平分隔缝 y=\(sy)")
            try assertPixelClose(outBuf, x: 80, y: sy, r: 20, g: 20, b: 22, tolerance: 3, label: "纵向水平分隔缝右侧 y=\(sy)")
        }

        try assertPixelClose(outBuf, x: 50, y: 85, r: 0, g: 0, b: 255, label: "纵向底部顶缘 y=85 应为蓝色 (Slot 1)")
        try assertPixelClose(outBuf, x: 50, y: 140, r: 0, g: 0, b: 255, label: "纵向底部 y=140 应为蓝色 (Slot 1)")
    }

    private static func test3PartialFrameSlot1NilFallback() throws {
        let layout = makeHorizontalLayout(slot0W: 100, slot1W: 120, height: 80, separator: 4)
        let compositor = MultiDisplayFrameCompositor(layout: layout)

        let redBuf = try makeSolidBGRAPixelBuffer(width: 100, height: 80, b: 0, g: 0, r: 255, a: 255)
        let outBuf = try makeOutputBGRAPixelBuffer(width: layout.canvasPixelWidth, height: layout.canvasPixelHeight)

        try assertTrue(compositor.compose(frames: [redBuf, nil], into: outBuf), "仅 Slot 0 有帧时合成应返回 true")
        try assertPixelClose(outBuf, x: 50, y: 40, r: 255, g: 0, b: 0, label: "仅 Slot 0 有帧时左侧应为红色")
        try assertPixelClose(outBuf, x: 102, y: 40, r: 20, g: 20, b: 22, tolerance: 3, label: "仅 Slot 0 有帧时分隔缝为深炭色")
        try assertPixelClose(outBuf, x: 164, y: 40, r: 20, g: 20, b: 22, tolerance: 3, label: "Slot 1 为 nil 时右侧应为深炭底色")
    }

    private static func test4SlightlyMismatchedInputFrameAspectFit() throws {
        let layout = makeHorizontalLayout(slot0W: 100, slot1W: 120, height: 80, separator: 4)
        let compositor = MultiDisplayFrameCompositor(layout: layout)

        // 输入帧比槽位略大/略小 4px（触发 aspect-fit 分支）
        let redOversized = try makeSolidBGRAPixelBuffer(width: 104, height: 84, b: 0, g: 0, r: 255, a: 255)
        let blueUndersized = try makeSolidBGRAPixelBuffer(width: 116, height: 76, b: 255, g: 0, r: 0, a: 255)
        let outBuf = try makeOutputBGRAPixelBuffer(width: layout.canvasPixelWidth, height: layout.canvasPixelHeight)

        try assertTrue(compositor.compose(frames: [redOversized, blueUndersized], into: outBuf), "轻微尺寸不匹配合成应返回 true")
        try assertPixelClose(outBuf, x: 50, y: 40, r: 255, g: 0, b: 0, label: "aspect-fit Slot 0 中心应为红色")
        try assertPixelClose(outBuf, x: 102, y: 40, r: 20, g: 20, b: 22, tolerance: 3, label: "aspect-fit 裁剪后不可溢出到分隔缝")
        try assertPixelClose(outBuf, x: 164, y: 40, r: 0, g: 0, b: 255, label: "aspect-fit Slot 1 中心应为蓝色")
    }

    private static func test5MakeThumbnailValidDimensions() throws {
        let layout = makeHorizontalLayout(slot0W: 100, slot1W: 120, height: 80, separator: 4)
        let compositor = MultiDisplayFrameCompositor(layout: layout)

        let redBuf = try makeSolidBGRAPixelBuffer(width: 100, height: 80, b: 0, g: 0, r: 255, a: 255)
        let blueBuf = try makeSolidBGRAPixelBuffer(width: 120, height: 80, b: 255, g: 0, r: 0, a: 255)
        let outBuf = try makeOutputBGRAPixelBuffer(width: layout.canvasPixelWidth, height: layout.canvasPixelHeight)

        try assertTrue(compositor.compose(frames: [redBuf, blueBuf], into: outBuf), "缩略图前置合成应返回 true")
        guard let thumbnail = compositor.makeThumbnail(from: outBuf) else {
            throw TestError.failed("makeThumbnail 返回 nil")
        }
        try assertEqual(thumbnail.width, 224, "缩略图宽")
        try assertEqual(thumbnail.height, 80, "缩略图高")
    }

    // MARK: - 布局与像素缓冲区构造工具

    private static func makeHorizontalLayout(
        slot0W: Int,
        slot1W: Int,
        height: Int,
        separator: Int
    ) -> MultiDisplayRecordingLayout {
        let slot0 = MultiDisplaySlotLayout(
            displayID: 1,
            displayName: "Primary",
            sourceFrameGlobal: CGRect(x: 0, y: 0, width: slot0W, height: height),
            backingScale: 1,
            preferDisplayP3: false,
            capturePixelWidth: slot0W,
            capturePixelHeight: height,
            destinationPixelRect: CGRect(x: 0, y: 0, width: slot0W, height: height)
        )
        let slot1 = MultiDisplaySlotLayout(
            displayID: 2,
            displayName: "Secondary",
            sourceFrameGlobal: CGRect(x: slot0W, y: 0, width: slot1W, height: height),
            backingScale: 1,
            preferDisplayP3: false,
            capturePixelWidth: slot1W,
            capturePixelHeight: height,
            destinationPixelRect: CGRect(x: slot0W + separator, y: 0, width: slot1W, height: height)
        )
        return MultiDisplayRecordingLayout(
            arrangement: .horizontal,
            canvasPixelWidth: slot0W + separator + slot1W,
            canvasPixelHeight: height,
            separatorPixels: separator,
            slots: [slot0, slot1]
        )
    }

    private static func makeVerticalLayout(
        width: Int,
        slot0H: Int,
        slot1H: Int,
        separator: Int
    ) -> MultiDisplayRecordingLayout {
        let slot0 = MultiDisplaySlotLayout(
            displayID: 1,
            displayName: "Top",
            sourceFrameGlobal: CGRect(x: 0, y: slot1H, width: width, height: slot0H),
            backingScale: 1,
            preferDisplayP3: false,
            capturePixelWidth: width,
            capturePixelHeight: slot0H,
            destinationPixelRect: CGRect(x: 0, y: 0, width: width, height: slot0H)
        )
        let slot1 = MultiDisplaySlotLayout(
            displayID: 2,
            displayName: "Bottom",
            sourceFrameGlobal: CGRect(x: 0, y: 0, width: width, height: slot1H),
            backingScale: 1,
            preferDisplayP3: false,
            capturePixelWidth: width,
            capturePixelHeight: slot1H,
            destinationPixelRect: CGRect(x: 0, y: slot0H + separator, width: width, height: slot1H)
        )
        return MultiDisplayRecordingLayout(
            arrangement: .vertical,
            canvasPixelWidth: width,
            canvasPixelHeight: slot0H + separator + slot1H,
            separatorPixels: separator,
            slots: [slot0, slot1]
        )
    }

    private static func makeOutputBGRAPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pb else {
            throw TestError.failed("无法创建输出 CVPixelBuffer (\(status))")
        }
        return pb
    }

    private static func makeSolidBGRAPixelBuffer(
        width: Int,
        height: Int,
        b: UInt8,
        g: UInt8,
        r: UInt8,
        a: UInt8
    ) throws -> CVPixelBuffer {
        let pb = try makeOutputBGRAPixelBuffer(width: width, height: height)
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else {
            throw TestError.failed("无法锁定输入 CVPixelBuffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw TestError.failed("输入 CVPixelBuffer baseAddress 为 nil")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let offset = x * 4
                row[offset] = b
                row[offset + 1] = g
                row[offset + 2] = r
                row[offset + 3] = a
            }
        }
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)
        }
        return pb
    }

    private static func readBGRAPixel(_ pb: CVPixelBuffer, x: Int, y: Int) throws -> BGRAPixel {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else {
            throw TestError.failed("无法锁定输出 CVPixelBuffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw TestError.failed("输出 CVPixelBuffer baseAddress 为 nil")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        let offset = x * 4
        return BGRAPixel(
            b: row[offset],
            g: row[offset + 1],
            r: row[offset + 2],
            a: row[offset + 3]
        )
    }

    // MARK: - 断言工具

    private static func assertTrue(
        _ cond: Bool,
        _ msg: String,
        file: String = #file,
        line: Int = #line
    ) throws {
        if !cond {
            throw TestError.failed("\(msg) (\(file):\(line))")
        }
    }

    private static func assertEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ msg: String,
        file: String = #file,
        line: Int = #line
    ) throws {
        if actual != expected {
            throw TestError.failed("\(msg): expected \(expected), got \(actual) (\(file):\(line))")
        }
    }

    private static func assertPixelClose(
        _ pb: CVPixelBuffer,
        x: Int,
        y: Int,
        r: Int,
        g: Int,
        b: Int,
        tolerance: Int = 2,
        label: String,
        file: String = #file,
        line: Int = #line
    ) throws {
        let px = try readBGRAPixel(pb, x: x, y: y)
        if abs(Int(px.r) - r) > tolerance
            || abs(Int(px.g) - g) > tolerance
            || abs(Int(px.b) - b) > tolerance {
            throw TestError.failed(
                "\(label) at (\(x),\(y)): expected RGB(\(r),\(g),\(b)) ± \(tolerance), got RGB(\(px.r),\(px.g),\(px.b)) A=\(px.a) (\(file):\(line))"
            )
        }
    }
}
