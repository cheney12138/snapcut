import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Metal

/// 双屏合画合成器：把两路独立显示器帧（或其中一路缺省）合成到统一画布 `CVPixelBuffer`。
///
/// 设计要点：
/// - 仅在双屏录制会话期间创建，在串行 `mediaQueue` 内独占调用，待机零开销；
/// - 优先使用 Metal 硬件加速 `CIContext`（禁用中间缓存控内存），无 Metal 设备时回落软件渲染；
/// - 严格执行 `MultiDisplaySlotLayout.destinationPixelRect`（Y-down 原点左上）到
///   CoreImage 坐标系（Y-up 原点左下）的垂直翻转，防止上下拼接画面倒置。
final class MultiDisplayFrameCompositor: @unchecked Sendable {
    let layout: MultiDisplayRecordingLayout

    private let ciContext: CIContext
    private let srgbColorSpace: CGColorSpace
    private let canvasBounds: CGRect
    private let backgroundImage: CIImage

    init(layout: MultiDisplayRecordingLayout) {
        self.layout = layout
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.srgbColorSpace = srgb

        let options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingColorSpace: srgb,
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            var swOptions = options
            swOptions[.useSoftwareRenderer] = true
            self.ciContext = CIContext(options: swOptions)
        }

        let bounds = CGRect(
            x: 0,
            y: 0,
            width: max(0, layout.canvasPixelWidth),
            height: max(0, layout.canvasPixelHeight)
        )
        self.canvasBounds = bounds

        let charcoalColor = CIColor(
            red: 20.0 / 255.0,
            green: 20.0 / 255.0,
            blue: 22.0 / 255.0,
            alpha: 1.0,
            colorSpace: srgb
        ) ?? CIColor(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 22.0 / 255.0, alpha: 1.0)
        self.backgroundImage = CIImage(color: charcoalColor).cropped(to: bounds)
    }

    /// 将各槽位最新帧合成写入 `outputBuffer`。
    ///
    /// - Parameters:
    ///   - frames: 与 `layout.slots` 一一对应的可选 `CVPixelBuffer` 数组（缺帧槽位保持深炭背景 `#141416`）。
    ///   - outputBuffer: 目标画布 `CVPixelBuffer`（尺寸须与 `layout.canvasPixelWidth × canvasPixelHeight` 一致）。
    /// - Returns: 是否成功完成渲染。
    @discardableResult
    func compose(frames: [CVPixelBuffer?], into outputBuffer: CVPixelBuffer) -> Bool {
        let canvasW = layout.canvasPixelWidth
        let canvasH = layout.canvasPixelHeight
        guard canvasW > 0, canvasH > 0 else { return false }
        guard CVPixelBufferGetWidth(outputBuffer) == canvasW,
              CVPixelBufferGetHeight(outputBuffer) == canvasH else {
            return false
        }

        var composite = backgroundImage
        let canvasHeightCG = CGFloat(canvasH)

        for (idx, slot) in layout.slots.enumerated() {
            guard idx < frames.count, let pixelBuffer = frames[idx] else { continue }
            let img = CIImage(cvPixelBuffer: pixelBuffer)
            let srcExtent = img.extent
            guard srcExtent.width > 0, srcExtent.height > 0 else { continue }

            // `slot.destinationPixelRect` 为画布 Y-down（原点左上），
            // CoreImage 为 Y-up（原点左下），须做 `canvasH - maxY` 垂直映射。
            let destX = slot.destinationPixelRect.minX
            let destY = canvasHeightCG - slot.destinationPixelRect.maxY
            let destW = slot.destinationPixelRect.width
            let destH = slot.destinationPixelRect.height
            guard destW > 0, destH > 0 else { continue }

            let destRect = CGRect(x: destX, y: destY, width: destW, height: destH)
            let placed: CIImage
            if abs(srcExtent.width - destW) > 0.5 || abs(srcExtent.height - destH) > 0.5 {
                let scale = min(destW / srcExtent.width, destH / srcExtent.height)
                let scaledW = srcExtent.width * scale
                let scaledH = srcExtent.height * scale
                let offsetX = destX + (destW - scaledW) * 0.5
                let offsetY = destY + (destH - scaledH) * 0.5

                let toOrigin = CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY)
                let scaled = CGAffineTransform(scaleX: scale, y: scale)
                let toDest = CGAffineTransform(translationX: offsetX, y: offsetY)
                placed = img
                    .transformed(by: toOrigin.concatenating(scaled).concatenating(toDest))
                    .cropped(to: destRect)
            } else {
                let translation = CGAffineTransform(
                    translationX: destX - srcExtent.minX,
                    y: destY - srcExtent.minY
                )
                placed = img
                    .transformed(by: translation)
                    .cropped(to: destRect)
            }

            composite = placed.composited(over: composite)
        }

        ciContext.render(
            composite,
            to: outputBuffer,
            bounds: canvasBounds,
            colorSpace: srgbColorSpace
        )
        return true
    }

    /// 从合成画布 `CVPixelBuffer` 生成 sRGB `CGImage` 缩略图。
    func makeThumbnail(from outputBuffer: CVPixelBuffer) -> CGImage? {
        let width = CVPixelBufferGetWidth(outputBuffer)
        let height = CVPixelBufferGetHeight(outputBuffer)
        guard width > 0, height > 0 else { return nil }
        let image = CIImage(cvPixelBuffer: outputBuffer)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        return ciContext.createCGImage(
            image,
            from: rect,
            format: .BGRA8,
            colorSpace: srgbColorSpace
        )
    }
}
