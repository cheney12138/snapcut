import CoreGraphics
import Foundation
import Vision

/// 智能框选的「像素层」适配器：Vision 文本行 / 视觉矩形候选。
///
/// ## 为什么是这两个请求
/// - 文本行用 `VNDetectTextRectanglesRequest`（字符框检测器，毫秒级）；
///   **绝不用 `VNRecognizeTextRequest`** —— 那是完整 OCR，一次几十到几百 ms，
///   悬停路径每秒都在跑，用它等于拿主线程当试验场。
/// - 视觉矩形用 `VNDetectRectanglesRequest`：卡片、按钮、图片、输入框这类
///   「规整块」在像素上就是四边形，比 AX 树可靠（AX 树在 Electron 里常常是空的）。
///
/// ## 坐标系
/// Vision 的 `boundingBox` 是**归一化坐标、原点图像左下、Y 向上**；
/// AppKit 全局坐标是**原点主屏左下、Y 向上** —— 两者 Y 方向一致，
/// 所以只需按 `screenFrame` 平移缩放，**不要翻转 Y**。
///
/// 但 `detectVisualTables` 走的是另一条路：**CGImage 像素坐标原点在左上、Y 向下**，
/// 与 AppKit 正好相反。映射与回推口径集中写在 `tableGrid(for:image:screenFrame:)`，
/// 实测口径（`CGBitmapContext` 恒等 CTM + `CGContext.draw` 、`CGImage.cropping(to:)`）：
/// 灰度缓冲区第 0 行 = 图像最上面一行 = 区域顶部（`regionGlobal.maxY`），**不要二次翻转**。
///
/// ## 隔离
/// Vision 的 `perform` 是同步阻塞调用，一律丢到全局并发队列执行，
/// 不占协作线程池；返回值是 `[CGRect]`（Sendable 值类型）可安全跨隔离域。
struct VisionSmartDetector: SmartVisionDetecting {
    /// 视觉大块矩形参数：专攻网页/文档/图片里的**表格框与大块卡片**
    ///
    /// 口径：聚焦高置信、严格正交的规则矩形，避免不规则图形/斜边形干扰。
    private static let maxVisualObservations = 20
    private static let visualRectMinWidth: CGFloat = 48
    private static let visualRectMinHeight: CGFloat = 32
    /// 各 Vision 通道的长边降采样上限（归一化坐标回推零误差，显著降低 Retina 7.7MP+ 像素开销）
    private static let textDetectionMaxLongEdge = 1440
    private static let rectDetectionMaxLongEdge = 1440
    private static let barcodeDetectionMaxLongEdge = 2048

    func detectTextLines(in image: CGImage, screenFrame: CGRect) async -> [CGRect] {
        if Task.isCancelled { return [] }
        let start = ContinuousClock.now
        let normalizedBoxes = await runTextRectangles(image)
        if Task.isCancelled { return [] }

        var rects: [CGRect] = []
        rects.reserveCapacity(normalizedBoxes.count)
        for box in normalizedBoxes {
            let raw = Self.globalRect(fromNormalized: box, screenFrame: screenFrame)
            // 轻微舒适外扩（横向多给 4pt、纵向 2pt），再夹回屏幕，避免越界候选
            let padded = raw.insetBy(dx: -4, dy: -2).intersection(screenFrame)
            guard !padded.isNull, !padded.isEmpty else { continue }
            // 噪点闸：过小的框（标点、分隔线、图标碎片）不进候选
            guard padded.width >= 12, padded.height >= 10 else { continue }
            rects.append(padded)
        }

        Log.event(.ocr, "smartVision.textLines", [
            "ms": Self.elapsedMs(since: start),
            "n": "\(rects.count)",
        ])
        return rects
    }

    /// 视觉大块矩形（表格框 / 卡片 / 图片边界）
    ///
    /// 比文本行更「实在」：一张表格被整块框住，比它里面每一行的文字有用得多。
    /// 所以这里的参数向大块矩形倾斜（更多观测 / 更低置信度 / 更小最小尺寸），
    /// 再用 48×32 的下限与「贴满整屏」闸门把碎块和背景排掉。
    func detectVisualRects(in image: CGImage, screenFrame: CGRect) async -> [CGRect] {
        if Task.isCancelled { return [] }
        let start = ContinuousClock.now
        let normalizedBoxes = await runRectangleDetection(image)
        if Task.isCancelled { return [] }

        var rects: [CGRect] = []
        rects.reserveCapacity(normalizedBoxes.count)
        for box in normalizedBoxes {
            let global = Self.globalRect(fromNormalized: box, screenFrame: screenFrame)
            guard !global.isNull, !global.isEmpty else { continue }
            // 太小的是图标碎片 / 文字笔画框
            guard global.width >= Self.visualRectMinWidth,
                global.height >= Self.visualRectMinHeight else { continue }
            // 贴满整屏的框（壁纸、整窗背景）没有框选价值
            let coversAll = global.width >= screenFrame.width * 0.92
                && global.height >= screenFrame.height * 0.90
            guard !coversAll else { continue }
            rects.append(global.intersection(screenFrame))
        }

        Log.event(.overlay, "smartVision.rects", [
            "ms": Self.elapsedMs(since: start),
            "n": "\(rects.count)",
        ])
        return rects
    }

    /// 识别二维码 / 二维条码（光学验真，无边框白底二维码亦能精准命中）
    func detectBarcodes(in image: CGImage, screenFrame: CGRect) async -> [CGRect] {
        await detectBarcodesWithPayload(in: image, screenFrame: screenFrame).map(\.rectGlobal)
    }

    /// 识别二维码 / 二维条码（光学验真 + 解码载荷，零额外 Vision 开销）
    func detectBarcodesWithPayload(in image: CGImage, screenFrame: CGRect) async -> [DetectedSmartBarcode] {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return [] }
        if Task.isCancelled { return [] }
        let start = ContinuousClock.now
        let observations = await runBarcodeDetection(image)
        if Task.isCancelled { return [] }

        var barcodes: [DetectedSmartBarcode] = []
        barcodes.reserveCapacity(observations.count)
        var withPayloadCount = 0
        for observation in observations {
            let global = Self.globalRect(fromNormalized: observation.boundingBox, screenFrame: screenFrame)
            guard !global.isNull, !global.isEmpty else { continue }
            guard global.width >= 24, global.height >= 24 else { continue }

            let side = min(global.width, global.height)
            let pad = min(10, max(4, (side * 0.045).rounded()))
            let padded = global.insetBy(dx: -pad, dy: -pad).intersection(screenFrame)
            guard !padded.isNull, !padded.isEmpty else { continue }

            let coversAll = padded.width >= screenFrame.width * 0.92
                && padded.height >= screenFrame.height * 0.90
            guard !coversAll else { continue }
            let detected = DetectedSmartBarcode(rectGlobal: padded, payload: observation.payload)
            if detected.payload != nil { withPayloadCount += 1 }
            barcodes.append(detected)
        }

        Log.event(.overlay, "smartVision.barcodes", [
            "ms": Self.elapsedMs(since: start),
            "n": "\(barcodes.count)",
            "withPayload": "\(withPayloadCount)",
        ])
        return barcodes
    }

    // MARK: - 后台执行

    /// 二维码 / 二维条码检测（仅 2D 矩阵码，返回 Vision 归一化框（Y 上）与可选解码载荷）
    private func runBarcodeDetection(_ image: CGImage) async -> [(boundingBox: CGRect, payload: String?)] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if Task.isCancelled {
                    continuation.resume(returning: [])
                    return
                }
                let inputImage = Self.downscaledIfNeeded(
                    image, maxLongEdge: Self.barcodeDetectionMaxLongEdge
                )
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr, .microQR, .aztec, .dataMatrix, .pdf417]
                let handler = VNImageRequestHandler(cgImage: inputImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    Log.error(.overlay, "smartVision.barcodes.fail", [
                        "err": "\(error.localizedDescription)",
                    ])
                    continuation.resume(returning: [])
                    return
                }
                let observations = (request.results ?? []).map {
                    (boundingBox: $0.boundingBox, payload: $0.payloadStringValue)
                }
                continuation.resume(returning: observations)
            }
        }
    }

    /// 文本行检测（返回 Vision 归一化框，Y 上）
    private func runTextRectangles(_ image: CGImage) async -> [CGRect] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if Task.isCancelled {
                    continuation.resume(returning: [])
                    return
                }
                let inputImage = Self.downscaledIfNeeded(
                    image, maxLongEdge: Self.textDetectionMaxLongEdge
                )
                let request = VNDetectTextRectanglesRequest()
                request.reportCharacterBoxes = false
                let handler = VNImageRequestHandler(cgImage: inputImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    Log.error(.ocr, "smartVision.textLines.fail", [
                        "err": "\(error.localizedDescription)",
                    ])
                    continuation.resume(returning: [])
                    return
                }
                let boxes = (request.results ?? []).map(\.boundingBox)
                continuation.resume(returning: boxes)
            }
        }
    }

    /// 规整矩形检测（返回严格正交校验后的 Vision 归一化框，Y 上）
    private func runRectangleDetection(_ image: CGImage) async -> [CGRect] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if Task.isCancelled {
                    continuation.resume(returning: [])
                    return
                }
                let inputImage = Self.downscaledIfNeeded(
                    image, maxLongEdge: Self.rectDetectionMaxLongEdge
                )
                let imageAspect = inputImage.height > 0
                    ? CGFloat(inputImage.width) / CGFloat(inputImage.height) : 1
                let request = VNDetectRectanglesRequest()
                request.maximumObservations = Self.maxVisualObservations
                request.minimumConfidence = 0.72
                request.minimumAspectRatio = 0.08
                request.maximumAspectRatio = 1.0
                request.minimumSize = 0.04
                request.quadratureTolerance = 5
                let handler = VNImageRequestHandler(cgImage: inputImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    Log.error(.overlay, "smartVision.rects.fail", [
                        "err": "\(error.localizedDescription)",
                    ])
                    continuation.resume(returning: [])
                    return
                }
                let boxes = (request.results ?? [])
                    .filter { Self.isAxisAlignedRectangle($0, imageAspect: imageAspect) }
                    .map(\.boundingBox)
                continuation.resume(returning: boxes)
            }
        }
    }

    /// 长边超限时按比例降采样到 8-bit sRGB 位图；未超限直接零拷贝返回原图
    private static func downscaledIfNeeded(_ image: CGImage, maxLongEdge: Int) -> CGImage {
        let srcW = image.width
        let srcH = image.height
        let longEdge = max(srcW, srcH)
        guard maxLongEdge > 0, longEdge > maxLongEdge, srcW > 0, srcH > 0 else {
            return image
        }
        let scale = CGFloat(maxLongEdge) / CGFloat(longEdge)
        let dstW = max(1, srcW >= srcH ? maxLongEdge : Int((CGFloat(srcW) * scale).rounded()))
        let dstH = max(1, srcH > srcW ? maxLongEdge : Int((CGFloat(srcH) * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: dstW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return context.makeImage() ?? image
    }

    /// 四顶点严格正交校验：换算回等比例坐标后验证四边贴近水平/竖直轴（<= 2.5°）且面积占比 >= 0.94，
    /// 彻底过滤倾斜平行四边形、梯形与不规则多边形。
    private static func isAxisAlignedRectangle(_ obs: VNRectangleObservation, imageAspect: CGFloat) -> Bool {
        guard imageAspect.isFinite, imageAspect > 0 else { return false }
        let rawPoints = [obs.topLeft, obs.topRight, obs.bottomRight, obs.bottomLeft]
        guard rawPoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }

        let tl = CGPoint(x: obs.topLeft.x * imageAspect, y: obs.topLeft.y)
        let tr = CGPoint(x: obs.topRight.x * imageAspect, y: obs.topRight.y)
        let br = CGPoint(x: obs.bottomRight.x * imageAspect, y: obs.bottomRight.y)
        let bl = CGPoint(x: obs.bottomLeft.x * imageAspect, y: obs.bottomLeft.y)

        let slopeLimit: CGFloat = 0.044  // tan(2.5°) ≈ 0.04366

        let topDx = abs(tr.x - tl.x)
        let topDy = abs(tr.y - tl.y)
        guard topDx > 0, topDy <= topDx * slopeLimit else { return false }

        let bottomDx = abs(br.x - bl.x)
        let bottomDy = abs(br.y - bl.y)
        guard bottomDx > 0, bottomDy <= bottomDx * slopeLimit else { return false }

        let leftDx = abs(tl.x - bl.x)
        let leftDy = abs(tl.y - bl.y)
        guard leftDy > 0, leftDx <= leftDy * slopeLimit else { return false }

        let rightDx = abs(tr.x - br.x)
        let rightDy = abs(tr.y - br.y)
        guard rightDy > 0, rightDx <= rightDy * slopeLimit else { return false }

        let bbox = obs.boundingBox
        guard bbox.width.isFinite, bbox.height.isFinite else { return false }
        let bboxArea = (bbox.width * imageAspect) * bbox.height
        guard bboxArea > 0 else { return false }

        let shoelace =
            (tl.x * tr.y - tr.x * tl.y) +
            (tr.x * br.y - br.x * tr.y) +
            (br.x * bl.y - bl.x * br.y) +
            (bl.x * tl.y - tl.x * bl.y)
        let quadArea = 0.5 * abs(shoelace)
        return quadArea / bboxArea >= 0.94
    }

    // MARK: - 视觉表格网格线切分（全屏正交网格引擎）

    /// 生成 1x 对比度保留灰度图（异步后台构建，供 AX 可见边界验真与表格网格分析共用）
    func makeOrthogonalGrayImage(in image: CGImage, screenFrame: CGRect) async -> OrthogonalGrayImage? {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return nil }
        if Task.isCancelled { return nil }
        let start = ContinuousClock.now
        let gray: OrthogonalGrayImage? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.buildOrthogonalGrayImage(from: image, screenFrame: screenFrame))
            }
        }
        if Task.isCancelled { return nil }
        if let gray {
            Log.event(.overlay, "smartVision.gray", [
                "ms": Self.elapsedMs(since: start),
                "w": "\(gray.width)",
                "h": "\(gray.height)",
            ])
        }
        return gray
    }

    /// 从整屏冻结帧中直接提取正交表格结构（行 / 列 / 单元格）
    ///
    /// 不依赖 `candidateRects`，优先复用已算好的 1x 对比度保留灰度图，
    /// 再交给领域层 `OrthogonalTableGridAnalyzer` 统一做横纵网格与文本行辅助推导。
    func detectVisualTables(
        in image: CGImage,
        screenFrame: CGRect,
        textLines: [CGRect],
        candidateRects: [CGRect],
        precomputedGray: OrthogonalGrayImage? = nil
    ) async -> [DetectedVisualTable] {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return [] }
        if Task.isCancelled { return [] }
        let start = ContinuousClock.now
        let tables: [DetectedVisualTable] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let gray = precomputedGray ?? Self.buildOrthogonalGrayImage(from: image, screenFrame: screenFrame) else {
                    continuation.resume(returning: [])
                    return
                }
                let detected = OrthogonalTableGridAnalyzer.detectTables(
                    in: gray,
                    screenFrame: screenFrame,
                    textLines: textLines
                )
                continuation.resume(returning: detected)
            }
        }
        if Task.isCancelled { return [] }
        let cellCount = tables.reduce(0) { $0 + $1.cellRects.count }
        Log.event(.overlay, "smartVision.tables", [
            "ms": Self.elapsedMs(since: start),
            "n": "\(tables.count)",
            "cells": "\(cellCount)",
            "reusedGray": precomputedGray != nil ? "1" : "0",
        ])
        return tables
    }

    /// 对比度保留灰度降采样：先以原图分辨率（超 3x 先 clamp 到 2x）渲染进 8-bit 灰度缓冲，
    /// 再按逻辑像素块统计均值 `luma`、最小值 `minLuma` 与最大值 `maxLuma`，
    /// 避免 Retina 2x 上 0.5pt / 1px 浅灰网格线被普通缩放插值冲淡。
    private static func buildOrthogonalGrayImage(
        from image: CGImage,
        screenFrame: CGRect
    ) -> OrthogonalGrayImage? {
        let logicalW = Int(screenFrame.width.rounded())
        let logicalH = Int(screenFrame.height.rounded())
        guard logicalW > 8, logicalH > 8, image.width > 0, image.height > 0 else { return nil }

        let useNativeSize = image.width <= logicalW * 3 && image.height <= logicalH * 3
        let srcW = useNativeSize ? image.width : logicalW * 2
        let srcH = useNativeSize ? image.height : logicalH * 2

        var srcBuffer = [UInt8](repeating: 255, count: srcW * srcH)
        let drawn = srcBuffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: srcW,
                height: srcH,
                bitsPerComponent: 8,
                bytesPerRow: srcW,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: 0).rawValue
            ) else { return false }
            if !useNativeSize {
                context.interpolationQuality = .high
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            return true
        }
        guard drawn else { return nil }

        if srcW == logicalW && srcH == logicalH {
            return OrthogonalGrayImage(
                width: logicalW,
                height: logicalH,
                luma: srcBuffer,
                minLuma: srcBuffer,
                maxLuma: srcBuffer
            )
        }

        let totalLogical = logicalW * logicalH
        var luma = [UInt8](repeating: 0, count: totalLogical)
        var minLuma = [UInt8](repeating: 0, count: totalLogical)
        var maxLuma = [UInt8](repeating: 0, count: totalLogical)

        srcBuffer.withUnsafeBufferPointer { srcBuf in
            luma.withUnsafeMutableBufferPointer { lumaBuf in
                minLuma.withUnsafeMutableBufferPointer { minBuf in
                    maxLuma.withUnsafeMutableBufferPointer { maxBuf in
                        guard let srcPtr = srcBuf.baseAddress,
                              let dstLuma = lumaBuf.baseAddress,
                              let dstMin = minBuf.baseAddress,
                              let dstMax = maxBuf.baseAddress else { return }

                        if srcW == logicalW * 2 && srcH == logicalH * 2 {
                            for ly in 0..<logicalH {
                                let p0 = srcPtr + (ly * 2) * srcW
                                let p1 = p0 + srcW
                                let dstRow = ly * logicalW
                                var sx = 0
                                for lx in 0..<logicalW {
                                    let a = p0[sx]
                                    let b = p0[sx &+ 1]
                                    let c = p1[sx]
                                    let d = p1[sx &+ 1]
                                    let minAB = a < b ? a : b
                                    let maxAB = a > b ? a : b
                                    let minCD = c < d ? c : d
                                    let maxCD = c > d ? c : d
                                    let dstIdx = dstRow &+ lx
                                    dstLuma[dstIdx] = UInt8((Int(a) &+ Int(b) &+ Int(c) &+ Int(d)) >> 2)
                                    dstMin[dstIdx] = minAB < minCD ? minAB : minCD
                                    dstMax[dstIdx] = maxAB > maxCD ? maxAB : maxCD
                                    sx &+= 2
                                }
                            }
                        } else {
                            var sx0s = [Int](repeating: 0, count: logicalW)
                            var sx1s = [Int](repeating: 0, count: logicalW)
                            for lx in 0..<logicalW {
                                let sx0 = min(srcW - 1, (lx * srcW) / logicalW)
                                let sx1 = max(sx0 + 1, min(srcW, ((lx + 1) * srcW) / logicalW))
                                sx0s[lx] = sx0
                                sx1s[lx] = sx1
                            }

                            sx0s.withUnsafeBufferPointer { sx0Buf in
                                sx1s.withUnsafeBufferPointer { sx1Buf in
                                    guard let sx0Ptr = sx0Buf.baseAddress,
                                          let sx1Ptr = sx1Buf.baseAddress else { return }
                                    for ly in 0..<logicalH {
                                        let sy0 = min(srcH - 1, (ly * srcH) / logicalH)
                                        let sy1 = max(sy0 + 1, min(srcH, ((ly + 1) * srcH) / logicalH))
                                        let dstRow = ly * logicalW
                                        for lx in 0..<logicalW {
                                            let sx0 = sx0Ptr[lx]
                                            let sx1 = sx1Ptr[lx]
                                            var sum = 0
                                            var minVal: UInt8 = 255
                                            var maxVal: UInt8 = 0
                                            var count = 0
                                            for sy in sy0..<sy1 {
                                                let rowPtr = srcPtr + sy * srcW
                                                for sx in sx0..<sx1 {
                                                    let v = rowPtr[sx]
                                                    sum &+= Int(v)
                                                    if v < minVal { minVal = v }
                                                    if v > maxVal { maxVal = v }
                                                    count &+= 1
                                                }
                                            }
                                            let dstIdx = dstRow &+ lx
                                            dstLuma[dstIdx] = UInt8(sum / count)
                                            dstMin[dstIdx] = minVal
                                            dstMax[dstIdx] = maxVal
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return OrthogonalGrayImage(
            width: logicalW,
            height: logicalH,
            luma: luma,
            minLuma: minLuma,
            maxLuma: maxLuma
        )
    }

    // MARK: - 坐标换算

    /// Vision 归一化框（原点左下、Y 上）→ AppKit 全局矩形
    ///
    /// Y 方向两者一致，只做平移 + 缩放。
    static func globalRect(fromNormalized box: CGRect, screenFrame: CGRect) -> CGRect {
        guard box.minX.isFinite, box.minY.isFinite,
              box.width.isFinite, box.height.isFinite else { return .null }
        return CGRect(
            x: screenFrame.minX + box.minX * screenFrame.width,
            y: screenFrame.minY + box.minY * screenFrame.height,
            width: box.width * screenFrame.width,
            height: box.height * screenFrame.height
        )
    }

    // MARK: - 计时

    private static func elapsedMs(since start: ContinuousClock.Instant) -> String {
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        let ms = Double(seconds) * 1000 + Double(attoseconds) / 1e15
        return String(format: "%.0f", ms)
    }
}
