import AppKit

/// 工具栏图标工厂：全面采用 Apple 原生 SF Symbols 矢量渲染 + 光学字号微调 + Hierarchical 分层质感。
///
/// 相比早期手绘 16×16 2x 位图：
/// - 原生矢量随任意 DPI 屏幕锐利呈现，具备 SF Pro 同源光学字重补偿与连续圆角曲率；
/// - 复合图标启用 `.preferringHierarchical()` 保持 `isTemplate = true`，
///   随 `NSButton.contentTintColor` 自动在浅/暗玻璃、悬停、选中态之间呈现主次层次；
/// - 针对不同字形的视觉体量做 ±1pt 光学平衡（如 `xmark` 收紧至 14pt、形状类统一 15.5pt），
///   让整排 16 个图标视觉中轴与墨量完全对齐。
@MainActor
enum TBIcon {
    /// 图标全集（与工具栏按钮一一对应）
    enum Kind {
        case arrow, rect, text, mosaic, sequence, highlight, ellipse
        case spotlight
        case undo, redo, ocr, pin, backdrop, eye, more
        case save, cancel, copy, scroll
        case record, recordGIF
    }

    private struct Spec {
        let symbol: String
        let pointSizeDelta: CGFloat
        let weight: NSFont.Weight
        let hierarchical: Bool
    }

    private static func spec(for kind: Kind) -> Spec {
        switch kind {
        case .arrow:
            return Spec(symbol: "arrow.up.right", pointSizeDelta: 0, weight: .medium, hierarchical: false)
        case .rect:
            return Spec(symbol: "rectangle", pointSizeDelta: 0.5, weight: .medium, hierarchical: false)
        case .ellipse:
            return Spec(symbol: "oval", pointSizeDelta: 0.5, weight: .medium, hierarchical: false)
        case .text:
            return Spec(symbol: "character.textbox", pointSizeDelta: 0, weight: .medium, hierarchical: true)
        case .mosaic:
            return Spec(symbol: "checkerboard.rectangle", pointSizeDelta: 0.5, weight: .medium, hierarchical: true)
        case .sequence:
            return Spec(symbol: "1.circle", pointSizeDelta: 0, weight: .medium, hierarchical: true)
        case .highlight:
            return Spec(symbol: "highlighter", pointSizeDelta: 0, weight: .medium, hierarchical: true)
        case .spotlight:
            // 聚光灯走自绘矢量（见 spotlightImage），此 spec 仅为 switch 穷尽占位
            return Spec(symbol: "rectangle.dashed", pointSizeDelta: 0.5, weight: .medium, hierarchical: false)
        case .scroll:
            return Spec(symbol: "rectangle.expand.vertical", pointSizeDelta: 0, weight: .medium, hierarchical: true)
        case .undo:
            return Spec(symbol: "arrow.uturn.backward", pointSizeDelta: -0.5, weight: .medium, hierarchical: false)
        case .redo:
            return Spec(symbol: "arrow.uturn.forward", pointSizeDelta: -0.5, weight: .medium, hierarchical: false)
        case .ocr:
            return Spec(symbol: "text.viewfinder", pointSizeDelta: 0, weight: .medium, hierarchical: true)
        case .pin:
            return Spec(symbol: "pin", pointSizeDelta: -0.5, weight: .medium, hierarchical: false)
        case .backdrop:
            return Spec(symbol: "sparkles.rectangle.stack", pointSizeDelta: 0, weight: .medium, hierarchical: true)
        case .eye:
            return Spec(symbol: "eye", pointSizeDelta: -0.5, weight: .medium, hierarchical: true)
        case .more:
            return Spec(symbol: "ellipsis", pointSizeDelta: -0.5, weight: .semibold, hierarchical: false)
        case .copy:
            return Spec(symbol: "doc.on.doc", pointSizeDelta: -1.0, weight: .medium, hierarchical: false)
        case .save:
            return Spec(symbol: "square.and.arrow.down", pointSizeDelta: -0.5, weight: .medium, hierarchical: true)
        case .cancel:
            return Spec(symbol: "xmark", pointSizeDelta: -1.5, weight: .semibold, hierarchical: false)
        case .record:
            return Spec(symbol: "video", pointSizeDelta: -0.5, weight: .medium, hierarchical: true)
        case .recordGIF:
            return Spec(symbol: "play.square.stack", pointSizeDelta: -0.5, weight: .medium, hierarchical: true)
        }
    }

    static func image(_ kind: Kind, pointSize: CGFloat = 15.5) -> NSImage {
        // 聚光灯：SF Symbols 无「矩形内透亮聚焦」的合适字形，改为自绘矢量（任意 DPI 清晰）
        if kind == .spotlight {
            return spotlightImage(pointSize: max(11, pointSize))
        }
        let s = spec(for: kind)
        return symbolImage(
            named: s.symbol,
            pointSize: max(11, pointSize + s.pointSizeDelta),
            weight: s.weight,
            hierarchical: s.hierarchical
        )
    }

    /// 聚光灯图标（自绘：圆角外框 + 中心实心亮块 = 「矩阵框内透亮聚焦」；模板图上色）
    private static func spotlightImage(pointSize: CGFloat) -> NSImage {
        let side = max(11, pointSize.rounded())
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            let unit = side / 17
            ctx.setAllowsAntialiasing(true)
            // 1. 外框（1.5pt 线宽）：洞口边界
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.5 * unit)
            ctx.addPath(CGPath(
                roundedRect: CGRect(x: 1.7 * unit, y: 1.7 * unit, width: 13.6 * unit, height: 13.6 * unit),
                cornerWidth: 3.3 * unit,
                cornerHeight: 3.3 * unit,
                transform: nil
            ))
            ctx.strokePath()
            // 2. 中心亮块：聚焦区透亮（实心，比外框更重，一眼读出「聚光」语义）
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.addPath(CGPath(
                roundedRect: CGRect(x: 5.1 * unit, y: 5.1 * unit, width: 6.8 * unit, height: 6.8 * unit),
                cornerWidth: 2.0 * unit,
                cornerHeight: 2.0 * unit,
                transform: nil
            ))
            ctx.fillPath()
        }
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    static func symbolImage(
        named name: String,
        pointSize: CGFloat = 15.0,
        weight: NSFont.Weight = .medium,
        hierarchical: Bool = true
    ) -> NSImage {
        var config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight, scale: .medium)
        if hierarchical {
            config = config.applying(.preferringHierarchical())
        }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
              let configured = base.withSymbolConfiguration(config) else {
            return NSImage(size: NSSize(width: pointSize, height: pointSize))
        }
        configured.isTemplate = true
        return configured
    }
}
