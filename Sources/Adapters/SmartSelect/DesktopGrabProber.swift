import AppKit
import ApplicationServices
import CoreGraphics

/// Desktop Grab 语义上下文抓取器（纯适配器层，运行在 `AXElementProber` 专用串行队列上）
///
/// ## 性能与隐私红线
/// 1. 绝不触碰 120Hz 悬停热路径 `AXElementProber.probe(atGlobalPoint:...)`。
/// 2. 全程在 `AXElementProber.queue` 上异步执行，主线程零 AX IPC。
/// 3. 硬预算：墙钟上限 `120ms`、最多访问 `64` 个去重 AX 节点、单元素超时 `0.08s`。
/// 4. 严格隐私保护：永不读取任何元素的 value 属性（无论普通输入还是密码框）；
///    日志只输出计数、布尔值、耗时与应用名，绝不记录原始 URL 或控件标签。
enum DesktopGrabProber {
    private struct ElementKey: Hashable {
        let element: AXUIElement

        static func == (lhs: ElementKey, rhs: ElementKey) -> Bool {
            CFEqual(lhs.element, rhs.element)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(CFHash(element))
        }
    }

    private struct EnclosingContainer {
        let element: AXUIElement
        let area: CGFloat
    }

    private static let wallClockBudget: Duration = .milliseconds(120)
    private static let bfsReserveBudget: Duration = .milliseconds(25)
    private static let maxVisitedNodes = 64
    private static let maxParentDepth = 18
    private static let maxBFSDepth = 4
    private static let maxChildrenPerContainer = 24
    private static let maxLabelLength = 60

    private static let urlHostRoles: Set<String> = [
        "AXWebArea", "AXWindow", "AXDocument",
    ]

    private static let enclosingContainerRoles: Set<String> = [
        "AXGroup", "AXToolbar", "AXTabGroup", "AXSheet", "AXPopover",
        "AXWebArea", "AXList", "AXTable", "AXGrid", "AXDialog",
    ]

    private static let skippedControlRoles: Set<String> = [
        "AXApplication", "AXWindow", "AXWebArea", "AXScrollArea", "AXScrollBar",
        "AXSplitter", "AXGrowArea", "AXRuler", "AXLayoutArea",
    ]

    private static let informativeControlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXRadioGroup", "AXLink",
        "AXTextField", "AXSecureTextField", "AXTextArea", "AXPopUpButton",
        "AXMenuButton", "AXComboBox", "AXSlider", "AXSegmentedControl",
        "AXTab", "AXTabGroup", "AXMenuItem", "AXHeading", "AXTable", "AXGrid",
        "AXDialog", "AXSheet", "AXPopover", "AXToolbar", "AXGroup", "AXList",
        "AXOutline", "AXSection", "AXArticle", "AXMain", "AXNavigation",
    ]

    private static let leafSkipChildrenRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXTextField",
        "AXSecureTextField", "AXTextArea", "AXStaticText", "AXImage",
        "AXSlider", "AXScrollBar",
    ]

    static func capture(
        inGlobalRect rect: CGRect,
        mainScreenHeight: CGFloat,
        excludingPID pid: Int32,
        cachedWindows: [AXElementProber.TargetWindow]?,
        prober: AXElementProber
    ) -> CaptureSemanticContextFile? {
        let start = ContinuousClock.now
        let deadline = start + wallClockBudget

        guard mainScreenHeight.isFinite, mainScreenHeight > 0,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite else {
            return nil
        }

        let cgRect = CGRect(
            x: rect.minX,
            y: mainScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        guard cgRect.width >= 4, cgRect.height >= 4, AXIsProcessTrusted() else {
            return nil
        }

        let windows = cachedWindows ?? AXElementProber.fetchOnScreenWindows()
        guard let target = resolveTargetWindow(in: windows, forCGRect: cgRect, excludingPID: pid) else {
            return nil
        }

        let bundleID = AXElementProber.bundleIdentifier(ofPID: target.ownerPID)
        let appElement = AXUIElementCreateApplication(target.ownerPID)
        AXUIElementSetMessagingTimeout(appElement, AXElementProber.messagingTimeout)

        // 若仍在会话内则走会话租约；若 endSession() 已先执行，则做一次性临时激活并在 defer 中立刻恢复
        let temporaryActivationAttribute = prober.prepareActivationForDesktopGrab(
            pid: target.ownerPID,
            bundleID: bundleID,
            appElement: appElement
        )
        defer {
            if let attr = temporaryActivationAttribute {
                _ = AXUIElementSetAttributeValue(appElement, attr as CFString, kCFBooleanFalse)
            }
        }

        var visited = Set<ElementKey>()
        visited.reserveCapacity(maxVisitedNodes)
        var visitedNodes = 0
        var webAreaURL: String?
        var fallbackURL: String?
        var rawControls: [CapturedUIControl] = []
        rawControls.reserveCapacity(24)
        var enclosingContainer: EnclosingContainer?

        let selectionArea = max(1, cgRect.width * cgRect.height)
        let samplePoints = buildSamplePoints(in: cgRect)

        // 1) 多点 hit-test + 父链回溯
        for point in samplePoints {
            guard ContinuousClock.now < deadline, visitedNodes < maxVisitedNodes else { break }

            var hitRaw: AXUIElement?
            guard AXUIElementCopyElementAtPosition(
                appElement, Float(point.x), Float(point.y), &hitRaw
            ) == .success, let hitElement = hitRaw else {
                continue
            }

            var cursor: AXUIElement? = hitElement
            var depth = 0
            while let element = cursor, depth < maxParentDepth {
                guard ContinuousClock.now < deadline, visitedNodes < maxVisitedNodes else { break }
                let key = ElementKey(element: element)
                // 已访问过的节点其祖先链在本轮也已遍历完毕，直接截断节省 IPC
                if !visited.insert(key).inserted { break }
                visitedNodes += 1
                depth += 1

                AXUIElementSetMessagingTimeout(element, AXElementProber.messagingTimeout)
                let role = AXElementProber.stringAttribute(element, kAXRoleAttribute) ?? ""
                if role == "AXApplication" { break }

                if urlHostRoles.contains(role) {
                    updatePageURL(
                        from: element,
                        role: role,
                        webAreaURL: &webAreaURL,
                        fallbackURL: &fallbackURL
                    )
                }

                let elemRect = AXElementProber.cgRect(of: element)
                if let elemRect {
                    updateEnclosingContainer(
                        element: element,
                        role: role,
                        elemRect: elemRect,
                        selection: cgRect,
                        selectionArea: selectionArea,
                        current: &enclosingContainer
                    )

                    if let control = extractControlIfRelevant(
                        element: element,
                        axRole: role,
                        elemRect: elemRect,
                        selection: cgRect
                    ) {
                        rawControls.append(control)
                    }
                }

                cursor = AXElementProber.elementAttribute(element, kAXParentAttribute)
            }
        }

        // 2) 若父链未取到 URL，补充检查 focusedWindow（最多 1~2 次 IPC）
        if webAreaURL == nil, fallbackURL == nil,
           ContinuousClock.now < deadline, visitedNodes < maxVisitedNodes,
           let focusedWindow = AXElementProber.elementAttribute(appElement, kAXFocusedWindowAttribute) {
            let winKey = ElementKey(element: focusedWindow)
            if visited.insert(winKey).inserted {
                visitedNodes += 1
                updatePageURL(
                    from: focusedWindow,
                    role: "AXWindow",
                    webAreaURL: &webAreaURL,
                    fallbackURL: &fallbackURL
                )
            }
        }

        // 3) 若预算充裕且找到了覆盖选区的容器，做一次受限浅层 BFS 补齐同卡兄弟控件
        if let container = enclosingContainer,
           ContinuousClock.now < (deadline - bfsReserveBudget),
           visitedNodes < maxVisitedNodes {
            var queue: [(element: AXUIElement, depth: Int)] = []
            queue.reserveCapacity(maxChildrenPerContainer)
            for child in childrenAttribute(container.element, limit: maxChildrenPerContainer) {
                queue.append((child, 1))
            }

            var head = 0
            while head < queue.count,
                  ContinuousClock.now < deadline,
                  visitedNodes < maxVisitedNodes {
                let item = queue[head]
                head += 1

                guard item.depth <= maxBFSDepth else { continue }
                let key = ElementKey(element: item.element)
                guard visited.insert(key).inserted else { continue }
                visitedNodes += 1

                AXUIElementSetMessagingTimeout(item.element, AXElementProber.messagingTimeout)
                let elemRect = AXElementProber.cgRect(of: item.element)
                if let elemRect, !elemRect.intersects(cgRect) {
                    continue
                }

                let role = AXElementProber.stringAttribute(item.element, kAXRoleAttribute) ?? ""
                if let elemRect,
                   let control = extractControlIfRelevant(
                       element: item.element,
                       axRole: role,
                       elemRect: elemRect,
                       selection: cgRect
                   ) {
                    rawControls.append(control)
                }

                let canExpand = item.depth < maxBFSDepth
                    && !leafSkipChildrenRoles.contains(role)
                    && (elemRect != nil || enclosingContainerRoles.contains(role))
                if canExpand,
                   ContinuousClock.now < deadline,
                   visitedNodes < maxVisitedNodes {
                    let remaining = maxVisitedNodes - visitedNodes
                    let fetchLimit = min(maxChildrenPerContainer, max(0, remaining * 2))
                    if fetchLimit > 0 {
                        for child in childrenAttribute(item.element, limit: fetchLimit) {
                            queue.append((child, item.depth + 1))
                        }
                    }
                }
            }
        }

        let pageURL = webAreaURL ?? fallbackURL
        let controls = CaptureSemanticContextFormatter.compactControls(rawControls)
        let sourceApp = target.ownerName.isEmpty ? nil : target.ownerName
        let windowTitle = target.title.isEmpty ? nil : target.title
        let file = CaptureSemanticContextFile(
            sourceApp: sourceApp,
            sourceBundleID: bundleID,
            windowTitle: windowTitle,
            pageURL: pageURL,
            controls: controls
        )

        Log.event(.overlay, "desktopGrab.capture", [
            "app": target.ownerName,
            "url": pageURL != nil ? "1" : "0",
            "controls": "\(controls.count)",
            "visited": "\(visitedNodes)",
            "ms": elapsedMs(since: start),
        ])

        return file.hasUsefulSignals ? file : nil
    }

    // MARK: - 窗口选择与采样点

    private static func resolveTargetWindow(
        in windows: [AXElementProber.TargetWindow],
        forCGRect cgRect: CGRect,
        excludingPID pid: Int32
    ) -> AXElementProber.TargetWindow? {
        var bestWindow: AXElementProber.TargetWindow?
        var bestArea: CGFloat = 0

        for window in windows where window.ownerPID != pid {
            let intersection = window.bounds.intersection(cgRect)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
                continue
            }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestWindow = window
            }
        }

        if let bestWindow {
            return bestWindow
        }

        let center = CGPoint(x: cgRect.midX, y: cgRect.midY)
        return windows.first { $0.ownerPID != pid && $0.bounds.contains(center) }
    }

    private static func buildSamplePoints(in cgRect: CGRect) -> [CGPoint] {
        var points: [CGPoint] = [CGPoint(x: cgRect.midX, y: cgRect.midY)]
        guard cgRect.width >= 120 || cgRect.height >= 80 else {
            return points
        }
        points.reserveCapacity(9)
        let fracs: [CGFloat] = [0.15, 0.50, 0.85]
        for fy in fracs {
            for fx in fracs {
                if fx == 0.50 && fy == 0.50 { continue }
                points.append(CGPoint(
                    x: cgRect.minX + cgRect.width * fx,
                    y: cgRect.minY + cgRect.height * fy
                ))
            }
        }
        return points
    }

    // MARK: - URL 与控件语义提取（严禁读取元素 value 属性）

    private static func updatePageURL(
        from element: AXUIElement,
        role: String,
        webAreaURL: inout String?,
        fallbackURL: inout String?
    ) {
        if role == "AXWebArea" {
            if webAreaURL == nil {
                webAreaURL = sanitizedURL(from: element)
            }
        } else if webAreaURL == nil && fallbackURL == nil {
            fallbackURL = sanitizedURL(from: element)
        }
    }

    private static func sanitizedURL(from element: AXUIElement) -> String? {
        if let raw = urlStringAttribute(element, "AXURL"),
           let clean = CaptureSemanticContextFormatter.sanitizeURL(raw) {
            return clean
        }
        if let raw = urlStringAttribute(element, kAXDocumentAttribute),
           let clean = CaptureSemanticContextFormatter.sanitizeURL(raw) {
            return clean
        }
        return nil
    }

    private static func urlStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw else { return nil }
        let typeID = CFGetTypeID(raw)
        if typeID == CFURLGetTypeID() {
            let cfURL = unsafeDowncast(raw, to: CFURL.self)
            return (cfURL as URL).absoluteString
        }
        if typeID == CFStringGetTypeID() {
            return raw as? String
        }
        return nil
    }

    private static func childrenAttribute(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        guard limit > 0 else { return [] }
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == CFArrayGetTypeID() else {
            return []
        }
        let array = unsafeDowncast(raw, to: CFArray.self)
        let count = min(CFArrayGetCount(array), limit)
        guard count > 0 else { return [] }

        var result: [AXUIElement] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(array, index) else { continue }
            let item = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { continue }
            let child = unsafeDowncast(item, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(child, AXElementProber.messagingTimeout)
            result.append(child)
        }
        return result
    }

    private static func updateEnclosingContainer(
        element: AXUIElement,
        role: String,
        elemRect: CGRect,
        selection: CGRect,
        selectionArea: CGFloat,
        current: inout EnclosingContainer?
    ) {
        guard enclosingContainerRoles.contains(role),
              elemRect.width >= 4, elemRect.height >= 4 else { return }
        let intersection = elemRect.intersection(selection)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return }
        let coverage = (intersection.width * intersection.height) / selectionArea
        guard coverage >= 0.70 else { return }
        let area = elemRect.width * elemRect.height
        if let existing = current {
            if area < existing.area {
                current = EnclosingContainer(element: element, area: area)
            }
        } else {
            current = EnclosingContainer(element: element, area: area)
        }
    }

    private static func extractControlIfRelevant(
        element: AXUIElement,
        axRole: String,
        elemRect: CGRect,
        selection: CGRect
    ) -> CapturedUIControl? {
        guard !skippedControlRoles.contains(axRole),
              informativeControlRoles.contains(axRole),
              isMeaningfulOverlap(elemRect: elemRect, selection: selection) else {
            return nil
        }

        let axSubrole = AXElementProber.stringAttribute(element, kAXSubroleAttribute)
        let isSensitive = CaptureSemanticContextFormatter.isSensitiveRole(
            axRole: axRole,
            axSubrole: axSubrole
        )
        let role = CaptureSemanticContextFormatter.normalizedRole(
            axRole: axRole,
            axSubrole: axSubrole
        )

        let identifier = trimmedNonEmpty(AXElementProber.stringAttribute(element, "AXDOMIdentifier"))
            ?? trimmedNonEmpty(AXElementProber.stringAttribute(element, kAXIdentifierAttribute))

        // 严格只读结构性文案属性：title -> description -> placeholder（绝不读 value）
        let rawLabel = trimmedNonEmpty(AXElementProber.stringAttribute(element, kAXTitleAttribute))
            ?? trimmedNonEmpty(AXElementProber.stringAttribute(element, kAXDescriptionAttribute))
            ?? trimmedNonEmpty(AXElementProber.stringAttribute(element, kAXPlaceholderValueAttribute))
        let label = rawLabel.map { String($0.prefix(maxLabelLength)) }

        let nx = Double((elemRect.midX - selection.minX) / max(1, selection.width))
        let ny = Double((elemRect.midY - selection.minY) / max(1, selection.height))

        return CapturedUIControl(
            role: role,
            rawRole: axRole.isEmpty ? nil : axRole,
            label: label,
            identifier: identifier,
            normalizedCenterX: nx,
            normalizedCenterY: ny,
            isSensitive: isSensitive
        )
    }

    private static func isMeaningfulOverlap(elemRect: CGRect, selection: CGRect) -> Bool {
        guard elemRect.minX.isFinite, elemRect.minY.isFinite,
              elemRect.width.isFinite, elemRect.height.isFinite,
              elemRect.width >= 4, elemRect.height >= 4 else {
            return false
        }
        let center = CGPoint(x: elemRect.midX, y: elemRect.midY)
        if selection.contains(center) {
            return true
        }
        let intersection = elemRect.intersection(selection)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return false
        }
        let interArea = intersection.width * intersection.height
        let elemArea = max(1, elemRect.width * elemRect.height)
        return interArea / elemArea >= 0.35
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> String {
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        let ms = Double(seconds) * 1000 + Double(attoseconds) / 1e15
        return String(format: "%.0f", ms)
    }
}
