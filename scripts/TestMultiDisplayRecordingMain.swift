import CoreGraphics
import Foundation

@main
struct TestMultiDisplayRecordingMain {
    enum TestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case .failed(let msg): return msg
            }
        }
    }

    @MainActor
    private final class DummyRecorder: ScreenRecording {
        var isRecording: Bool = false
        var isPaused: Bool = false
        func start(
            request: ScreenRecordingRequest,
            onEvent: @escaping @MainActor (ScreenRecordingEvent) -> Void
        ) async throws {}
        func pause() async {}
        func resume() async {}
        func stop() async throws -> RecordingResult {
            RecordingResult(
                format: .mp4,
                fileURL: URL(fileURLWithPath: "/tmp/dummy.mp4"),
                pixelWidth: 1920,
                pixelHeight: 1080,
                duration: 1.0,
                fileSizeBytes: 1024,
                thumbnail: nil
            )
        }
        func cancel() async {}
    }

    static func main() async {
        do {
            try await runAll()
            print("[TestMultiDisplayRecording] ALL 12 SCENARIOS PASS ✅")
        } catch {
            print("[TestMultiDisplayRecording] FAILED ❌: \(error)")
            exit(1)
        }
    }

    static func runAll() async throws {
        try test1Retina16x10Plus4KHorizontalThreeQualities()
        try test2Dual4KHorizontalThreeQualities()
        try test3Heterogeneous4K2xPlus1080p1xNoUpscale()
        try test4LandscapePlusPortraitMixed()
        try test5VerticalStackAppKitYUpTopMapsToCanvasZero()
        try test6SwappedOrderAndArrangementOverride()
        try test7MapGlobalPointToNormalizedCanvasHorizontalAndVertical()
        try test8DefaultPairSelection()
        try test9InvalidInputsReturnNil()
        try test10RecordingOptionsBackwardCompatibleDecodingAndEffectiveFPS()
        try test11CompositeCanvasBitRateReasonableness()
        try await test12PortsBackwardCompatibilityAndHelpers()
    }

    // MARK: - Helpers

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

    private static func assertClose(
        _ actual: Double,
        _ expected: Double,
        tolerance: Double,
        _ msg: String,
        file: String = #file,
        line: Int = #line
    ) throws {
        if abs(actual - expected) > tolerance {
            throw TestError.failed("\(msg): expected \(expected) ± \(tolerance), got \(actual) (\(file):\(line))")
        }
    }

    private static func assertLayoutInvariants(
        _ layout: MultiDisplayRecordingLayout,
        quality: RecordingQuality,
        file: String = #file,
        line: Int = #line
    ) throws {
        try assertEqual(layout.slots.count, 2, "layout must have 2 slots", file: file, line: line)
        try assertTrue(layout.canvasPixelWidth % 2 == 0, "canvasPixelWidth must be even", file: file, line: line)
        try assertTrue(layout.canvasPixelHeight % 2 == 0, "canvasPixelHeight must be even", file: file, line: line)
        try assertTrue(layout.separatorPixels % 2 == 0 && layout.separatorPixels >= 0, "separatorPixels must be even & >= 0", file: file, line: line)

        let cap = quality.dualDisplayMaxLongEdge
        try assertTrue(max(layout.canvasPixelWidth, layout.canvasPixelHeight) <= cap, "long edge \(max(layout.canvasPixelWidth, layout.canvasPixelHeight)) must be <= \(cap)", file: file, line: line)

        for slot in layout.slots {
            try assertTrue(slot.capturePixelWidth >= 16 && slot.capturePixelWidth % 2 == 0, "slot width must be even >= 16", file: file, line: line)
            try assertTrue(slot.capturePixelHeight >= 16 && slot.capturePixelHeight % 2 == 0, "slot height must be even >= 16", file: file, line: line)
            try assertEqual(Int(slot.destinationPixelRect.width), slot.capturePixelWidth, "dest rect width matches capturePixelWidth", file: file, line: line)
            try assertEqual(Int(slot.destinationPixelRect.height), slot.capturePixelHeight, "dest rect height matches capturePixelHeight", file: file, line: line)
        }
    }

    private static func assertAspectRatioErrorUnderOnePercent(
        slot: MultiDisplaySlotLayout,
        descriptor: DisplayRecordingDescriptor,
        file: String = #file,
        line: Int = #line
    ) throws {
        let native = descriptor.nativePixelSize
        let nativeAspect = Double(native.width) / Double(native.height)
        let slotAspect = Double(slot.capturePixelWidth) / Double(slot.capturePixelHeight)
        let relErr = abs(slotAspect - nativeAspect) / nativeAspect
        try assertTrue(relErr < 0.01, "aspect ratio relative error \(relErr) must be < 1%", file: file, line: line)
    }

    // MARK: - Scenarios

    static func test1Retina16x10Plus4KHorizontalThreeQualities() throws {
        let mbp16 = DisplayRecordingDescriptor(
            displayID: 1,
            displayName: "Built-in Retina Display",
            frameGlobal: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            backingScale: 2,
            isMain: true,
            preferDisplayP3: true
        )
        let external4K = DisplayRecordingDescriptor(
            displayID: 2,
            displayName: "Studio 4K",
            frameGlobal: CGRect(x: 1728, y: 0, width: 1920, height: 1080),
            backingScale: 2,
            isMain: false,
            preferDisplayP3: false
        )

        for quality in [RecordingQuality.high, .standard, .compact] {
            guard let layout = MultiDisplayRecordingLayout.plan(
                displays: [external4K, mbp16],
                quality: quality
            ) else {
                throw TestError.failed("plan returned nil for quality \(quality)")
            }
            try assertEqual(layout.arrangement, .horizontal, "must infer horizontal")
            try assertLayoutInvariants(layout, quality: quality)
            try assertEqual(layout.displayIDs, [1, 2], "left display first")
            try assertEqual(layout.primaryDisplayID, 1, "primaryDisplayID must be left slot")
            try assertTrue(layout.preferDisplayP3, "preferDisplayP3 true if any slot prefers P3")
            try assertEqual(layout.slots[0].destinationPixelRect.origin, .zero, "slot 0 at origin")
            try assertEqual(
                layout.slots[1].destinationPixelRect.minX,
                CGFloat(layout.slots[0].capturePixelWidth + layout.separatorPixels),
                "slot 1 x offset includes separator"
            )
            try assertEqual(
                layout.canvasPixelWidth,
                layout.slots[0].capturePixelWidth + layout.separatorPixels + layout.slots[1].capturePixelWidth,
                "canvas width equals sum + sep"
            )
            try assertEqual(layout.slots[0].capturePixelHeight, layout.slots[1].capturePixelHeight, "horizontal slots share equal height")
            try assertAspectRatioErrorUnderOnePercent(slot: layout.slots[0], descriptor: mbp16)
            try assertAspectRatioErrorUnderOnePercent(slot: layout.slots[1], descriptor: external4K)
        }
    }

    static func test2Dual4KHorizontalThreeQualities() throws {
        let d1 = DisplayRecordingDescriptor(
            displayID: 10,
            displayName: "4K Left",
            frameGlobal: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            backingScale: 2,
            isMain: false
        )
        let d2 = DisplayRecordingDescriptor(
            displayID: 20,
            displayName: "4K Right",
            frameGlobal: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            backingScale: 2,
            isMain: true
        )

        let expectedCaps: [(RecordingQuality, Int)] = [
            (.high, 3840),
            (.standard, 2560),
            (.compact, 1920)
        ]

        for (quality, cap) in expectedCaps {
            guard let layout = MultiDisplayRecordingLayout.plan(displays: [d1, d2], quality: quality) else {
                throw TestError.failed("dual 4K plan returned nil")
            }
            try assertLayoutInvariants(layout, quality: quality)
            try assertTrue(layout.canvasPixelWidth <= cap, "dual 4K width <= \(cap)")
            try assertTrue(layout.canvasPixelWidth >= cap - 8, "dual 4K width near cap \(cap), got \(layout.canvasPixelWidth)")
            try assertEqual(layout.slots[0].capturePixelWidth, layout.slots[1].capturePixelWidth, "symmetric dual 4K widths")
            try assertAspectRatioErrorUnderOnePercent(slot: layout.slots[0], descriptor: d1)
            try assertAspectRatioErrorUnderOnePercent(slot: layout.slots[1], descriptor: d2)
        }
    }

    static func test3Heterogeneous4K2xPlus1080p1xNoUpscale() throws {
        let fourK = DisplayRecordingDescriptor(
            displayID: 101,
            displayName: "4K 2x",
            frameGlobal: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            backingScale: 2,
            isMain: true
        )
        let fhd = DisplayRecordingDescriptor(
            displayID: 102,
            displayName: "1080p 1x",
            frameGlobal: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            backingScale: 1,
            isMain: false
        )

        for quality in [RecordingQuality.high, .standard, .compact] {
            guard let layout = MultiDisplayRecordingLayout.plan(displays: [fourK, fhd], quality: quality) else {
                throw TestError.failed("heterogeneous plan returned nil")
            }
            try assertLayoutInvariants(layout, quality: quality)
            let slot4K = layout.slot(forDisplayID: 101)!
            let slotFHD = layout.slot(forDisplayID: 102)!
            try assertTrue(slot4K.capturePixelWidth <= Int(fourK.nativePixelSize.width), "4K width must not upscale")
            try assertTrue(slot4K.capturePixelHeight <= Int(fourK.nativePixelSize.height), "4K height must not upscale")
            try assertTrue(slotFHD.capturePixelWidth <= Int(fhd.nativePixelSize.width), "1080p width must not upscale beyond 1920")
            try assertTrue(slotFHD.capturePixelHeight <= Int(fhd.nativePixelSize.height), "1080p height must not upscale beyond 1080")
            try assertAspectRatioErrorUnderOnePercent(slot: slot4K, descriptor: fourK)
            try assertAspectRatioErrorUnderOnePercent(slot: slotFHD, descriptor: fhd)
        }
    }

    static func test4LandscapePlusPortraitMixed() throws {
        let landscape = DisplayRecordingDescriptor(
            displayID: 201,
            displayName: "Landscape",
            frameGlobal: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            backingScale: 1,
            isMain: true
        )
        let portrait = DisplayRecordingDescriptor(
            displayID: 202,
            displayName: "Portrait",
            frameGlobal: CGRect(x: 2560, y: -240, width: 1080, height: 1920),
            backingScale: 1,
            isMain: false
        )

        guard let hLayout = MultiDisplayRecordingLayout.plan(displays: [landscape, portrait], quality: .high) else {
            throw TestError.failed("landscape+portrait horizontal plan nil")
        }
        try assertEqual(hLayout.arrangement, .horizontal, "side-by-side infers horizontal")
        try assertLayoutInvariants(hLayout, quality: .high)
        try assertAspectRatioErrorUnderOnePercent(slot: hLayout.slots[0], descriptor: landscape)
        try assertAspectRatioErrorUnderOnePercent(slot: hLayout.slots[1], descriptor: portrait)

        guard let vLayout = MultiDisplayRecordingLayout.plan(
            displays: [landscape, portrait],
            quality: .standard,
            arrangementOverride: .vertical
        ) else {
            throw TestError.failed("landscape+portrait vertical plan nil")
        }
        try assertEqual(vLayout.arrangement, .vertical, "override must force vertical")
        try assertEqual(vLayout.displayIDs, [202, 201], "portrait has higher maxY (1680 > 1440) so comes first vertically")
        try assertLayoutInvariants(vLayout, quality: .standard)
        try assertEqual(vLayout.slots[0].capturePixelWidth, vLayout.slots[1].capturePixelWidth, "vertical slots share equal width")
        try assertAspectRatioErrorUnderOnePercent(slot: vLayout.slot(forDisplayID: 201)!, descriptor: landscape)
        try assertAspectRatioErrorUnderOnePercent(slot: vLayout.slot(forDisplayID: 202)!, descriptor: portrait)
    }

    static func test5VerticalStackAppKitYUpTopMapsToCanvasZero() throws {
        let bottom = DisplayRecordingDescriptor(
            displayID: 1,
            displayName: "Bottom Main",
            frameGlobal: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            backingScale: 2,
            isMain: true
        )
        let top = DisplayRecordingDescriptor(
            displayID: 2,
            displayName: "Top External",
            frameGlobal: CGRect(x: 0, y: 1080, width: 1920, height: 1080),
            backingScale: 2,
            isMain: false
        )

        guard let layout = MultiDisplayRecordingLayout.plan(displays: [bottom, top], quality: .high) else {
            throw TestError.failed("vertical plan returned nil")
        }
        try assertEqual(layout.arrangement, .vertical, "stacked displays infer vertical")
        try assertLayoutInvariants(layout, quality: .high)
        try assertEqual(layout.slots[0].displayID, 2, "AppKit higher Y-up display must be slot 0 (canvas y=0)")
        try assertEqual(layout.slots[1].displayID, 1, "AppKit lower Y-up display must be slot 1")
        try assertEqual(layout.slots[0].destinationPixelRect.minY, 0, "top display starts at y=0 in canvas Y-down")
        try assertEqual(
            layout.slots[1].destinationPixelRect.minY,
            CGFloat(layout.slots[0].capturePixelHeight + layout.separatorPixels),
            "bottom display starts after slot0 + sep"
        )
    }

    static func test6SwappedOrderAndArrangementOverride() throws {
        let left = DisplayRecordingDescriptor(
            displayID: 11,
            displayName: "Left",
            frameGlobal: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScale: 2,
            isMain: true
        )
        let right = DisplayRecordingDescriptor(
            displayID: 12,
            displayName: "Right",
            frameGlobal: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            backingScale: 1,
            isMain: false
        )

        guard let swapped = MultiDisplayRecordingLayout.plan(
            displays: [left, right],
            quality: .standard,
            arrangementOverride: .horizontal,
            swappedOrder: true,
            separatorPixels: 5
        ) else {
            throw TestError.failed("swapped horizontal plan returned nil")
        }
        try assertEqual(swapped.displayIDs, [12, 11], "swappedOrder reverses slot order")
        try assertEqual(swapped.separatorPixels, 4, "odd separatorPixels aligns even down")
        try assertLayoutInvariants(swapped, quality: .standard)

        guard let forcedVertical = MultiDisplayRecordingLayout.plan(
            displays: [left, right],
            quality: .compact,
            arrangementOverride: .vertical,
            swappedOrder: true,
            separatorPixels: -3
        ) else {
            throw TestError.failed("forced vertical plan returned nil")
        }
        try assertEqual(forcedVertical.arrangement, .vertical, "arrangementOverride respected")
        try assertEqual(forcedVertical.separatorPixels, 0, "negative separator clamps to 0")
        try assertLayoutInvariants(forcedVertical, quality: .compact)
    }

    static func test7MapGlobalPointToNormalizedCanvasHorizontalAndVertical() throws {
        let left = DisplayRecordingDescriptor(
            displayID: 1,
            displayName: "Left",
            frameGlobal: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            backingScale: 1,
            isMain: true
        )
        let right = DisplayRecordingDescriptor(
            displayID: 2,
            displayName: "Right",
            frameGlobal: CGRect(x: 1000, y: 0, width: 1000, height: 1000),
            backingScale: 1,
            isMain: false
        )

        guard let hLayout = MultiDisplayRecordingLayout.plan(
            displays: [left, right],
            quality: .high,
            separatorPixels: 4
        ) else {
            throw TestError.failed("horizontal mapping layout nil")
        }
        let cw = Double(hLayout.canvasPixelWidth)
        let slot0W = Double(hLayout.slots[0].capturePixelWidth)
        let slot1MinX = Double(hLayout.slots[1].destinationPixelRect.minX)
        let slot1W = Double(hLayout.slots[1].capturePixelWidth)

        // Left top-left (AppKit Y-up: y = maxY) -> (0, 0)
        let pTL = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 0, y: 1000))!
        try assertClose(pTL.x, 0.0, tolerance: 1e-6, "H top-left x")
        try assertClose(pTL.y, 0.0, tolerance: 1e-6, "H top-left y")

        // Left bottom-left (y = minY) -> (0, 1)
        let pBL = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 0, y: 0))!
        try assertClose(pBL.x, 0.0, tolerance: 1e-6, "H bottom-left x")
        try assertClose(pBL.y, 1.0, tolerance: 1e-6, "H bottom-left y")

        // Left center -> (slot0W * 0.5 / cw, 0.5)
        let pLC = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 500, y: 500))!
        try assertClose(pLC.x, (slot0W * 0.5) / cw, tolerance: 1e-6, "H left center x")
        try assertClose(pLC.y, 0.5, tolerance: 1e-6, "H left center y")

        // Right center -> ((slot1MinX + slot1W * 0.5) / cw, 0.5)
        let pRC = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 1500, y: 500))!
        try assertClose(pRC.x, (slot1MinX + slot1W * 0.5) / cw, tolerance: 1e-6, "H right center x")
        try assertClose(pRC.y, 0.5, tolerance: 1e-6, "H right center y")

        // Right top-right (maxX, maxY) -> (1, 0)
        let pTR = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 2000, y: 1000))!
        try assertClose(pTR.x, 1.0, tolerance: 1e-6, "H top-right x")
        try assertClose(pTR.y, 0.0, tolerance: 1e-6, "H top-right y")

        // Right bottom-right (maxX, minY) -> (1, 1)
        let pBR = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 2000, y: 0))!
        try assertClose(pBR.x, 1.0, tolerance: 1e-6, "H bottom-right x")
        try assertClose(pBR.y, 1.0, tolerance: 1e-6, "H bottom-right y")

        // Seam point (x = 1000, y = 250): right slot contains (1000, 250) in half-open CGRect.contains
        let pSeam = hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 1000, y: 250))!
        try assertClose(pSeam.x, slot1MinX / cw, tolerance: 1e-6, "H seam x")
        try assertClose(pSeam.y, 0.75, tolerance: 1e-6, "H seam y")

        // Outside points -> nil
        try assertTrue(hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: -1, y: 500)) == nil, "outside left nil")
        try assertTrue(hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 2001, y: 500)) == nil, "outside right nil")
        try assertTrue(hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 500, y: -1)) == nil, "outside bottom nil")
        try assertTrue(hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 500, y: 1001)) == nil, "outside top nil")
        try assertTrue(hLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: CGFloat.nan, y: 500)) == nil, "nan point nil")

        // Vertical layout mapping
        let top = DisplayRecordingDescriptor(
            displayID: 3,
            displayName: "Top",
            frameGlobal: CGRect(x: 0, y: 1000, width: 1000, height: 1000),
            backingScale: 1
        )
        let bottom = DisplayRecordingDescriptor(
            displayID: 4,
            displayName: "Bottom",
            frameGlobal: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            backingScale: 1
        )
        guard let vLayout = MultiDisplayRecordingLayout.plan(
            displays: [top, bottom],
            quality: .high,
            separatorPixels: 4
        ) else {
            throw TestError.failed("vertical mapping layout nil")
        }
        let ch = Double(vLayout.canvasPixelHeight)
        let slot0H = Double(vLayout.slots[0].capturePixelHeight)
        let slot1MinY = Double(vLayout.slots[1].destinationPixelRect.minY)
        let slot1H = Double(vLayout.slots[1].capturePixelHeight)

        let vTL = vLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 0, y: 2000))!
        try assertClose(vTL.x, 0.0, tolerance: 1e-6, "V top-left x")
        try assertClose(vTL.y, 0.0, tolerance: 1e-6, "V top-left y")

        let vTopCenter = vLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 500, y: 1500))!
        try assertClose(vTopCenter.x, 0.5, tolerance: 1e-6, "V top center x")
        try assertClose(vTopCenter.y, (slot0H * 0.5) / ch, tolerance: 1e-6, "V top center y")

        let vBotCenter = vLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 500, y: 500))!
        try assertClose(vBotCenter.x, 0.5, tolerance: 1e-6, "V bottom center x")
        try assertClose(vBotCenter.y, (slot1MinY + slot1H * 0.5) / ch, tolerance: 1e-6, "V bottom center y")

        let vBR = vLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 1000, y: 0))!
        try assertClose(vBR.x, 1.0, tolerance: 1e-6, "V bottom-right x")
        try assertClose(vBR.y, 1.0, tolerance: 1e-6, "V bottom-right y")

        try assertTrue(vLayout.mapGlobalPointToNormalizedCanvas(CGPoint(x: 500, y: 2001)) == nil, "V outside top nil")
    }

    static func test8DefaultPairSelection() throws {
        let main = DisplayRecordingDescriptor(
            displayID: 1,
            displayName: "Main",
            frameGlobal: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScale: 2,
            isMain: true
        )
        let near = DisplayRecordingDescriptor(
            displayID: 2,
            displayName: "Near",
            frameGlobal: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            backingScale: 2
        )
        let far = DisplayRecordingDescriptor(
            displayID: 3,
            displayName: "Far",
            frameGlobal: CGRect(x: 3360, y: 0, width: 2560, height: 1440),
            backingScale: 2
        )

        // Single display -> empty
        try assertEqual(MultiDisplayRecordingLayout.defaultPairSelection(from: [main], preferredPrimaryDisplayID: nil), [], "single display empty")
        // Duplicate IDs -> empty
        try assertEqual(MultiDisplayRecordingLayout.defaultPairSelection(from: [main, main], preferredPrimaryDisplayID: nil), [], "duplicate IDs empty")

        // 2 displays
        try assertEqual(
            MultiDisplayRecordingLayout.defaultPairSelection(from: [near, main], preferredPrimaryDisplayID: nil),
            [1, 2],
            "2 displays prefer isMain when preferredPrimaryDisplayID is nil"
        )
        try assertEqual(
            MultiDisplayRecordingLayout.defaultPairSelection(from: [near, main], preferredPrimaryDisplayID: 2),
            [2, 1],
            "2 displays honor preferredPrimaryDisplayID"
        )

        // 3 displays -> nearest neighbor
        try assertEqual(
            MultiDisplayRecordingLayout.defaultPairSelection(from: [far, near, main], preferredPrimaryDisplayID: nil),
            [1, 2],
            "3 displays pick nearest neighbor to main"
        )
        try assertEqual(
            MultiDisplayRecordingLayout.defaultPairSelection(from: [main, near, far], preferredPrimaryDisplayID: 3),
            [3, 2],
            "3 displays with preferred=3 pick nearest neighbor 2"
        )

        // Equal distance tie -> larger logical area wins
        let center = DisplayRecordingDescriptor(
            displayID: 10,
            displayName: "Center",
            frameGlobal: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            backingScale: 1,
            isMain: true
        )
        let leftSmall = DisplayRecordingDescriptor(
            displayID: 20,
            displayName: "LeftSmall",
            frameGlobal: CGRect(x: -1500, y: 0, width: 1000, height: 1000), // midX = -1000, dist = 1500
            backingScale: 1
        )
        let rightLarge = DisplayRecordingDescriptor(
            displayID: 30,
            displayName: "RightLarge",
            frameGlobal: CGRect(x: 1000, y: -500, width: 2000, height: 2000), // midX = 2000, midY = 500, dist = 1500
            backingScale: 1
        )
        try assertEqual(
            MultiDisplayRecordingLayout.defaultPairSelection(from: [center, leftSmall, rightLarge], preferredPrimaryDisplayID: nil),
            [10, 30],
            "distance tie prefers larger logical area"
        )

        // Equal distance + equal area -> lower displayID wins
        let rightSameArea = DisplayRecordingDescriptor(
            displayID: 25,
            displayName: "RightSame",
            frameGlobal: CGRect(x: 1500, y: 0, width: 1000, height: 1000), // midX = 2000, dist = 1500
            backingScale: 1
        )
        let leftSameArea = DisplayRecordingDescriptor(
            displayID: 15,
            displayName: "LeftSame",
            frameGlobal: CGRect(x: -1500, y: 0, width: 1000, height: 1000), // midX = -1000, dist = 1500
            backingScale: 1
        )
        try assertEqual(
            MultiDisplayRecordingLayout.defaultPairSelection(from: [center, rightSameArea, leftSameArea], preferredPrimaryDisplayID: nil),
            [10, 15],
            "distance and area tie prefers lower displayID"
        )
    }

    static func test9InvalidInputsReturnNil() throws {
        let valid1 = DisplayRecordingDescriptor(
            displayID: 1,
            displayName: "Valid 1",
            frameGlobal: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            backingScale: 2
        )
        let valid2 = DisplayRecordingDescriptor(
            displayID: 2,
            displayName: "Valid 2",
            frameGlobal: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            backingScale: 2
        )
        let valid3 = DisplayRecordingDescriptor(
            displayID: 3,
            displayName: "Valid 3",
            frameGlobal: CGRect(x: 3840, y: 0, width: 1920, height: 1080),
            backingScale: 2
        )

        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [], quality: .standard) == nil, "0 displays -> nil")
        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [valid1], quality: .standard) == nil, "1 display -> nil")
        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [valid1, valid2, valid3], quality: .standard) == nil, "3 displays -> nil")
        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [valid1, valid1], quality: .standard) == nil, "duplicate displayID -> nil")

        let zeroWidth = DisplayRecordingDescriptor(
            displayID: 4,
            displayName: "ZeroW",
            frameGlobal: CGRect(x: 0, y: 0, width: 0, height: 1080),
            backingScale: 2
        )
        let zeroHeight = DisplayRecordingDescriptor(
            displayID: 5,
            displayName: "ZeroH",
            frameGlobal: CGRect(x: 0, y: 0, width: 1920, height: 0),
            backingScale: 2
        )
        let nanScale = DisplayRecordingDescriptor(
            displayID: 6,
            displayName: "NaNScale",
            frameGlobal: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            backingScale: .nan
        )

        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [valid1, zeroWidth], quality: .standard) == nil, "0 width -> nil")
        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [valid1, zeroHeight], quality: .standard) == nil, "0 height -> nil")
        try assertTrue(MultiDisplayRecordingLayout.plan(displays: [valid1, nanScale], quality: .standard) == nil, "NaN scale -> nil")
    }

    static func test10RecordingOptionsBackwardCompatibleDecodingAndEffectiveFPS() throws {
        // Legacy JSON missing dualDisplayMP4FPS (and newer fields)
        let legacyJSON = """
        {
            "format": "mp4",
            "mp4FPS": 60,
            "captureSystemAudio": true,
            "captureMicrophone": false,
            "showCursor": true,
            "gifFPS": 15,
            "gifScale1x": true
        }
        """
        let decoded = try JSONDecoder().decode(RecordingOptions.self, from: Data(legacyJSON.utf8))
        try assertEqual(decoded.mp4FPS, 60, "legacy mp4FPS preserved")
        try assertEqual(decoded.dualDisplayMP4FPS, 30, "missing dualDisplayMP4FPS defaults to 30")
        try assertEqual(decoded.effectiveFPS(isDualDisplay: false), 60, "single display effectiveFPS is 60")
        try assertEqual(decoded.effectiveFPS(isDualDisplay: true), 30, "dual display effectiveFPS is 30")

        // Round-trip independence between mp4FPS and dualDisplayMP4FPS
        let custom = RecordingOptions(mp4FPS: 30, dualDisplayMP4FPS: 60)
        let encoded = try JSONEncoder().encode(custom)
        let roundTripped = try JSONDecoder().decode(RecordingOptions.self, from: encoded)
        try assertEqual(roundTripped.mp4FPS, 30, "round-trip mp4FPS")
        try assertEqual(roundTripped.dualDisplayMP4FPS, 60, "round-trip dualDisplayMP4FPS")
        try assertEqual(roundTripped.effectiveFPS(isDualDisplay: false), 30, "single effectiveFPS=30")
        try assertEqual(roundTripped.effectiveFPS(isDualDisplay: true), 60, "dual effectiveFPS=60")

        // Fallback for invalid FPS values
        let invalidDual = RecordingOptions(format: .gif, mp4FPS: 45, gifFPS: 18, dualDisplayMP4FPS: 120)
        try assertEqual(invalidDual.effectiveFPS(isDualDisplay: false), 18, "GIF single effectiveFPS uses gifFPS")
        try assertEqual(invalidDual.effectiveFPS(isDualDisplay: true), 30, "invalid dualDisplayMP4FPS falls back to 30")
    }

    static func test11CompositeCanvasBitRateReasonableness() throws {
        let mbp = DisplayRecordingDescriptor(
            displayID: 1,
            displayName: "MBP",
            frameGlobal: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            backingScale: 2,
            isMain: true
        )
        let external4K = DisplayRecordingDescriptor(
            displayID: 2,
            displayName: "4K",
            frameGlobal: CGRect(x: 1728, y: 0, width: 1920, height: 1080),
            backingScale: 2
        )

        let options30 = RecordingOptions(dualDisplayMP4FPS: 30)
        let fps = options30.effectiveFPS(isDualDisplay: true)
        try assertEqual(fps, 30, "dual FPS should be 30")

        let highLayout = MultiDisplayRecordingLayout.plan(displays: [mbp, external4K], quality: .high)!
        let stdLayout = MultiDisplayRecordingLayout.plan(displays: [mbp, external4K], quality: .standard)!
        let cmpLayout = MultiDisplayRecordingLayout.plan(displays: [mbp, external4K], quality: .compact)!

        let highRate = RecordingGeometry.targetMP4BitRate(
            width: highLayout.canvasPixelWidth,
            height: highLayout.canvasPixelHeight,
            fps: fps,
            quality: .high
        )
        let stdRate = RecordingGeometry.targetMP4BitRate(
            width: stdLayout.canvasPixelWidth,
            height: stdLayout.canvasPixelHeight,
            fps: fps,
            quality: .standard
        )
        let cmpRate = RecordingGeometry.targetMP4BitRate(
            width: cmpLayout.canvasPixelWidth,
            height: cmpLayout.canvasPixelHeight,
            fps: fps,
            quality: .compact
        )

        try assertTrue(highRate >= 4_000_000 && highRate <= 24_000_000, "high bitrate in [4M, 24M]: \(highRate)")
        try assertTrue(stdRate >= 2_000_000 && stdRate <= 12_000_000, "standard bitrate in [2M, 12M]: \(stdRate)")
        try assertTrue(cmpRate >= 1_000_000 && cmpRate <= 5_000_000, "compact bitrate in [1M, 5M]: \(cmpRate)")
        try assertTrue(highRate > stdRate && stdRate > cmpRate, "bitrate strictly decreases from high -> standard -> compact")
    }

    @MainActor
    static func test12PortsBackwardCompatibilityAndHelpers() async throws {
        let options = RecordingOptions()
        let url = URL(fileURLWithPath: "/tmp/test.mp4")

        // Single-display request keeps old initializer compatibility
        let singleReq = ScreenRecordingRequest(
            regionGlobal: CGRect(x: 0, y: 0, width: 1280, height: 720),
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScale: 2,
            preferDisplayP3: false,
            options: options,
            outputURL: url
        )
        try assertTrue(!singleReq.isMultiDisplay, "single request isMultiDisplay == false")
        try assertTrue(singleReq.multiDisplayLayout == nil, "single request multiDisplayLayout == nil")
        try assertTrue(singleReq.includedOverlayWindowIDsByDisplay.isEmpty, "single request overlay dict empty")

        // Multi-display request
        let d1 = DisplayRecordingDescriptor(displayID: 1, displayName: "A", frameGlobal: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScale: 2)
        let d2 = DisplayRecordingDescriptor(displayID: 2, displayName: "B", frameGlobal: CGRect(x: 1440, y: 0, width: 1920, height: 1080), backingScale: 1)
        let layout = MultiDisplayRecordingLayout.plan(displays: [d1, d2], quality: .standard)!
        try assertTrue(layout.slot(forDisplayID: 999) == nil, "missing slot returns nil")
        try assertEqual(layout.slot(forDisplayID: 2)?.displayName, "B", "slot lookup finds B")
        try assertTrue(!layout.preferDisplayP3, "preferDisplayP3 false when both slots false")

        let multiReq = ScreenRecordingRequest(
            regionGlobal: CGRect(x: 0, y: 0, width: 1440, height: 900),
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScale: 2,
            preferDisplayP3: false,
            options: options,
            outputURL: url,
            multiDisplayLayout: layout,
            includedOverlayWindowIDsByDisplay: [1: [1001], 2: [2002]]
        )
        try assertTrue(multiReq.isMultiDisplay, "multiReq isMultiDisplay == true")
        try assertEqual(multiReq.includedOverlayWindowIDsByDisplay[2], [2002], "overlay IDs per display preserved")

        // ScreenRecordingEvent.interruptedAndSaved
        let result = RecordingResult(
            format: .mp4,
            fileURL: url,
            pixelWidth: layout.canvasPixelWidth,
            pixelHeight: layout.canvasPixelHeight,
            duration: 3.5,
            fileSizeBytes: 512_000,
            thumbnail: nil
        )
        let event = ScreenRecordingEvent.interruptedAndSaved(result, reason: "外接显示器已断开")
        if case let .interruptedAndSaved(saved, reason) = event {
            try assertEqual(saved.pixelWidth, layout.canvasPixelWidth, "interrupted result width")
            try assertEqual(reason, "外接显示器已断开", "interrupted reason")
        } else {
            throw TestError.failed("expected interruptedAndSaved")
        }

        // Protocol extension default implementation compiles and runs
        let dummy: any ScreenRecording = DummyRecorder()
        await dummy.handleDisplayDisconnected(2, reason: "disconnected")
    }
}
