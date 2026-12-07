import CoreGraphics
import Foundation
import ImageIO

/// 直接录 GIF 管线（OptimizedGIFEncoder.Session + 长边上限 + 抽稀 + ImageIO 脱钩）压测与回归验证：
/// 1. `1280×704` 80 帧（含移动 UI 色块 + 30 帧静止区间）：验证实时去重、编码耗时、CGImageSource 全帧无错解码与像素正确性；
/// 2. `thinByHalf()` 2× 均匀抽稀：验证奇/偶帧数抽稀后总时长严格守恒、首尾帧完整、产物可无错解码；
/// 3. 纯静止区间录制：验证 30 帧静止合并为 1 去重帧并补齐 2 帧合法动画 GIF；
/// 4. `SCKScreenRecorder.swift` 源码守卫：确认彻底拔除 `CGImageDestinationFinalize` 等 ImageIO `hist3d` 崩溃源。
@main
struct TestGIFRecorderMain {

    static func main() throws {
        try test1HighResMovingAndStaticGIF()
        try test2ThinByHalfDurationAndDecode()
        try test3AllStaticGIFProducesTwoFrames()
        try test4SCKScreenRecorderNoImageIOGuard()
        try test5RealWorld1086x1280BenchmarkAndPixelVerify()
        try test6OddWidthTailPixelVerify()
        print("[TestGIFRecorder] ALL PASS ✅")
    }

    // MARK: - 场景 1：1280×704 80 帧压测（动态 + 静止区间 + 全帧解码像素校验）

    static func test1HighResMovingAndStaticGIF() throws {
        let width = 1280
        let height = 704
        let totalInputFrames = 80
        let frameDelay = 0.04 // ~25fps

        print("[TestGIFRecorder] 场景1: \(width)×\(height) \(totalInputFrames) 帧（动态 + 静止去重 + 解码校验）")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-gif-recorder-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let outURL = workDir.appendingPathComponent("direct-1280x704.gif")
        var session = OptimizedGIFEncoder.Session()

        for idx in 0..<totalInputFrames {
            // 0..24 动；25..54 静止（锁定在 24 号画面）；55..79 再动
            let visualStep: Int
            if idx < 25 {
                visualStep = idx
            } else if idx < 55 {
                visualStep = 24
            } else {
                visualStep = idx - 30
            }

            // 模拟带 1px-level 微小抖动的静止帧（验证 dr<=2 仍能稳定去重）
            let jitter: UInt8 = (idx >= 25 && idx < 55 && idx % 2 == 1) ? 1 : 0
            let bgra = makeSyntheticBGRAFrame(
                width: width,
                height: height,
                step: visualStep,
                totalSteps: 50,
                subtleJitter: jitter
            )
            let frame = OptimizedGIFEncoder.RawFrame(
                width: width,
                height: height,
                rgba: bgra,
                channelOrder: .bgra,
                delay: frameDelay
            )
            try session.append(frame)
        }

        // 80 帧里中间 30 帧静止，去重后应显著低于 80（约 50~52 帧）
        let dedupedBeforeFinalize = session.deduplicatedFrameCount
        try expectTrue(
            dedupedBeforeFinalize <= 55 && dedupedBeforeFinalize >= 40,
            "静止去重后帧数应在 40...55（实际 \(dedupedBeforeFinalize)）"
        )

        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            let result = try session.finalize(to: outURL)
            try expectTrue(result.writtenFrames >= 40, "写出帧数应 >= 40（实际 \(result.writtenFrames)）")
            try expectTrue(result.fileSizeBytes > 1024, "GIF 文件体积应 > 1KB（实际 \(result.fileSizeBytes)）")
        }
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        #if DEBUG
        let maxAllowedSeconds = 20.0
        #else
        let maxAllowedSeconds = 2.0
        #endif
        try expectTrue(
            elapsedSeconds < maxAllowedSeconds,
            "编码耗时应可控无卡顿（实际 \(String(format: "%.3f", elapsedSeconds))s，上限 \(maxAllowedSeconds)s）"
        )

        // 使用 CGImageSourceCreateWithURL 全帧解码验证
        guard let source = CGImageSourceCreateWithURL(outURL as CFURL, nil) else {
            throw Failure.message("CGImageSourceCreateWithURL 无法打开输出 GIF")
        }
        let decodedCount = CGImageSourceGetCount(source)
        try expectTrue(decodedCount >= 40, "ImageIO 解码帧数应 >= 40（实际 \(decodedCount)）")

        // 校验存在合并静止帧的延迟 >= 1.0s（30 帧 * 0.04s ≈ 1.20s）
        var maxDelay = 0.0
        for i in 0..<decodedCount {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
               let gifDict = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                let d = (gifDict[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (gifDict[kCGImagePropertyGIFDelayTime] as? Double)
                    ?? 0.0
                maxDelay = max(maxDelay, d)
            }
        }
        try expectTrue(maxDelay >= 1.0, "静止合并帧最大延迟应 >= 1.0s（实际 \(String(format: "%.2f", maxDelay))s）")

        // 抽样解码首帧、中帧、尾帧并校验像素非全黑/全蓝损坏图
        let sampleIndices = [0, decodedCount / 2, decodedCount - 1]
        for idx in sampleIndices {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, idx, nil) else {
                throw Failure.message("解码第 \(idx) 帧失败")
            }
            try expectEqual(cgImage.width, width, "第 \(idx) 帧宽度")
            try expectEqual(cgImage.height, height, "第 \(idx) 帧高度")
            try verifyNonDegenerateImage(cgImage, frameIndex: idx)
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        print("  ✓ 1280×704: 80 输入帧 → \(dedupedBeforeFinalize) 去重帧 → \(decodedCount) GIF 帧, \(bytes) B, 耗时 \(String(format: "%.3f", elapsedSeconds))s, maxDelay=\(String(format: "%.2f", maxDelay))s")
    }

    // MARK: - 场景 2：thinByHalf() 2× 均匀抽稀校验

    static func test2ThinByHalfDurationAndDecode() throws {
        print("[TestGIFRecorder] 场景2: thinByHalf() 2× 抽稀时长守恒与解码验证")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-gif-thin-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let width = 480
        let height = 270
        let delay = 0.05

        // 测试奇数帧数（159 帧 → 80 帧）与偶数帧数（160 帧 → 80 帧）
        var sessionOdd = OptimizedGIFEncoder.Session()
        for i in 0..<159 {
            let rgba = makeSyntheticBGRAFrame(width: width, height: height, step: i, totalSteps: 160, subtleJitter: 0)
            try sessionOdd.append(OptimizedGIFEncoder.RawFrame(
                width: width, height: height, rgba: rgba, channelOrder: .bgra, delay: delay
            ))
        }
        try expectEqual(sessionOdd.deduplicatedFrameCount, 159, "抽稀前应有 159 帧")
        sessionOdd.thinByHalf()
        try expectEqual(sessionOdd.deduplicatedFrameCount, 80, "159 帧抽稀后应保留 80 帧（首尾均保留）")

        let outURL = workDir.appendingPathComponent("thinned.gif")
        let encoded = try sessionOdd.finalize(to: outURL)
        try expectTrue(encoded.writtenFrames > 10 && encoded.writtenFrames <= 80, "抽稀后写出帧数合理（实际 \(encoded.writtenFrames)）")

        guard let source = CGImageSourceCreateWithURL(outURL as CFURL, nil) else {
            throw Failure.message("无法解码抽稀后的 GIF")
        }
        let decodedCount = CGImageSourceGetCount(source)
        try expectEqual(decodedCount, encoded.writtenFrames, "解码帧数应与写出帧数一致")

        var totalDelay = 0.0
        for i in 0..<decodedCount {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
               let gifDict = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                let d = (gifDict[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (gifDict[kCGImagePropertyGIFDelayTime] as? Double)
                    ?? 0.0
                totalDelay += d
            }
        }
        let expectedTotal = 159.0 * delay
        try expectTrue(
            abs(totalDelay - expectedTotal) <= 0.25,
            "抽稀后总时长应守恒约 \(expectedTotal)s（实际 \(String(format: "%.2f", totalDelay))s）"
        )
        print("  ✓ thinByHalf: 159 → 80 帧, 解码 \(decodedCount) 帧, 总时长 \(String(format: "%.2f", totalDelay))s (期望 \(expectedTotal)s)")
    }

    // MARK: - 场景 3：纯静止录制（30 帧合并为 1 帧并补齐 2 帧动画 GIF）

    static func test3AllStaticGIFProducesTwoFrames() throws {
        print("[TestGIFRecorder] 场景3: 纯静止 30 帧录制输出 2 帧合法 GIF")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-gif-static-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let width = 320
        let height = 200
        let staticBGRA = makeSyntheticBGRAFrame(width: width, height: height, step: 5, totalSteps: 20, subtleJitter: 0)
        var session = OptimizedGIFEncoder.Session()
        for _ in 0..<30 {
            try session.append(OptimizedGIFEncoder.RawFrame(
                width: width, height: height, rgba: staticBGRA, channelOrder: .bgra, delay: 0.05
            ))
        }
        try expectEqual(session.deduplicatedFrameCount, 1, "纯静止 30 帧应合并为 1 帧")

        let outURL = workDir.appendingPathComponent("static.gif")
        let encoded = try session.finalize(to: outURL)
        try expectEqual(encoded.writtenFrames, 2, "全静止 GIF 应补齐 1×1 透明尾帧共 2 帧")

        guard let source = CGImageSourceCreateWithURL(outURL as CFURL, nil) else {
            throw Failure.message("无法解码全静止 GIF")
        }
        try expectEqual(CGImageSourceGetCount(source), 2, "全静止 GIF 解码帧数应为 2")
        if let first = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            try verifyNonDegenerateImage(first, frameIndex: 0)
        } else {
            throw Failure.message("无法解码全静止 GIF 第 0 帧")
        }
        print("  ✓ 纯静止: 30 → 1 去重帧 → 2 GIF 帧")
    }

    // MARK: - 场景 4：SCKScreenRecorder.swift 源码回归守卫

    static func test4SCKScreenRecorderNoImageIOGuard() throws {
        print("[TestGIFRecorder] 场景4: SCKScreenRecorder.swift 已彻底移除 CGImageDestinationFinalize")

        let path = "Sources/Adapters/Recording/SCKScreenRecorder.swift"
        let content = try String(contentsOfFile: path, encoding: .utf8)

        try expectTrue(
            !content.contains("CGImageDestinationFinalize"),
            "SCKScreenRecorder.swift 禁止调用 CGImageDestinationFinalize"
        )
        try expectTrue(
            !content.contains("CGImageDestinationCreateWithURL"),
            "SCKScreenRecorder.swift 禁止调用 CGImageDestinationCreateWithURL"
        )
        try expectTrue(
            !content.contains("CGImageDestinationAddImage"),
            "SCKScreenRecorder.swift 禁止调用 CGImageDestinationAddImage"
        )
        try expectTrue(
            content.contains("OptimizedGIFEncoder.Session"),
            "SCKScreenRecorder.swift 应使用 OptimizedGIFEncoder.Session"
        )
        try expectTrue(
            content.contains("thinByHalf()"),
            "SCKScreenRecorder.swift 应接入 thinByHalf() 内存封顶保护"
        )
        try expectTrue(
            content.contains("recording.gif.finalize"),
            "SCKScreenRecorder.swift 应打点 recording.gif.finalize 结构化日志"
        )
        print("  ✓ 源码守卫通过：ImageIO hist3d 崩溃路径已彻底拔除")
    }

    // MARK: - 场景 5：贴近实机 1086×1280 61 帧压测 + 逐帧合成像素精度验证

    static func test5RealWorld1086x1280BenchmarkAndPixelVerify() throws {
        let width = 1086
        let height = 1280
        let frameCount = 61
        let frameDelay = 0.04
        let boxW = 140
        let boxH = 110
        let boxY = (height - boxH) / 2

        #if DEBUG
        let modeLabel = "Debug (-Onone)"
        let maxFinalizeSeconds = 3.5
        #else
        let modeLabel = "Release (-O)"
        let maxFinalizeSeconds = 0.35
        #endif

        print("[TestGIFRecorder] 场景5 [\(modeLabel)]: \(width)×\(height) \(frameCount) 帧实机口径压测 + 像素精度验证")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-gif-1086x1280-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let outURL = workDir.appendingPathComponent("realworld-1086x1280.gif")
        var session = OptimizedGIFEncoder.Session()

        for step in 0..<frameCount {
            let boxX = boxXForStep(step, totalSteps: frameCount, canvasWidth: width, boxWidth: boxW)
            let bgra = makeRichUIBGRAFrame(
                width: width,
                height: height,
                boxX: boxX,
                boxY: boxY,
                boxW: boxW,
                boxH: boxH
            )
            try session.append(OptimizedGIFEncoder.RawFrame(
                width: width,
                height: height,
                rgba: bgra,
                channelOrder: .bgra,
                delay: frameDelay
            ))
        }

        try expectEqual(session.deduplicatedFrameCount, frameCount, "61 个移动步应全部保留为 61 去重帧")

        var finalizeResult: (writtenFrames: Int, dedupedFrames: Int, fileSizeBytes: Int64) = (0, 0, 0)
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            finalizeResult = try session.finalize(to: outURL)
        }
        let finalizeSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        try expectEqual(finalizeResult.writtenFrames, frameCount, "1086×1280 写出帧数")
        try expectTrue(finalizeResult.fileSizeBytes > 10_000, "GIF 文件体积应 > 10KB（实际 \(finalizeResult.fileSizeBytes)）")
        try expectTrue(
            finalizeSeconds < maxFinalizeSeconds,
            "\(modeLabel) finalize 耗时应 < \(maxFinalizeSeconds)s（实际 \(String(format: "%.3f", finalizeSeconds))s）"
        )

        // 全帧解码并按 GIF disposal=1 语义逐帧合成为完整画布，验证首/中/尾帧关键像素无 LZW 错位、无花屏、无透明残留
        guard let source = CGImageSourceCreateWithURL(outURL as CFURL, nil) else {
            throw Failure.message("CGImageSourceCreateWithURL 无法打开 1086×1280 GIF")
        }
        let decodedCount = CGImageSourceGetCount(source)
        try expectEqual(decodedCount, frameCount, "ImageIO 解码总帧数")

        var canvasRGBA = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &canvasRGBA,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw Failure.message("创建 1086×1280 合成 CGContext 失败")
        }

        let checkpoints = Set([0, 15, 30, 45, 60])
        for step in 0..<decodedCount {
            guard let frameImage = CGImageSourceCreateImageAtIndex(source, step, nil) else {
                throw Failure.message("解码 1086×1280 第 \(step) 帧失败")
            }
            try expectEqual(frameImage.width, width, "第 \(step) 帧宽度")
            try expectEqual(frameImage.height, height, "第 \(step) 帧高度")

            ctx.draw(frameImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            if checkpoints.contains(step) {
                let curBoxX = boxXForStep(step, totalSteps: frameCount, canvasWidth: width, boxWidth: boxW)

                // 1. 静态多色 UI 元素保持准确（顶栏深灰 + 红/绿/蓝/黄徽标）
                try expectPixelNear(canvasRGBA, width: width, x: 32, y: 24, r: 235, g: 75, b: 75, tol: 14, label: "第\(step)帧红色UI按钮")
                try expectPixelNear(canvasRGBA, width: width, x: 76, y: 24, r: 55, g: 185, b: 95, tol: 14, label: "第\(step)帧绿色UI按钮")
                try expectPixelNear(canvasRGBA, width: width, x: 124, y: 24, r: 40, g: 130, b: 240, tol: 14, label: "第\(step)帧蓝色UI徽标")
                try expectPixelNear(canvasRGBA, width: width, x: 172, y: 24, r: 245, g: 200, b: 45, tol: 14, label: "第\(step)帧黄色UI徽标")
                try expectPixelNear(canvasRGBA, width: width, x: 500, y: 24, r: 42, g: 46, b: 56, tol: 12, label: "第\(step)帧顶栏深色背景")

                // 2. 当前帧移动亮橙方块中心精确为橙色
                try expectPixelNear(
                    canvasRGBA,
                    width: width,
                    x: curBoxX + boxW / 2,
                    y: boxY + boxH / 2,
                    r: 245,
                    g: 135,
                    b: 32,
                    tol: 14,
                    label: "第\(step)帧移动橙色块中心"
                )

                // 3. 若非第 0 帧，前一帧左侧已离开区域必须精准恢复为背景色（无透明残留/重影/LZW 错位）
                if step > 0 {
                    let prevBoxX = boxXForStep(step - 1, totalSteps: frameCount, canvasWidth: width, boxWidth: boxW)
                    let uncoveredX = prevBoxX + 4
                    let checkY = boxY + boxH / 2
                    let expectedBgR = UInt8(clamping: 235 - (checkY * 30) / height)
                    let expectedBgG = UInt8(clamping: 238 - (checkY * 25) / height)
                    let expectedBgB = UInt8(clamping: 244 - (checkY * 20) / height)
                    try expectPixelNear(
                        canvasRGBA,
                        width: width,
                        x: uncoveredX,
                        y: checkY,
                        r: expectedBgR,
                        g: expectedBgG,
                        b: expectedBgB,
                        tol: 14,
                        label: "第\(step)帧离开区域背景恢复"
                    )
                }
            }
        }

        let kb = Double(finalizeResult.fileSizeBytes) / 1024.0
        print("  ✓ 1086×1280 [\(modeLabel)]: \(frameCount) 帧, \(String(format: "%.1f", kb)) KB (\(finalizeResult.fileSizeBytes) B), finalize 耗时 \(String(format: "%.3f", finalizeSeconds))s")
    }

    // MARK: - 场景 6：奇数宽度（321×181）尾部单像素边界验证

    static func test6OddWidthTailPixelVerify() throws {
        print("[TestGIFRecorder] 场景6: 奇数宽度 321×181 UInt64 双像素 + 行尾单像素边界校验")
        let width = 321
        let height = 181
        let boxW = 30
        let boxH = 40
        let boxY = 70

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-gif-odd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let outURL = workDir.appendingPathComponent("odd-321x181.gif")
        var session = OptimizedGIFEncoder.Session()

        // 刻意让色块滑过最右侧奇数列 x = 320，触发行尾单像素差分与恢复
        let xPositions = [240, 275, 291, 260, 220]
        for bx in xPositions {
            let bgra = makeRichUIBGRAFrame(
                width: width,
                height: height,
                boxX: bx,
                boxY: boxY,
                boxW: boxW,
                boxH: boxH
            )
            try session.append(OptimizedGIFEncoder.RawFrame(
                width: width,
                height: height,
                rgba: bgra,
                channelOrder: .bgra,
                delay: 0.05
            ))
        }

        let res = try session.finalize(to: outURL)
        try expectEqual(res.writtenFrames, xPositions.count, "奇数宽度写出帧数")

        guard let source = CGImageSourceCreateWithURL(outURL as CFURL, nil) else {
            throw Failure.message("无法解码奇数宽度 GIF")
        }
        try expectEqual(CGImageSourceGetCount(source), xPositions.count, "奇数宽度解码帧数")

        var canvasRGBA = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &canvasRGBA,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw Failure.message("创建奇数宽度 CGContext 失败")
        }

        for (step, bx) in xPositions.enumerated() {
            guard let img = CGImageSourceCreateImageAtIndex(source, step, nil) else {
                throw Failure.message("解码奇数宽度第 \(step) 帧失败")
            }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
            let tailY = boxY + boxH / 2
            if bx + boxW > 320 {
                // x = 320 行尾单像素应为橙色
                try expectPixelNear(canvasRGBA, width: width, x: 320, y: tailY, r: 245, g: 135, b: 32, tol: 14, label: "奇数宽度第\(step)帧行尾橙色")
            } else {
                // x = 320 行尾单像素应恢复为背景色
                let expectedBgR = UInt8(clamping: 235 - (tailY * 30) / height)
                let expectedBgG = UInt8(clamping: 238 - (tailY * 25) / height)
                let expectedBgB = UInt8(clamping: 244 - (tailY * 20) / height)
                try expectPixelNear(canvasRGBA, width: width, x: 320, y: tailY, r: expectedBgR, g: expectedBgG, b: expectedBgB, tol: 14, label: "奇数宽度第\(step)帧行尾恢复")
            }
        }
        print("  ✓ 奇数宽度 321×181: \(res.writtenFrames) 帧行尾单像素差分与恢复校验通过")
    }

    // MARK: - 像素生成与图像完整性校验

    /// 生成带渐变灰白背景 + 高饱和色条 + 移动橙色色块的紧凑 32BGRA 缓冲区（长度严格 = width * height * 4）
    private static func makeSyntheticBGRAFrame(
        width: Int,
        height: Int,
        step: Int,
        totalSteps: Int,
        subtleJitter: UInt8
    ) -> [UInt8] {
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        let boxW = max(32, width / 6)
        let boxH = max(32, height / 4)
        let progress = Double(step) / Double(max(1, totalSteps - 1))
        let boxX = Int((progress * Double(width - boxW - 20)).rounded()) + 10
        let boxY = (height - boxH) / 2

        bgra.withUnsafeMutableBufferPointer { dst in
            for y in 0..<height {
                let rowBase = y * width
                // 背景：浅灰暖白渐变（含少量顶部深色标题栏与绿/红提示块）
                let bgR = UInt8(clamping: 235 - (y * 30) / max(1, height) - Int(subtleJitter))
                let bgG = UInt8(clamping: 238 - (y * 25) / max(1, height))
                let bgB = UInt8(clamping: 244 - (y * 20) / max(1, height))

                let inHeader = y < 44
                let inBoxY = y >= boxY && y < (boxY + boxH)

                for x in 0..<width {
                    let p = (rowBase + x) * 4
                    var r = bgR
                    var g = bgG
                    var b = bgB

                    if inHeader {
                        if x >= 16 && x < 48 {
                            r = 235; g = 75; b = 75
                        } else if x >= 60 && x < 92 {
                            r = 55; g = 185; b = 95
                        } else {
                            r = 42; g = 46; b = 56
                        }
                    } else if inBoxY && x >= boxX && x < (boxX + boxW) {
                        r = 245; g = 135; b = 32
                    }

                    // BGRA 字节序
                    dst[p] = b
                    dst[p + 1] = g
                    dst[p + 2] = r
                    dst[p + 3] = 255
                }
            }
        }
        return bgra
    }

    private static func boxXForStep(_ step: Int, totalSteps: Int, canvasWidth: Int, boxWidth: Int) -> Int {
        let progress = Double(step) / Double(max(1, totalSteps - 1))
        return Int((progress * Double(canvasWidth - boxWidth - 40)).rounded()) + 20
    }

    /// 生成含静态多色 UI 元素（顶栏 + 红/绿/蓝/黄徽标）+ 静止渐变背景 + 移动高亮橙色块的 32BGRA 帧
    private static func makeRichUIBGRAFrame(
        width: Int,
        height: Int,
        boxX: Int,
        boxY: Int,
        boxW: Int,
        boxH: Int
    ) -> [UInt8] {
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        bgra.withUnsafeMutableBufferPointer { dst in
            let ptr = dst.baseAddress!
            for y in 0..<height {
                let rowBase = y * width
                let bgR = UInt8(clamping: 235 - (y * 30) / max(1, height))
                let bgG = UInt8(clamping: 238 - (y * 25) / max(1, height))
                let bgB = UInt8(clamping: 244 - (y * 20) / max(1, height))

                let inHeader = y < 48
                let inBoxY = y >= boxY && y < (boxY + boxH)

                for x in 0..<width {
                    let p = (rowBase + x) * 4
                    var r = bgR
                    var g = bgG
                    var b = bgB

                    if inHeader {
                        if x >= 16 && x < 48 {
                            r = 235; g = 75; b = 75
                        } else if x >= 60 && x < 92 {
                            r = 55; g = 185; b = 95
                        } else if x >= 108 && x < 140 {
                            r = 40; g = 130; b = 240
                        } else if x >= 156 && x < 188 {
                            r = 245; g = 200; b = 45
                        } else {
                            r = 42; g = 46; b = 56
                        }
                    } else if inBoxY && x >= boxX && x < (boxX + boxW) {
                        r = 245; g = 135; b = 32
                    }

                    ptr[p] = b
                    ptr[p + 1] = g
                    ptr[p + 2] = r
                    ptr[p + 3] = 255
                }
            }
        }
        return bgra
    }

    private static func expectPixelNear(
        _ rgba: [UInt8],
        width: Int,
        x: Int,
        y: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        tol: Int,
        label: String
    ) throws {
        let p = (y * width + x) * 4
        let ar = rgba[p]
        let ag = rgba[p + 1]
        let ab = rgba[p + 2]
        let aa = rgba[p + 3]
        try expectEqual(aa, 255, "\(label) Alpha 应完全不透明")
        let dr = abs(Int(ar) - Int(r))
        let dg = abs(Int(ag) - Int(g))
        let db = abs(Int(ab) - Int(b))
        try expectTrue(
            dr <= tol && dg <= tol && db <= tol,
            "\(label) 像素(\(x),\(y))期望 RGB(\(r),\(g),\(b))±\(tol)，实际 RGB(\(ar),\(ag),\(ab))"
        )
    }

    /// 渲染解码后的 CGImage 并抽样检查：非全黑、非全蓝、存在多种有效色相（覆盖标题栏/背景/色块）
    private static func verifyNonDegenerateImage(_ image: CGImage, frameIndex: Int) throws {
        let w = image.width
        let h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw Failure.message("创建校验 CGContext 失败")
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var nonBlackCount = 0
        var nonBlueCount = 0
        var hasWarmOrLightPixel = false
        var distinctSampleColors = Set<Int>()

        let stepX = max(1, w / 32)
        let stepY = max(1, h / 24)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let p = (y * w + x) * 4
                let r = rgba[p]
                let g = rgba[p + 1]
                let b = rgba[p + 2]
                let a = rgba[p + 3]
                if a > 0 {
                    if r > 12 || g > 12 || b > 12 {
                        nonBlackCount += 1
                    }
                    if !(b > 120 && r < 40 && g < 40) {
                        nonBlueCount += 1
                    }
                    if r > 180 && g > 100 {
                        hasWarmOrLightPixel = true
                    }
                    let quantizedKey = (Int(r >> 5) << 10) | (Int(g >> 5) << 5) | Int(b >> 5)
                    distinctSampleColors.insert(quantizedKey)
                }
                x += stepX
            }
            y += stepY
        }

        try expectTrue(nonBlackCount > 20, "第 \(frameIndex) 帧疑似全黑损坏图")
        try expectTrue(nonBlueCount > 20, "第 \(frameIndex) 帧疑似全蓝损坏图")
        try expectTrue(hasWarmOrLightPixel, "第 \(frameIndex) 帧应包含浅色背景或橙色块（非异常色偏）")
        try expectTrue(distinctSampleColors.count >= 3, "第 \(frameIndex) 帧有效采样色数过少（\(distinctSampleColors.count)）")
    }

    // MARK: - 断言工具

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else { throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)") }
    }
}
