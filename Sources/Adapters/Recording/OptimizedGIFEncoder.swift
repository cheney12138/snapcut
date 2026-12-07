import Foundation

/// 纯 Swift 6 高压缩 GIF89a 编码器（无外部依赖，针对屏幕录制场景优化）
///
/// 核心压缩管线：
/// 1. **相邻静止帧去重**：快速步进抽样计算 RGB MAD 与变化像素占比，合并冗余帧时长；
/// 2. **全局 255 色 Median-Cut 调色板 + 5-bit RGB LUT**：索引 `255` 固定保留为透明色，
///    桶内取实际像素均值（纯白 `#FFFFFF` / 纯黑 `#000000` 零色偏），静态区域零抖动；
/// 3. **脏矩形（Dirty Bounding Box）+ 透明差分编码**：每帧仅编码变化像素的最小外接矩形，
///    未变像素及轻微压缩噪点（通道差 `<= 4`）写透明索引 `255` 并设 `disposal = 1`；
/// 4. **标准 GIF89a 变长 LZW 压缩**：`minCodeSize = 8`、`9...12` 位动态增位、`4096` 自动 Clear，
///    定长开放寻址哈希表零堆分配、毫秒级写盘。
enum OptimizedGIFEncoder: Sendable {
    enum ChannelOrder: Sendable {
        /// byte 0 = B, byte 1 = G, byte 2 = R, byte 3 = A（与 AVAssetReader 32BGRA / CoreGraphics byteOrder32Little 一致）
        case bgra
        /// byte 0 = R, byte 1 = G, byte 2 = B, byte 3 = A
        case rgba
    }

    /// 紧凑 4 bytes/pixel 原始帧数据
    struct RawFrame: Sendable {
        let width: Int
        let height: Int
        /// 紧凑像素缓冲（长度 = `width * height * 4`，通道顺序由 `channelOrder` 指定，默认 BGRA）
        let rgba: [UInt8]
        let channelOrder: ChannelOrder
        /// 显示时长（秒）
        var delay: Double

        init(
            width: Int,
            height: Int,
            rgba: [UInt8],
            channelOrder: ChannelOrder = .bgra,
            delay: Double
        ) {
            self.width = width
            self.height = height
            self.rgba = rgba
            self.channelOrder = channelOrder
            self.delay = delay
        }
    }

    enum EncoderError: Error, LocalizedError {
        case noFrames
        case invalidDimensions
        case dimensionMismatch

        var errorDescription: String? {
            switch self {
            case .noFrames: return "没有可用于编码 GIF 的视频帧"
            case .invalidDimensions: return "GIF 帧尺寸或像素缓冲区无效"
            case .dimensionMismatch: return "GIF 帧尺寸不一致"
            }
        }
    }

    /// 合并相邻静止帧后的最大单帧延迟（秒）
    private static let maxFrameDelay: Double = 600.0
    /// 保留为透明色的全局调色板索引
    private static let transparentIndex: UInt8 = 255
    /// 最大调色板色数（索引 0..<255，255 留作透明）
    private static let maxPaletteColors: Int = 255

    // MARK: - 公开入口

    /// 一次性编码完整帧序列为高压缩 GIF89a 文件
    static func encode(
        frames: [RawFrame],
        to url: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> (writtenFrames: Int, fileSizeBytes: Int64) {
        var session = Session()
        for frame in frames {
            try Task.checkCancellation()
            try session.append(frame)
        }
        let result = try session.finalize(to: url, onProgress: onProgress)
        return (result.writtenFrames, result.fileSizeBytes)
    }

    // MARK: - 流式去重会话（解码期间实时合并静止帧，避免 450 帧无脑堆内存）

    struct Session: Sendable {
        private var dedupedFrames: [RawFrame] = []
        private var expectedWidth: Int = 0
        private var expectedHeight: Int = 0
        private var expectedOrder: ChannelOrder?

        /// 收录一帧并立即与上一保留帧做静止去重；若几乎无变化则把 `delay` 合并回上一帧并丢弃缓冲
        mutating func append(_ frame: RawFrame) throws {
            guard frame.width > 0, frame.width <= 65535,
                  frame.height > 0, frame.height <= 65535,
                  frame.rgba.count == frame.width * frame.height * 4 else {
                throw EncoderError.invalidDimensions
            }

            if dedupedFrames.isEmpty {
                expectedWidth = frame.width
                expectedHeight = frame.height
                expectedOrder = frame.channelOrder
                var normalized = frame
                normalized.delay = Self.clampedDelay(frame.delay)
                dedupedFrames.append(normalized)
                return
            }

            guard frame.width == expectedWidth, frame.height == expectedHeight else {
                throw EncoderError.dimensionMismatch
            }

            let lastIdx = dedupedFrames.count - 1
            if Self.areFramesNearlyIdentical(dedupedFrames[lastIdx], frame) {
                dedupedFrames[lastIdx].delay = min(
                    OptimizedGIFEncoder.maxFrameDelay,
                    dedupedFrames[lastIdx].delay + max(0.0, frame.delay)
                )
                return
            }

            var normalized = frame
            normalized.delay = Self.clampedDelay(frame.delay)
            dedupedFrames.append(normalized)
        }

        /// 对最后一帧追加额外显示时长（用于末尾 PTS 漂移补齐）
        mutating func extendLastFrameDelay(by extraDelay: Double) {
            guard !dedupedFrames.isEmpty, extraDelay > 0 else { return }
            let lastIdx = dedupedFrames.count - 1
            dedupedFrames[lastIdx].delay = min(
                OptimizedGIFEncoder.maxFrameDelay,
                dedupedFrames[lastIdx].delay + extraDelay
            )
        }

        var deduplicatedFrameCount: Int { dedupedFrames.count }

        /// 2× 均匀抽稀：每 2 帧合并为第 1 帧并累加第 2 帧的 `delay`，
        /// 保持总时长与首尾完整，同时将内存占用减半（防超长动态 GIF 录制 OOM）
        mutating func thinByHalf() {
            guard dedupedFrames.count >= 2 else { return }
            var thinned = [RawFrame]()
            thinned.reserveCapacity((dedupedFrames.count + 1) / 2)
            var index = 0
            while index < dedupedFrames.count {
                var kept = dedupedFrames[index]
                if index + 1 < dedupedFrames.count {
                    kept.delay = min(
                        OptimizedGIFEncoder.maxFrameDelay,
                        kept.delay + dedupedFrames[index + 1].delay
                    )
                }
                thinned.append(kept)
                index += 2
            }
            dedupedFrames = thinned
        }

        /// 执行全局调色板量化、脏矩形透明差分与 LZW 编码落盘
        func finalize(
            to url: URL,
            onProgress: (@Sendable (Double) -> Void)? = nil
        ) throws -> (writtenFrames: Int, dedupedFrames: Int, fileSizeBytes: Int64) {
            guard !dedupedFrames.isEmpty else { throw EncoderError.noFrames }
            try Task.checkCancellation()

            let width = expectedWidth
            let height = expectedHeight
            let dedupedCount = dedupedFrames.count

            // 步骤 2：采样最多 8 帧构建 5-bit 直方图 + Median-Cut 255 色调色板 + O(1) LUT
            var lut = try OptimizedGIFEncoder.buildPaletteLUT(from: dedupedFrames)
            onProgress?(0.10)

            // 创建输出文件并流式写入（仅在内存中保留一帧待定 GCE 缓冲以支持全静止帧 delay 回填）
            let created = FileManager.default.createFile(atPath: url.path, contents: nil)
            guard created else {
                throw CocoaError(.fileWriteUnknown)
            }
            let fileHandle = try FileHandle(forWritingTo: url)
            defer { try? fileHandle.close() }

            var headerAndGCT = [UInt8]()
            headerAndGCT.reserveCapacity(6 + 7 + 768 + 19)
            OptimizedGIFEncoder.appendGIFHeader(
                to: &headerAndGCT,
                width: width,
                height: height,
                paletteRGB: lut.paletteRGB
            )
            try fileHandle.write(contentsOf: headerAndGCT)

            // 步骤 3 & 4：脏矩形透明差分 + LZW 编码
            let pixelCount = width * height
            let canvasOrder = dedupedFrames[0].channelOrder
            let (canvasROff, canvasGOff, canvasBOff) = OptimizedGIFEncoder.channelOffsets(for: canvasOrder)
            var prevIndexed = [UInt8](repeating: 0, count: pixelCount)
            var prevRGBA = [UInt8](repeating: 0, count: pixelCount * 4)
            var scratchIndices = [UInt8](repeating: 0, count: pixelCount)
            var subPixels = [UInt8](repeating: 0, count: pixelCount)
            var lzw = LZWCompressor()

            var pendingFrameBytes: [UInt8]?
            var pendingDelay: Double = 0
            var writtenFrames = 0

            for frameIdx in 0..<dedupedCount {
                try Task.checkCancellation()
                let frame = dedupedFrames[frameIdx]

                if frameIdx == 0 {
                    // 第 0 帧：全画布编码，transparent = 0
                    frame.rgba.withUnsafeBufferPointer { srcBuf in
                        scratchIndices.withUnsafeMutableBufferPointer { scratchBuf in
                            prevIndexed.withUnsafeMutableBufferPointer { prevIdxBuf in
                                prevRGBA.withUnsafeMutableBufferPointer { prevRGBABuf in
                                    lut.withUnsafeLUTPointers { palPtr, palCount, lutPtr in
                                        let srcBase = srcBuf.baseAddress!
                                        let scratchBase = scratchBuf.baseAddress!
                                        let prevIdxBase = prevIdxBuf.baseAddress!
                                        let prevRGBABase = prevRGBABuf.baseAddress!

                                        memcpy(prevRGBABase, srcBase, pixelCount * 4)

                                        var byteIdx = 0
                                        for p in 0..<pixelCount {
                                            let r = srcBase[byteIdx + canvasROff]
                                            let g = srcBase[byteIdx + canvasGOff]
                                            let b = srcBase[byteIdx + canvasBOff]
                                            byteIdx += 4

                                            let bucket = (Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)
                                            var idx = lutPtr[bucket]
                                            if idx == OptimizedGIFEncoder.transparentIndex {
                                                idx = PaletteLUT.computeAndCache(
                                                    bucket: bucket,
                                                    paletteRGB: palPtr,
                                                    paletteCount: palCount,
                                                    table: lutPtr
                                                )
                                            }
                                            scratchBase[p] = idx
                                            prevIdxBase[p] = idx
                                        }
                                    }
                                }
                            }
                        }
                    }

                    var encoded = [UInt8]()
                    encoded.reserveCapacity(max(64, pixelCount / 4))
                    OptimizedGIFEncoder.appendFrameBlock(
                        to: &encoded,
                        left: 0,
                        top: 0,
                        width: width,
                        height: height,
                        delay: frame.delay,
                        hasTransparency: false,
                        pixels: scratchIndices,
                        pixelCount: pixelCount,
                        lzw: &lzw
                    )
                    pendingFrameBytes = encoded
                    pendingDelay = frame.delay
                } else {
                    // 第 k >= 1 帧：预填透明索引 + UInt64 双像素静止跳过 + 脏矩形定位
                    var minX = width
                    var minY = height
                    var maxX = -1
                    var maxY = -1

                    let sameOrder = frame.channelOrder == canvasOrder
                    let (srcROff, srcGOff, srcBOff) = OptimizedGIFEncoder.channelOffsets(for: frame.channelOrder)

                    frame.rgba.withUnsafeBufferPointer { srcBuf in
                        scratchIndices.withUnsafeMutableBufferPointer { scratchBuf in
                            prevIndexed.withUnsafeMutableBufferPointer { prevIdxBuf in
                                prevRGBA.withUnsafeMutableBufferPointer { prevRGBABuf in
                                    lut.withUnsafeLUTPointers { palPtr, palCount, lutPtr in
                                        let srcBase = srcBuf.baseAddress!
                                        let scratchBase = scratchBuf.baseAddress!
                                        let prevIdxBase = prevIdxBuf.baseAddress!
                                        let prevRGBABase = prevRGBABuf.baseAddress!
                                        let srcRaw = UnsafeRawPointer(srcBase)
                                        let prevRaw = UnsafeRawPointer(prevRGBABase)

                                        memset(scratchBase, Int32(OptimizedGIFEncoder.transparentIndex), pixelCount)

                                        let pairLimit = width - 1
                                        let rowBytes = width * 4

                                        if sameOrder {
                                            for y in 0..<height {
                                                let rowPixelStart = y * width
                                                let rowByteStart = y * rowBytes
                                                var x = 0
                                                var byteOffset = rowByteStart

                                                while x < width {
                                                    if x < pairLimit {
                                                        if srcRaw.loadUnaligned(fromByteOffset: byteOffset, as: UInt64.self)
                                                            == prevRaw.loadUnaligned(fromByteOffset: byteOffset, as: UInt64.self) {
                                                            x += 2
                                                            byteOffset += 8
                                                            continue
                                                        }
                                                    }

                                                    if srcRaw.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
                                                        == prevRaw.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self) {
                                                        x += 1
                                                        byteOffset += 4
                                                        continue
                                                    }

                                                    let r = srcBase[byteOffset + canvasROff]
                                                    let g = srcBase[byteOffset + canvasGOff]
                                                    let b = srcBase[byteOffset + canvasBOff]
                                                    let pr = prevRGBABase[byteOffset + canvasROff]
                                                    let pg = prevRGBABase[byteOffset + canvasGOff]
                                                    let pb = prevRGBABase[byteOffset + canvasBOff]

                                                    let dr = r >= pr ? Int(r &- pr) : Int(pr &- r)
                                                    let dg = g >= pg ? Int(g &- pg) : Int(pg &- g)
                                                    let db = b >= pb ? Int(b &- pb) : Int(pb &- b)
                                                    if dr <= 4 && dg <= 4 && db <= 4 {
                                                        // 过滤视频轻微压缩噪点，保留 prevIndexed[p] 与 prevRGBA
                                                        x += 1
                                                        byteOffset += 4
                                                        continue
                                                    }

                                                    let bucket = (Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)
                                                    var curIdx = lutPtr[bucket]
                                                    if curIdx == OptimizedGIFEncoder.transparentIndex {
                                                        curIdx = PaletteLUT.computeAndCache(
                                                            bucket: bucket,
                                                            paletteRGB: palPtr,
                                                            paletteCount: palCount,
                                                            table: lutPtr
                                                        )
                                                    }

                                                    let p = rowPixelStart + x
                                                    if curIdx == prevIdxBase[p] {
                                                        x += 1
                                                        byteOffset += 4
                                                        continue
                                                    }

                                                    scratchBase[p] = curIdx
                                                    prevIdxBase[p] = curIdx
                                                    prevRGBABase[byteOffset] = srcBase[byteOffset]
                                                    prevRGBABase[byteOffset + 1] = srcBase[byteOffset + 1]
                                                    prevRGBABase[byteOffset + 2] = srcBase[byteOffset + 2]
                                                    prevRGBABase[byteOffset + 3] = srcBase[byteOffset + 3]

                                                    if x < minX { minX = x }
                                                    if x > maxX { maxX = x }
                                                    if y < minY { minY = y }
                                                    if y > maxY { maxY = y }

                                                    x += 1
                                                    byteOffset += 4
                                                }
                                            }
                                        } else {
                                            // 跨字节序回落路径（罕见混合 BGRA/RGBA 会话）
                                            for y in 0..<height {
                                                let rowPixelStart = y * width
                                                var byteOffset = y * rowBytes
                                                for x in 0..<width {
                                                    let r = srcBase[byteOffset + srcROff]
                                                    let g = srcBase[byteOffset + srcGOff]
                                                    let b = srcBase[byteOffset + srcBOff]
                                                    let pr = prevRGBABase[byteOffset + canvasROff]
                                                    let pg = prevRGBABase[byteOffset + canvasGOff]
                                                    let pb = prevRGBABase[byteOffset + canvasBOff]

                                                    let dr = r >= pr ? Int(r &- pr) : Int(pr &- r)
                                                    let dg = g >= pg ? Int(g &- pg) : Int(pg &- g)
                                                    let db = b >= pb ? Int(b &- pb) : Int(pb &- b)
                                                    if dr <= 4 && dg <= 4 && db <= 4 {
                                                        byteOffset += 4
                                                        continue
                                                    }

                                                    let bucket = (Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)
                                                    var curIdx = lutPtr[bucket]
                                                    if curIdx == OptimizedGIFEncoder.transparentIndex {
                                                        curIdx = PaletteLUT.computeAndCache(
                                                            bucket: bucket,
                                                            paletteRGB: palPtr,
                                                            paletteCount: palCount,
                                                            table: lutPtr
                                                        )
                                                    }

                                                    let p = rowPixelStart + x
                                                    if curIdx == prevIdxBase[p] {
                                                        byteOffset += 4
                                                        continue
                                                    }

                                                    scratchBase[p] = curIdx
                                                    prevIdxBase[p] = curIdx
                                                    prevRGBABase[byteOffset + canvasROff] = r
                                                    prevRGBABase[byteOffset + canvasGOff] = g
                                                    prevRGBABase[byteOffset + canvasBOff] = b

                                                    if x < minX { minX = x }
                                                    if x > maxX { maxX = x }
                                                    if y < minY { minY = y }
                                                    if y > maxY { maxY = y }

                                                    byteOffset += 4
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if maxX < minX || maxY < minY {
                        // 整帧量化后无变化 → 合并 delay 回上一已编码帧并跳过
                        pendingDelay = min(OptimizedGIFEncoder.maxFrameDelay, pendingDelay + frame.delay)
                    } else {
                        // 先把上一待定帧（回填其最终 delay）刷入文件
                        if var ready = pendingFrameBytes {
                            OptimizedGIFEncoder.patchGCEDelay(&ready, delaySeconds: pendingDelay)
                            try fileHandle.write(contentsOf: ready)
                            writtenFrames += 1
                        }

                        let subW = maxX - minX + 1
                        let subH = maxY - minY + 1
                        let subCount = subW * subH
                        scratchIndices.withUnsafeBufferPointer { scratchBuf in
                            subPixels.withUnsafeMutableBufferPointer { dstBuf in
                                let scratchBase = scratchBuf.baseAddress!
                                let dstBase = dstBuf.baseAddress!
                                if subW == width {
                                    _ = memcpy(dstBase, scratchBase + minY * width, subCount)
                                } else {
                                    for row in 0..<subH {
                                        _ = memcpy(dstBase + row * subW, scratchBase + (minY + row) * width + minX, subW)
                                    }
                                }
                            }
                        }

                        var encoded = [UInt8]()
                        encoded.reserveCapacity(max(64, subCount / 4))
                        OptimizedGIFEncoder.appendFrameBlock(
                            to: &encoded,
                            left: minX,
                            top: minY,
                            width: subW,
                            height: subH,
                            delay: frame.delay,
                            hasTransparency: true,
                            pixels: subPixels,
                            pixelCount: subCount,
                            lzw: &lzw
                        )
                        pendingFrameBytes = encoded
                        pendingDelay = frame.delay
                    }
                }

                let fraction = 0.10 + 0.90 * (Double(frameIdx + 1) / Double(dedupedCount))
                onProgress?(fraction)
            }

            // 刷出最后一帧；若全片静止只剩 1 帧且时长 >= 0.04s，补一帧 1×1 全透明帧保持 2 帧总时长不变
            // （避免部分接收方把 1 帧 GIF 当静图）
            if var lastBytes = pendingFrameBytes {
                if writtenFrames == 0 && pendingDelay >= 0.04 {
                    let firstDelay = pendingDelay / 2.0
                    let secondDelay = pendingDelay - firstDelay
                    OptimizedGIFEncoder.patchGCEDelay(&lastBytes, delaySeconds: firstDelay)
                    try fileHandle.write(contentsOf: lastBytes)
                    writtenFrames += 1

                    var tailFrame = [UInt8]()
                    tailFrame.reserveCapacity(32)
                    OptimizedGIFEncoder.appendFrameBlock(
                        to: &tailFrame,
                        left: 0,
                        top: 0,
                        width: 1,
                        height: 1,
                        delay: secondDelay,
                        hasTransparency: true,
                        pixels: [OptimizedGIFEncoder.transparentIndex],
                        pixelCount: 1,
                        lzw: &lzw
                    )
                    try fileHandle.write(contentsOf: tailFrame)
                    writtenFrames += 1
                } else {
                    OptimizedGIFEncoder.patchGCEDelay(&lastBytes, delaySeconds: pendingDelay)
                    try fileHandle.write(contentsOf: lastBytes)
                    writtenFrames += 1
                }
            }

            // 文件尾 0x3B
            try fileHandle.write(contentsOf: [0x3B])
            try fileHandle.synchronize()

            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            return (writtenFrames, dedupedCount, fileSize)
        }

        private static func clampedDelay(_ delay: Double) -> Double {
            guard delay.isFinite, delay > 0 else { return 0.02 }
            return min(OptimizedGIFEncoder.maxFrameDelay, max(0.02, delay))
        }

        /// 相邻帧快速去重：2×2 步进抽样计算 RGB 平均绝对差（MAD）和变化像素占比
        private static func areFramesNearlyIdentical(_ a: RawFrame, _ b: RawFrame) -> Bool {
            let w = a.width
            let h = a.height
            let sameOrder = a.channelOrder == b.channelOrder
            let (ar, ag, ab) = OptimizedGIFEncoder.channelOffsets(for: a.channelOrder)
            let (br, bg, bb) = OptimizedGIFEncoder.channelOffsets(for: b.channelOrder)

            var sumAbsDiff = 0
            var changedCount = 0
            var strongChangedCount = 0
            var sampledCount = 0

            a.rgba.withUnsafeBufferPointer { bufA in
                b.rgba.withUnsafeBufferPointer { bufB in
                    let ptrA = bufA.baseAddress!
                    let ptrB = bufB.baseAddress!
                    let rawA = UnsafeRawPointer(ptrA)
                    let rawB = UnsafeRawPointer(ptrB)
                    let yStep = h >= 4 ? 2 : 1
                    let xStep = w >= 4 ? 2 : 1
                    var y = 0
                    while y < h {
                        let rowBase = y * w
                        var x = (y & 2) == 0 ? 0 : (xStep > 1 ? 1 : 0)
                        while x < w {
                            let base = (rowBase + x) * 4
                            if sameOrder {
                                if rawA.loadUnaligned(fromByteOffset: base, as: UInt32.self)
                                    == rawB.loadUnaligned(fromByteOffset: base, as: UInt32.self) {
                                    sampledCount += 1
                                    x += xStep
                                    continue
                                }
                            }
                            let aR = ptrA[base + ar]
                            let bR = ptrB[base + br]
                            let aG = ptrA[base + ag]
                            let bG = ptrB[base + bg]
                            let aB = ptrA[base + ab]
                            let bB = ptrB[base + bb]
                            let dr = aR >= bR ? Int(aR &- bR) : Int(bR &- aR)
                            let dg = aG >= bG ? Int(aG &- bG) : Int(bG &- aG)
                            let db = aB >= bB ? Int(aB &- bB) : Int(bB &- aB)
                            sumAbsDiff += dr + dg + db
                            let maxDiff = max(dr, max(dg, db))
                            if maxDiff > 6 {
                                changedCount += 1
                                if maxDiff > 24 {
                                    strongChangedCount += 1
                                }
                            }
                            sampledCount += 1
                            x += xStep
                        }
                        y += yStep
                    }
                }
            }

            guard sampledCount > 0 else { return true }
            let mad = Double(sumAbsDiff) / Double(sampledCount * 3)
            let changedRatio = Double(changedCount) / Double(sampledCount)
            // 保留局部强变化（如小光标移动/输入法闪烁），其余静止噪声帧合并
            return mad < 0.8 && changedRatio < 0.001 && strongChangedCount < 16
        }
    }

    // MARK: - 颜色量化与 5-bit 查找表

    private struct HistogramBucket {
        let bucketIndex: Int
        var sumR: Int
        var sumG: Int
        var sumB: Int
        var count: Int
        var meanR: Int
        var meanG: Int
        var meanB: Int
    }

    private struct ColorBox {
        var start: Int
        var end: Int
        var totalCount: Int
        var minR: Int
        var maxR: Int
        var minG: Int
        var maxG: Int
        var minB: Int
        var maxB: Int

        var maxRange: Int {
            max(maxR - minR, max(maxG - minG, maxB - minB))
        }

        var splitChannel: Int {
            let rSpan = maxR - minR
            let gSpan = maxG - minG
            let bSpan = maxB - minB
            if gSpan >= rSpan && gSpan >= bSpan { return 1 }
            if rSpan >= bSpan { return 0 }
            return 2
        }

        var splitScore: Double {
            let bucketSpan = end - start
            guard bucketSpan > 1, maxRange > 0 else { return -1 }
            // 按色域跨度 × 独立色桶数权重切分（而非像素总数），避免大面积白/灰背景霸占色槽导致小面积红/绿/浅蓝掉色
            let rSpan = maxR - minR
            let gSpan = maxG - minG
            let bSpan = maxB - minB
            let volumeSpread = Double(maxRange) + 0.35 * Double(rSpan + gSpan + bSpan - maxRange)
            return volumeSpread * pow(Double(bucketSpan), 0.30)
        }
    }

    private struct PaletteLUT {
        let paletteRGB: [UInt8] // 768 bytes
        let paletteCount: Int
        private var table: [UInt8] // 32768 bytes, 0xFF = 未命中待按需填充

        init(paletteRGB: [UInt8], paletteCount: Int, table: [UInt8]) {
            self.paletteRGB = paletteRGB
            self.paletteCount = paletteCount
            self.table = table
        }

        mutating func withUnsafeLUTPointers<R>(
            _ body: (UnsafePointer<UInt8>, Int, UnsafeMutablePointer<UInt8>) throws -> R
        ) rethrows -> R {
            let count = paletteCount
            return try paletteRGB.withUnsafeBufferPointer { palBuf in
                try table.withUnsafeMutableBufferPointer { tableBuf in
                    try body(palBuf.baseAddress!, count, tableBuf.baseAddress!)
                }
            }
        }

        static func computeAndCache(
            bucket: Int,
            paletteRGB: UnsafePointer<UInt8>,
            paletteCount: Int,
            table: UnsafeMutablePointer<UInt8>
        ) -> UInt8 {
            // 未出现在采样帧里的空桶：按人眼视觉感知加权 RGB 距离映射到 255 色之一并缓存（之后 O(1)）
            let r5 = bucket >> 10
            let g5 = (bucket >> 5) & 0x1F
            let b5 = bucket & 0x1F
            let br = (r5 << 3) | (r5 >> 2)
            let bg = (g5 << 3) | (g5 >> 2)
            let bb = (b5 << 3) | (b5 >> 2)

            var bestIdx: UInt8 = 0
            var bestDist = Int.max
            for i in 0..<paletteCount {
                let base = i * 3
                let dr = br - Int(paletteRGB[base])
                let dg = bg - Int(paletteRGB[base + 1])
                let db = bb - Int(paletteRGB[base + 2])
                let dist = 2 * dr * dr + 4 * dg * dg + 3 * db * db
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = UInt8(i)
                    if dist == 0 { break }
                }
            }
            table[bucket] = bestIdx
            return bestIdx
        }
    }

    /// 抽取最多 12 帧跑 5-bit RGB 直方图 + 空间中点 Median-Cut（最多 255 色）并预填充 32768 字节查找表
    private static func buildPaletteLUT(from frames: [RawFrame]) throws -> PaletteLUT {
        let bucketCount = 32768
        var sumR = [Int](repeating: 0, count: bucketCount)
        var sumG = [Int](repeating: 0, count: bucketCount)
        var sumB = [Int](repeating: 0, count: bucketCount)
        var counts = [Int](repeating: 0, count: bucketCount)

        let sampleCount = min(12, frames.count)
        var sampleIndices = [Int]()
        sampleIndices.reserveCapacity(sampleCount)
        if sampleCount == frames.count {
            sampleIndices = Array(0..<frames.count)
        } else {
            let last = frames.count - 1
            for i in 0..<sampleCount {
                let idx = Int((Double(i) * Double(last) / Double(sampleCount - 1)).rounded())
                if sampleIndices.last != idx {
                    sampleIndices.append(idx)
                }
            }
        }

        var activeBuckets = [HistogramBucket]()
        activeBuckets.reserveCapacity(2048)

        try sumR.withUnsafeMutableBufferPointer { srBuf in
            try sumG.withUnsafeMutableBufferPointer { sgBuf in
                try sumB.withUnsafeMutableBufferPointer { sbBuf in
                    try counts.withUnsafeMutableBufferPointer { cBuf in
                        let srPtr = srBuf.baseAddress!
                        let sgPtr = sgBuf.baseAddress!
                        let sbPtr = sbBuf.baseAddress!
                        let cPtr = cBuf.baseAddress!

                        for frameIdx in sampleIndices {
                            try Task.checkCancellation()
                            let frame = frames[frameIdx]
                            let pixelCount = frame.width * frame.height
                            let step = pixelCount > 300_000 ? 4 : 1
                            let (rOff, gOff, bOff) = channelOffsets(for: frame.channelOrder)

                            frame.rgba.withUnsafeBufferPointer { srcBuf in
                                let src = srcBuf.baseAddress!
                                let byteEnd = pixelCount * 4
                                let byteStep = step * 4
                                var byteIdx = 0
                                while byteIdx < byteEnd {
                                    let r = Int(src[byteIdx + rOff])
                                    let g = Int(src[byteIdx + gOff])
                                    let b = Int(src[byteIdx + bOff])
                                    let bucket = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                                    srPtr[bucket] += r
                                    sgPtr[bucket] += g
                                    sbPtr[bucket] += b
                                    cPtr[bucket] += 1
                                    byteIdx += byteStep
                                }
                            }
                        }

                        for bucket in 0..<bucketCount {
                            let c = cPtr[bucket]
                            guard c > 0 else { continue }
                            let sr = srPtr[bucket]
                            let sg = sgPtr[bucket]
                            let sb = sbPtr[bucket]
                            activeBuckets.append(HistogramBucket(
                                bucketIndex: bucket,
                                sumR: sr,
                                sumG: sg,
                                sumB: sb,
                                count: c,
                                meanR: (sr + c / 2) / c,
                                meanG: (sg + c / 2) / c,
                                meanB: (sb + c / 2) / c
                            ))
                        }
                    }
                }
            }
        }

        var paletteRGB = [UInt8](repeating: 0, count: 256 * 3)
        var lutTable = [UInt8](repeating: transparentIndex, count: bucketCount)

        if activeBuckets.isEmpty {
            return PaletteLUT(paletteRGB: paletteRGB, paletteCount: 1, table: lutTable)
        }

        // 若总颜色桶 <= 255，直接无损全部收录
        if activeBuckets.count <= maxPaletteColors {
            for (i, bucket) in activeBuckets.enumerated() {
                let base = i * 3
                paletteRGB[base] = UInt8(clamping: bucket.meanR)
                paletteRGB[base + 1] = UInt8(clamping: bucket.meanG)
                paletteRGB[base + 2] = UInt8(clamping: bucket.meanB)
                lutTable[bucket.bucketIndex] = UInt8(i)
            }
            return PaletteLUT(paletteRGB: paletteRGB, paletteCount: activeBuckets.count, table: lutTable)
        }

        // 标准 Median-Cut 分割至最多 255 个盒子
        var boxes = [makeColorBox(buckets: activeBuckets, start: 0, end: activeBuckets.count)]
        boxes.reserveCapacity(maxPaletteColors)

        while boxes.count < maxPaletteColors {
            var bestBoxIdx = -1
            var bestScore = -1.0
            for i in 0..<boxes.count {
                let score = boxes[i].splitScore
                if score > bestScore {
                    bestScore = score
                    bestBoxIdx = i
                }
            }
            guard bestBoxIdx >= 0 else { break }

            let box = boxes[bestBoxIdx]
            let channel = box.splitChannel
            activeBuckets[box.start..<box.end].sort { lhs, rhs in
                switch channel {
                case 0: return lhs.meanR < rhs.meanR
                case 1: return lhs.meanG < rhs.meanG
                default: return lhs.meanB < rhs.meanB
                }
            }

            // 空间通道中点切分：避免海量灰白背景把整个盒子的中位线拉到一端、饿死小面积 UI 强调色
            let midValue: Int
            switch channel {
            case 0: midValue = (box.minR + box.maxR) / 2
            case 1: midValue = (box.minG + box.maxG) / 2
            default: midValue = (box.minB + box.maxB) / 2
            }
            var split = box.start + (box.end - box.start) / 2
            for i in (box.start + 1)..<box.end {
                let val: Int
                switch channel {
                case 0: val = activeBuckets[i].meanR
                case 1: val = activeBuckets[i].meanG
                default: val = activeBuckets[i].meanB
                }
                if val > midValue {
                    split = i
                    break
                }
            }
            split = min(max(split, box.start + 1), box.end - 1)

            boxes[bestBoxIdx] = makeColorBox(buckets: activeBuckets, start: box.start, end: split)
            boxes.append(makeColorBox(buckets: activeBuckets, start: split, end: box.end))
        }

        let paletteCount = boxes.count
        for (colorIdx, box) in boxes.enumerated() {
            var sr = 0
            var sg = 0
            var sb = 0
            var total = 0
            for i in box.start..<box.end {
                let b = activeBuckets[i]
                sr += b.sumR
                sg += b.sumG
                sb += b.sumB
                total += b.count
                lutTable[b.bucketIndex] = UInt8(colorIdx)
            }
            let base = colorIdx * 3
            if total > 0 {
                paletteRGB[base] = UInt8(clamping: (sr + total / 2) / total)
                paletteRGB[base + 1] = UInt8(clamping: (sg + total / 2) / total)
                paletteRGB[base + 2] = UInt8(clamping: (sb + total / 2) / total)
            }
        }

        return PaletteLUT(paletteRGB: paletteRGB, paletteCount: paletteCount, table: lutTable)
    }

    private static func makeColorBox(
        buckets: [HistogramBucket],
        start: Int,
        end: Int
    ) -> ColorBox {
        var total = 0
        var minR = 255, maxR = 0
        var minG = 255, maxG = 0
        var minB = 255, maxB = 0
        for i in start..<end {
            let b = buckets[i]
            total += b.count
            if b.meanR < minR { minR = b.meanR }
            if b.meanR > maxR { maxR = b.meanR }
            if b.meanG < minG { minG = b.meanG }
            if b.meanG > maxG { maxG = b.meanG }
            if b.meanB < minB { minB = b.meanB }
            if b.meanB > maxB { maxB = b.meanB }
        }
        return ColorBox(
            start: start,
            end: end,
            totalCount: total,
            minR: minR,
            maxR: maxR,
            minG: minG,
            maxG: maxG,
            minB: minB,
            maxB: maxB
        )
    }

    private static func channelOffsets(for order: ChannelOrder) -> (Int, Int, Int) {
        switch order {
        case .bgra: return (2, 1, 0)
        case .rgba: return (0, 1, 2)
        }
    }

    // MARK: - GIF89a 封装与变长 LZW 压缩

    private static func appendGIFHeader(
        to out: inout [UInt8],
        width: Int,
        height: Int,
        paletteRGB: [UInt8]
    ) {
        // Signature + Version: "GIF89a"
        out.append(contentsOf: [0x47, 0x49, 0x46, 0x38, 0x39, 0x61])

        // Logical Screen Descriptor
        appendUInt16LE(&out, UInt16(width))
        appendUInt16LE(&out, UInt16(height))
        // Global Color Table Flag=1, Color Res=7 (8-bit), Sort=0, Size=7 (256 colors) -> 0xF7
        out.append(0xF7)
        out.append(0x00) // Background Color Index
        out.append(0x00) // Pixel Aspect Ratio

        // Global Color Table (256 * 3 = 768 bytes)
        out.append(contentsOf: paletteRGB)

        // NETSCAPE2.0 Application Extension (无限循环)
        out.append(contentsOf: [
            0x21, 0xFF, 0x0B,
            0x4E, 0x45, 0x54, 0x53, 0x43, 0x41, 0x50, 0x45, 0x32, 0x2E, 0x30, // "NETSCAPE2.0"
            0x03, 0x01, 0x00, 0x00, 0x00,
        ])
    }

    private static func appendFrameBlock(
        to out: inout [UInt8],
        left: Int,
        top: Int,
        width: Int,
        height: Int,
        delay: Double,
        hasTransparency: Bool,
        pixels: [UInt8],
        pixelCount: Int,
        lzw: inout LZWCompressor
    ) {
        // Graphic Control Extension (8 bytes)
        // disposal = 1 (Do not dispose -> 0x04), transparent flag = bit 0
        let packedGCE: UInt8 = hasTransparency ? 0x05 : 0x04
        let delayCs = centiseconds(for: delay)
        out.append(0x21)
        out.append(0xF9)
        out.append(0x04)
        out.append(packedGCE)
        appendUInt16LE(&out, delayCs)
        out.append(hasTransparency ? transparentIndex : 0x00)
        out.append(0x00)

        // Image Descriptor (10 bytes)
        out.append(0x2C)
        appendUInt16LE(&out, UInt16(left))
        appendUInt16LE(&out, UInt16(top))
        appendUInt16LE(&out, UInt16(width))
        appendUInt16LE(&out, UInt16(height))
        out.append(0x00) // No Local Color Table, non-interlaced

        // LZW Compressed Image Data
        lzw.compress(pixels: pixels, count: pixelCount, into: &out)
    }

    /// 回填帧起始处的 GCE 延迟字段（GCE 固定在每帧偏移 4..5 字节）
    private static func patchGCEDelay(_ frameBytes: inout [UInt8], delaySeconds: Double) {
        guard frameBytes.count >= 8, frameBytes[0] == 0x21, frameBytes[1] == 0xF9 else { return }
        let cs = centiseconds(for: delaySeconds)
        frameBytes[4] = UInt8(cs & 0xFF)
        frameBytes[5] = UInt8((cs >> 8) & 0xFF)
    }

    private static func centiseconds(for delay: Double) -> UInt16 {
        let clamped = delay.isFinite ? min(maxFrameDelay, max(0.02, delay)) : 0.02
        let cs = Int((clamped * 100.0).rounded())
        return UInt16(min(65535, max(2, cs)))
    }

    private static func appendUInt16LE(_ out: inout [UInt8], _ value: UInt16) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
    }

    // MARK: - 标准 GIF89a 变长 LZW 压缩器（定长开放寻址哈希表，零每像素堆分配）

    private struct LZWCompressor {
        private static let tableCapacity = 8192
        private static let tableMask = tableCapacity - 1
        private static let minCodeSize: UInt8 = 8
        private static let clearCode = 256
        private static let eoiCode = 257
        private static let maxCode = 4096

        private struct BitWriter {
            var bitBuffer: UInt32 = 0
            var bitCount: Int = 0
            var subLen: Int = 0
            let subPtr: UnsafeMutablePointer<UInt8>

            mutating func emit(_ code: Int, size: Int, to out: inout [UInt8]) {
                bitBuffer |= UInt32(code) << bitCount
                bitCount += size
                while bitCount >= 8 {
                    subPtr[subLen] = UInt8(truncatingIfNeeded: bitBuffer)
                    subLen += 1
                    bitBuffer >>= 8
                    bitCount -= 8
                    if subLen == 255 {
                        out.append(255)
                        out.append(contentsOf: UnsafeBufferPointer(start: subPtr, count: 255))
                        subLen = 0
                    }
                }
            }

            mutating func finish(to out: inout [UInt8]) {
                if bitCount > 0 {
                    subPtr[subLen] = UInt8(truncatingIfNeeded: bitBuffer)
                    subLen += 1
                }
                if subLen > 0 {
                    out.append(UInt8(subLen))
                    out.append(contentsOf: UnsafeBufferPointer(start: subPtr, count: subLen))
                    subLen = 0
                }
            }
        }

        private var keys = [Int32](repeating: 0, count: tableCapacity)
        private var codes = [UInt16](repeating: 0, count: tableCapacity)
        private var gens = [Int32](repeating: 0, count: tableCapacity)
        private var currentGen: Int32 = 1
        private var subBlock = [UInt8](repeating: 0, count: 255)

        mutating func compress(pixels: [UInt8], count: Int, into out: inout [UInt8]) {
            out.append(Self.minCodeSize)

            guard count > 0 else {
                out.append(0x00)
                return
            }

            let tableMask = Self.tableMask
            let tableCapacity = Self.tableCapacity
            let clearCode = Self.clearCode
            let eoiCode = Self.eoiCode
            let maxCode = Self.maxCode

            var gen = currentGen
            keys.withUnsafeMutableBufferPointer { keysBuf in
                codes.withUnsafeMutableBufferPointer { codesBuf in
                    gens.withUnsafeMutableBufferPointer { gensBuf in
                        subBlock.withUnsafeMutableBufferPointer { subBuf in
                            pixels.withUnsafeBufferPointer { pxBuf in
                                let keysPtr = keysBuf.baseAddress!
                                let codesPtr = codesBuf.baseAddress!
                                let gensPtr = gensBuf.baseAddress!
                                let pxPtr = pxBuf.baseAddress!

                                if gen == Int32.max - 1 {
                                    _ = memset(gensPtr, 0, tableCapacity * MemoryLayout<Int32>.stride)
                                    gen = 1
                                } else {
                                    gen &+= 1
                                }

                                var writer = BitWriter(subPtr: subBuf.baseAddress!)
                                var codeSize = 9
                                var codeLimit = 512
                                var nextCode = eoiCode + 1 // 258

                                writer.emit(clearCode, size: codeSize, to: &out)

                                var prefix = Int(pxPtr[0])

                                for i in 1..<count {
                                    let k = Int(pxPtr[i])
                                    let key = Int32((prefix << 8) | k)
                                    var slot = ((prefix << 4) ^ k ^ (prefix >> 5)) & tableMask

                                    var found = false
                                    while gensPtr[slot] == gen {
                                        if keysPtr[slot] == key {
                                            prefix = Int(codesPtr[slot])
                                            found = true
                                            break
                                        }
                                        slot = (slot + 1) & tableMask
                                    }

                                    if !found {
                                        if nextCode > codeLimit && codeSize < 12 {
                                            codeSize += 1
                                            codeLimit <<= 1
                                        }
                                        writer.emit(prefix, size: codeSize, to: &out)

                                        if nextCode < maxCode {
                                            gensPtr[slot] = gen
                                            keysPtr[slot] = key
                                            codesPtr[slot] = UInt16(nextCode)
                                            nextCode += 1
                                        } else {
                                            writer.emit(clearCode, size: codeSize, to: &out)
                                            if gen == Int32.max - 1 {
                                                _ = memset(gensPtr, 0, tableCapacity * MemoryLayout<Int32>.stride)
                                                gen = 1
                                            } else {
                                                gen &+= 1
                                            }
                                            codeSize = 9
                                            codeLimit = 512
                                            nextCode = eoiCode + 1
                                        }
                                        prefix = k
                                    }
                                }

                                if nextCode > codeLimit && codeSize < 12 {
                                    codeSize += 1
                                    codeLimit <<= 1
                                }
                                writer.emit(prefix, size: codeSize, to: &out)
                                // 解码器读取完最后一个 prefix 后会再追加一条字典项，提前同步 EOI 码位宽
                                if nextCode < maxCode {
                                    nextCode += 1
                                    if nextCode > codeLimit && codeSize < 12 {
                                        codeSize += 1
                                    }
                                }

                                writer.emit(eoiCode, size: codeSize, to: &out)
                                writer.finish(to: &out)
                            }
                        }
                    }
                }
            }

            currentGen = gen
            out.append(0x00) // Image Data Block Terminator
        }
    }
}
