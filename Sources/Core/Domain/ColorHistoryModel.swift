import Foundation

/// 取色历史条目（纯 RGB 数值 + HEX / RGB / HSL 标准格式化）
public struct ColorHistoryEntry: Equatable, Sendable, Codable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// 大写十六进制色值，如 `#FF7A00`
    public var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    /// CSS `rgb(R, G, B)` 格式
    public var rgbString: String {
        "rgb(\(r), \(g), \(b))"
    }

    /// 标准 RGB→HSL 换算（`hsl(H, S%, L%)`，整数口径，与 `FrozenSampler` 一致）
    public var hslString: String {
        let rf = Double(r) / 255.0
        let gf = Double(g) / 255.0
        let bf = Double(b) / 255.0
        let maxV = max(rf, gf, bf)
        let minV = min(rf, gf, bf)
        let delta = maxV - minV
        let lightness = (maxV + minV) / 2.0

        var hue = 0.0
        var saturation = 0.0
        if delta > 0 {
            saturation = lightness > 0.5
                ? delta / (2.0 - maxV - minV)
                : delta / (maxV + minV)
            if maxV == rf {
                hue = (gf - bf) / delta + (gf < bf ? 6.0 : 0.0)
            } else if maxV == gf {
                hue = (bf - rf) / delta + 2.0
            } else {
                hue = (rf - gf) / delta + 4.0
            }
            hue /= 6.0
        }

        let h = min(360, max(0, Int((hue * 360.0).rounded())))
        let s = min(100, max(0, Int((saturation * 100.0).rounded())))
        let l = min(100, max(0, Int((lightness * 100.0).rounded())))
        return "hsl(\(h), \(s)%, \(l)%)"
    }
}

/// 固定容量的最近取色历史栈（最新在 index 0，去重置顶，超出容量截断尾部）
public struct ColorHistoryStack: Equatable, Sendable, Codable {
    public static let defaultCapacity = 8

    public private(set) var entries: [ColorHistoryEntry]
    public let capacity: Int

    public init(entries: [ColorHistoryEntry] = [], capacity: Int = ColorHistoryStack.defaultCapacity) {
        let safeCapacity = max(1, capacity)
        self.capacity = safeCapacity
        var unique: [ColorHistoryEntry] = []
        unique.reserveCapacity(min(entries.count, safeCapacity))
        for entry in entries where !unique.contains(entry) {
            unique.append(entry)
            if unique.count >= safeCapacity {
                break
            }
        }
        self.entries = unique
    }

    private enum CodingKeys: String, CodingKey {
        case entries
        case capacity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedCapacity = (try? container.decodeIfPresent(Int.self, forKey: .capacity)) ?? Self.defaultCapacity
        let decodedEntries = (try? container.decodeIfPresent([ColorHistoryEntry].self, forKey: .entries)) ?? []
        self.init(entries: decodedEntries, capacity: decodedCapacity)
    }

    /// 压入新取色：若已存在则先移除旧位置再插到队首（index 0），超出容量截断
    public mutating func push(_ entry: ColorHistoryEntry) {
        entries.removeAll { $0 == entry }
        entries.insert(entry, at: 0)
        if entries.count > capacity {
            entries = Array(entries.prefix(capacity))
        }
    }

    /// 清空全部历史色值
    public mutating func clear() {
        entries.removeAll()
    }
}
