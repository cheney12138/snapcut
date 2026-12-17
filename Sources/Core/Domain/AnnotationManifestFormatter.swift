import CoreGraphics
import Foundation

/// 纯领域结构化标注语义清单生成器（F4）
///
/// 将画布上的矢量标注（序号/矩形/椭圆/箭头/高亮/文字/标尺/聚光灯/马赛克）整理为极简纯文本语义清单，
/// 供剪贴板/AI 上下文携带；严格控制总字符数 `<= maxCharacters`（480 字符）。
public enum AnnotationManifestFormatter {
    public static let maxCharacters = 480

    /// 将画布上的矢量标注（序号/矩形/椭圆/箭头/文字/标尺/聚光灯/马赛克）整理为极简纯文本语义清单。
    /// - 无有效标注返回 nil；
    /// - 自动按欧氏距离将邻近的 `.sequence` 序号与 `.rect`/`.ellipse`/`.arrow`/`.text`/`.ruler` 聚类合并；
    /// - 总长度严格控在 `<= maxCharacters`（480 字符内，超出优雅收尾 `… 另有 N 处标注`）。
    public static func format(
        annotations: [AnnotationModel],
        canvasSize: CGSize,
        sourceApp: String? = nil,
        windowTitle: String? = nil,
        scale: CGFloat = 1.0
    ) -> String? {
        guard !annotations.isEmpty else { return nil }

        let clusters = buildEntries(annotations: annotations, canvasSize: canvasSize, scale: scale)
        guard !clusters.isEmpty else { return nil }

        let header = formatHeader(
            canvasSize: canvasSize,
            sourceApp: sourceApp,
            windowTitle: windowTitle
        )
        return assembleManifest(header: header, entries: clusters)
    }

    // MARK: - 空间聚类与条目生成

    private struct SequenceCluster {
        let number: Int
        let anchor: CGPoint
        var shapeTags: [String] = []
        var texts: [String] = []
    }

    private static func buildEntries(
        annotations: [AnnotationModel],
        canvasSize: CGSize,
        scale: CGFloat
    ) -> [String] {
        var sequenceItems: [(number: Int, order: Int, anchor: CGPoint)] = []
        var otherItems: [(order: Int, annotation: AnnotationModel)] = []
        var mosaicCount = 0

        for (idx, item) in annotations.enumerated() {
            switch item.shape {
            case .sequence(let anchor):
                let number = item.index ?? (sequenceItems.count + 1)
                sequenceItems.append((number: number, order: idx, anchor: anchor))
            case .mosaic:
                mosaicCount += 1
            case .text:
                if let content = sanitizedText(item.text), !content.isEmpty {
                    otherItems.append((order: idx, annotation: item))
                }
            case .rect, .ellipse, .arrow, .highlight, .ruler, .spotlight:
                otherItems.append((order: idx, annotation: item))
            }
        }

        // 若画布仅有空白文字标注，视为无有效标注
        if sequenceItems.isEmpty && otherItems.isEmpty && mosaicCount == 0 {
            return []
        }

        // 按 `index ?? 顺序` 升序排列序号锚点
        let sortedSequences = sequenceItems.sorted { lhs, rhs in
            if lhs.number != rhs.number { return lhs.number < rhs.number }
            return lhs.order < rhs.order
        }

        var clusters = sortedSequences.map {
            SequenceCluster(number: $0.number, anchor: $0.anchor)
        }

        let minExtent = min(
            canvasSize.width.isFinite ? max(0, canvasSize.width) : 0,
            canvasSize.height.isFinite ? max(0, canvasSize.height) : 0
        )
        let threshold = max(CGFloat(90), minExtent * 0.14)

        var standaloneEntries: [String] = []
        for entry in otherItems {
            let annotation = entry.annotation
            if let clusterIndex = nearestClusterIndex(
                for: annotation,
                in: clusters,
                threshold: threshold
            ) {
                switch annotation.shape {
                case .text:
                    if let text = sanitizedText(annotation.text) {
                        clusters[clusterIndex].texts.append(text)
                    }
                default:
                    clusters[clusterIndex].shapeTags.append(
                        shapeTag(for: annotation, scale: scale)
                    )
                }
            } else {
                standaloneEntries.append(standaloneLine(for: annotation, scale: scale))
            }
        }

        var lines: [String] = clusters.map(clusterLine(for:))
        lines.append(contentsOf: standaloneEntries)
        if mosaicCount > 0 {
            lines.append("- [已打码脱敏 \(mosaicCount) 处]")
        }
        return lines
    }

    private static func nearestClusterIndex(
        for annotation: AnnotationModel,
        in clusters: [SequenceCluster],
        threshold: CGFloat
    ) -> Int? {
        guard !clusters.isEmpty else { return nil }
        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for (idx, cluster) in clusters.enumerated() {
            let dist = distance(from: cluster.anchor, to: annotation)
            if dist <= threshold, dist < bestDistance {
                bestDistance = dist
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func distance(from point: CGPoint, to annotation: AnnotationModel) -> CGFloat {
        switch annotation.shape {
        case .arrow(let from, let to), .highlight(let from, let to), .ruler(let from, let to):
            return distanceToSegment(point, from, to)
        default:
            let bounds = AnnotationEditorGeometry.boundingRect(for: annotation, textSize: nil)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            return min(
                hypot(point.x - center.x, point.y - center.y),
                distanceToRect(point, bounds)
            )
        }
    }

    private static func distanceToRect(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let minX = min(r.minX, r.maxX)
        let maxX = max(r.minX, r.maxX)
        let minY = min(r.minY, r.maxY)
        let maxY = max(r.minY, r.maxY)
        let clampedX = min(max(p.x, minX), maxX)
        let clampedY = min(max(p.y, minY), maxY)
        return hypot(p.x - clampedX, p.y - clampedY)
    }

    private static func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    // MARK: - 文本格式

    private static func formatHeader(
        canvasSize: CGSize,
        sourceApp: String?,
        windowTitle: String?
    ) -> String? {
        var parts: [String] = []
        if let app = sanitizedField(sourceApp, maxLength: 32) {
            parts.append(app)
        }
        if let title = sanitizedField(windowTitle, maxLength: 48) {
            parts.append(title)
        }
        let width = canvasSize.width.isFinite ? max(0, Int(canvasSize.width.rounded())) : 0
        let height = canvasSize.height.isFinite ? max(0, Int(canvasSize.height.rounded())) : 0
        if width > 0 && height > 0 {
            parts.append("\(width)×\(height)")
        }
        guard !parts.isEmpty else { return nil }
        return "[来源: \(parts.joined(separator: " · "))]"
    }

    private static func clusterLine(for cluster: SequenceCluster) -> String {
        let tag: String
        if cluster.shapeTags.isEmpty {
            tag = "序号 (\(roundedInt(cluster.anchor.x)),\(roundedInt(cluster.anchor.y)))"
        } else {
            tag = cluster.shapeTags.joined(separator: " + ")
        }
        if cluster.texts.isEmpty {
            return "- #\(cluster.number) [\(tag)]"
        }
        let mergedText = truncated(cluster.texts.joined(separator: "；"), maxLength: 72)
        return "- #\(cluster.number) [\(tag)]：\"\(mergedText)\""
    }

    private static func standaloneLine(for annotation: AnnotationModel, scale: CGFloat) -> String {
        switch annotation.shape {
        case .ruler(let from, let to):
            let label = AnnotationModel.formattedRulerLabel(
                from: from,
                to: to,
                scale: scale,
                showPixels: annotation.rulerShowPixels
            )
            return "- [标尺 \(label)]：(\(roundedInt(from.x)),\(roundedInt(from.y)) → \(roundedInt(to.x)),\(roundedInt(to.y)))"
        case .text(let anchor):
            let content = truncated(sanitizedText(annotation.text) ?? "", maxLength: 72)
            return "- [文字 (\(roundedInt(anchor.x)),\(roundedInt(anchor.y)))]：\"\(content)\""
        default:
            return "- [\(shapeTag(for: annotation, scale: scale))]"
        }
    }

    private static func shapeTag(for annotation: AnnotationModel, scale: CGFloat) -> String {
        switch annotation.shape {
        case .rect(let r):
            let nr = normalized(r)
            return "矩形 (\(roundedInt(nr.minX)),\(roundedInt(nr.minY)) \(roundedInt(nr.width))×\(roundedInt(nr.height)))"
        case .ellipse(let center, let rx, let ry):
            let w = abs(rx) * 2
            let h = abs(ry) * 2
            let x = center.x - abs(rx)
            let y = center.y - abs(ry)
            return "椭圆 (\(roundedInt(x)),\(roundedInt(y)) \(roundedInt(w))×\(roundedInt(h)))"
        case .spotlight(let r):
            let nr = normalized(r)
            return "聚光灯 (\(roundedInt(nr.minX)),\(roundedInt(nr.minY)) \(roundedInt(nr.width))×\(roundedInt(nr.height)))"
        case .arrow(_, let to):
            return "箭头 -> (\(roundedInt(to.x)),\(roundedInt(to.y)))"
        case .highlight(let from, let to):
            return "高亮 (\(roundedInt(from.x)),\(roundedInt(from.y)) → \(roundedInt(to.x)),\(roundedInt(to.y)))"
        case .ruler(let from, let to):
            let label = AnnotationModel.formattedRulerLabel(
                from: from,
                to: to,
                scale: scale,
                showPixels: annotation.rulerShowPixels
            )
            return "标尺 \(label) (\(roundedInt(from.x)),\(roundedInt(from.y)) → \(roundedInt(to.x)),\(roundedInt(to.y)))"
        case .sequence(let anchor):
            return "序号 (\(roundedInt(anchor.x)),\(roundedInt(anchor.y)))"
        case .text(let anchor):
            return "文字 (\(roundedInt(anchor.x)),\(roundedInt(anchor.y)))"
        case .mosaic(let r):
            let nr = normalized(r)
            return "马赛克 (\(roundedInt(nr.minX)),\(roundedInt(nr.minY)) \(roundedInt(nr.width))×\(roundedInt(nr.height)))"
        }
    }

    // MARK: - 长度控制（<= maxCharacters）

    private static func assembleManifest(header: String?, entries: [String]) -> String {
        let fullLines = (header.map { [$0] } ?? []) + entries
        let fullText = fullLines.joined(separator: "\n")
        if fullText.count <= maxCharacters {
            return fullText
        }

        // 从最多可容纳的条目数开始向下试探，确保附带收尾提示后仍 <= maxCharacters
        for count in stride(from: entries.count - 1, through: 0, by: -1) {
            let omitted = entries.count - count
            let suffix = "… 另有 \(omitted) 处标注"
            var lines: [String] = []
            if let header { lines.append(header) }
            if count > 0 { lines.append(contentsOf: entries.prefix(count)) }
            lines.append(suffix)
            let candidate = lines.joined(separator: "\n")
            if candidate.count <= maxCharacters {
                return candidate
            }
        }

        // 兜底硬裁剪（仅当 header 极长时触发）
        return String(fullText.prefix(maxCharacters))
    }

    // MARK: - 辅助工具

    private static func normalized(_ r: CGRect) -> CGRect {
        CGRect(
            x: min(r.minX, r.maxX),
            y: min(r.minY, r.maxY),
            width: abs(r.width),
            height: abs(r.height)
        )
    }

    private static func roundedInt(_ value: CGFloat) -> Int {
        value.isFinite ? Int(value.rounded()) : 0
    }

    private static func sanitizedText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    private static func sanitizedField(_ raw: String?, maxLength: Int) -> String? {
        guard let text = sanitizedText(raw) else { return nil }
        return truncated(text, maxLength: maxLength)
    }

    private static func truncated(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }
}
