import AppKit
import Foundation
import NaturalLanguage
import SwiftUI
import Translation

/// Apple 原生本地离线翻译适配器（零联网、零第三方依赖）。
///
/// - 语种识别：使用 `NLLanguageRecognizer` 自动识别输入语种（无法判定时按是否含汉字回落 `zh-Hans` / `en`）；
/// - 目标语种：非中文默认译为 `preferredTargetLanguage`（默认 `zh-Hans`），纯中文自动反转为 `en`，同为英文则反转为 `zh-Hans`；
/// - 执行引擎：
///   - `macOS 26.0+`：已安装语言包走 `TranslationSession(installedSource:target:)` 纯无头翻译；
///   - `macOS 15.x` 或语言包待下载：通过轻量 SwiftUI `.translationTask` 宿主桥执行一次性系统下载确认与翻译。
final class AppleOfflineTranslator: OfflineTranslating, Sendable {
    static let shared = AppleOfflineTranslator()

    private init() {}

    /// 离线无头翻译：自动识别源语种；先检 `LanguageAvailability`，若语言包未下载抛出 `OfflineTranslationError.languagePackDownloadRequired`
    func translate(_ text: String, preferredTargetLanguage: String = "zh-Hans") async throws -> OfflineTranslationResult {
        let prepared = try prepareRequest(text, preferredTargetLanguage: preferredTargetLanguage)
        let availability = LanguageAvailability()
        let status = await availability.status(from: prepared.sourceLanguage, to: prepared.targetLanguage)

        switch status {
        case .unsupported:
            throw OfflineTranslationError.unsupportedLanguagePair(
                source: prepared.sourceCode,
                target: prepared.targetCode
            )
        case .supported:
            throw OfflineTranslationError.languagePackDownloadRequired(
                source: prepared.sourceCode,
                target: prepared.targetCode
            )
        case .installed:
            return try await performInstalledTranslation(prepared)
        @unknown default:
            throw OfflineTranslationError.translationFailed("未知的离线翻译语言状态")
        }
    }

    /// 交互入口便捷方法：先尝试直接离线翻译；若缺语言包（`.languagePackDownloadRequired`），
    /// 通过轻量 SwiftUI `.translationTask` 桥接触发 macOS 系统原生一次性离线语言包下载确认与翻译
    @MainActor
    func translateWithSystemPromptIfNeeded(
        _ text: String,
        preferredTargetLanguage: String = "zh-Hans",
        anchorWindow: NSWindow?
    ) async throws -> OfflineTranslationResult {
        do {
            return try await translate(text, preferredTargetLanguage: preferredTargetLanguage)
        } catch OfflineTranslationError.languagePackDownloadRequired(let sourceCode, let targetCode) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw OfflineTranslationError.emptyInput }
            return try await runSwiftUITranslationBridge(
                text: trimmed,
                sourceCode: sourceCode,
                targetCode: targetCode,
                anchorWindow: anchorWindow
            )
        }
    }

    /// 简洁中文语种展示名（如 "en" -> "英文", "zh-Hans" -> "简体中文", "ja" -> "日文"）
    static func displayName(for languageCode: String) -> String {
        let trimmed = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "未知语种" }

        let canonical = trimmed.replacingOccurrences(of: "_", with: "-")
        let lower = canonical.lowercased()

        if let exact = Self.displayNames[lower] {
            return exact
        }

        let primary = lower.split(separator: "-").first.map(String.init) ?? lower
        if lower.hasPrefix("zh") {
            if lower.contains("hant") || lower.contains("tw") || lower.contains("hk") || lower.contains("mo") {
                return "繁体中文"
            }
            return "简体中文"
        }
        if let primaryMatch = Self.displayNames[primary] {
            return primaryMatch
        }

        let zhLocale = Locale(identifier: "zh-Hans")
        if let localized = zhLocale.localizedString(forIdentifier: canonical)
            ?? zhLocale.localizedString(forLanguageCode: primary) {
            return localized
        }
        return canonical
    }

    // MARK: - 语种识别与配对解析

    private struct PreparedRequest: Sendable {
        let trimmedText: String
        let sourceCode: String
        let targetCode: String
        let sourceLanguage: Locale.Language
        let targetLanguage: Locale.Language
    }

    private func prepareRequest(
        _ text: String,
        preferredTargetLanguage: String
    ) throws -> PreparedRequest {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OfflineTranslationError.emptyInput
        }

        let sourceCode = Self.detectSourceLanguageCode(for: trimmed)
        let targetCode = Self.resolveTargetLanguageCode(
            sourceCode: sourceCode,
            preferredTargetLanguage: preferredTargetLanguage
        )
        return PreparedRequest(
            trimmedText: trimmed,
            sourceCode: sourceCode,
            targetCode: targetCode,
            sourceLanguage: Locale.Language(identifier: sourceCode),
            targetLanguage: Locale.Language(identifier: targetCode)
        )
    }

    private static func detectSourceLanguageCode(for text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return containsChineseCharacters(text) ? "zh-Hans" : "en"
        }

        switch dominant {
        case .simplifiedChinese:
            return "zh-Hans"
        case .traditionalChinese:
            return "zh-Hant"
        case .english:
            return "en"
        default:
            return dominant.rawValue
        }
    }

    private static func resolveTargetLanguageCode(
        sourceCode: String,
        preferredTargetLanguage: String
    ) -> String {
        let cleanedPreferred = preferredTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = cleanedPreferred.isEmpty ? "zh-Hans" : cleanedPreferred

        if isChineseLanguage(sourceCode), isChineseLanguage(target) {
            return "en"
        }
        if isEnglishLanguage(sourceCode), isEnglishLanguage(target) {
            return "zh-Hans"
        }
        return target
    }

    private static func isChineseLanguage(_ code: String) -> Bool {
        let lower = code.lowercased()
        return lower == "zh" || lower.hasPrefix("zh-") || lower.hasPrefix("zh_")
    }

    private static func isEnglishLanguage(_ code: String) -> Bool {
        let lower = code.lowercased()
        return lower == "en" || lower.hasPrefix("en-") || lower.hasPrefix("en_")
    }

    private static func containsChineseCharacters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF, 0xF900...0xFAFF:
                return true
            default:
                continue
            }
        }
        return false
    }

    // MARK: - 执行已安装翻译（macOS 26 无头直译 / macOS 15 轻量桥接）

    private func performInstalledTranslation(_ prepared: PreparedRequest) async throws -> OfflineTranslationResult {
        let start = ContinuousClock.now
        if #available(macOS 26.0, *) {
            do {
                let session = TranslationSession(
                    installedSource: prepared.sourceLanguage,
                    target: prepared.targetLanguage
                )
                let response = try await session.translate(prepared.trimmedText)
                let ms = Self.elapsedMs(since: start)
                Log.event(.ocr, "translation.done", [
                    "src": prepared.sourceCode,
                    "dst": prepared.targetCode,
                    "chars": "\(prepared.trimmedText.count)",
                    "ms": ms,
                    "path": "headless",
                ])
                return OfflineTranslationResult(
                    sourceText: prepared.trimmedText,
                    translatedText: response.targetText,
                    sourceLanguageCode: prepared.sourceCode,
                    targetLanguageCode: prepared.targetCode
                )
            } catch {
                throw Self.mapTranslationError(
                    error,
                    sourceCode: prepared.sourceCode,
                    targetCode: prepared.targetCode
                )
            }
        } else {
            return try await runSwiftUITranslationBridge(
                text: prepared.trimmedText,
                sourceCode: prepared.sourceCode,
                targetCode: prepared.targetCode,
                anchorWindow: nil
            )
        }
    }

    // MARK: - SwiftUI .translationTask 轻量桥接（macOS 15 兜底 & 首次语言包下载弹窗）

    @MainActor
    private func runSwiftUITranslationBridge(
        text: String,
        sourceCode: String,
        targetCode: String,
        anchorWindow: NSWindow?
    ) async throws -> OfflineTranslationResult {
        let start = ContinuousClock.now
        let state = TranslationBridgeState()

        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OfflineTranslationResult, Error>) in
                guard state.attach(continuation: continuation) else { return }
                if Task.isCancelled {
                    state.complete(with: .failure(CancellationError()))
                    return
                }

                let config = TranslationSession.Configuration(
                    source: Locale.Language(identifier: sourceCode),
                    target: Locale.Language(identifier: targetCode)
                )
                let bridgeView = TranslationBridgeView(
                    configuration: config,
                    text: text,
                    sourceCode: sourceCode,
                    targetCode: targetCode,
                    onFinish: { outcome in
                        Task { @MainActor in
                            state.complete(with: outcome)
                        }
                    }
                )
                let hostingView = NSHostingView(rootView: bridgeView)
                hostingView.translatesAutoresizingMaskIntoConstraints = true
                hostingView.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
                state.hostView = hostingView

                if let parentView = anchorWindow?.contentView {
                    parentView.addSubview(hostingView)
                } else {
                    let ephemeral = Self.makeEphemeralHostWindow(
                        anchorScreen: anchorWindow?.screen ?? NSScreen.main
                    )
                    ephemeral.contentView?.addSubview(hostingView)
                    ephemeral.orderFrontRegardless()
                    state.ephemeralWindow = ephemeral
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.complete(with: .failure(CancellationError()))
            }
        }

        let ms = Self.elapsedMs(since: start)
        Log.event(.ocr, "translation.done", [
            "src": result.sourceLanguageCode,
            "dst": result.targetLanguageCode,
            "chars": "\(text.count)",
            "ms": ms,
            "path": "bridge",
        ])
        return result
    }

    @MainActor
    private static func makeEphemeralHostWindow(anchorScreen: NSScreen?) -> NSWindow {
        let frame = anchorScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 400, height: 300)
        let origin = NSPoint(x: frame.midX.rounded(), y: frame.midY.rounded())
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: NSSize(width: 1, height: 1)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        return window
    }

    fileprivate static func mapTranslationError(
        _ error: Error,
        sourceCode: String,
        targetCode: String
    ) -> Error {
        if error is CancellationError {
            return error
        }
        if let offlineError = error as? OfflineTranslationError {
            return offlineError
        }
        if let txError = error as? TranslationError {
            switch txError {
            case .unsupportedSourceLanguage, .unsupportedTargetLanguage, .unsupportedLanguagePairing:
                return OfflineTranslationError.unsupportedLanguagePair(source: sourceCode, target: targetCode)
            case .nothingToTranslate:
                return OfflineTranslationError.emptyInput
            default:
                if #available(macOS 26.0, *) {
                    if case .alreadyCancelled = txError {
                        return CancellationError()
                    }
                    if case .notInstalled = txError {
                        return OfflineTranslationError.languagePackDownloadRequired(
                            source: sourceCode,
                            target: targetCode
                        )
                    }
                }
                let desc = txError.errorDescription ?? txError.localizedDescription
                return OfflineTranslationError.translationFailed(desc)
            }
        }
        return OfflineTranslationError.translationFailed(error.localizedDescription)
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> String {
        let d = start.duration(to: .now)
        let ms = Int((Double(d.components.seconds) * 1000.0) + (Double(d.components.attoseconds) / 1e15))
        return "\(max(0, ms))"
    }

    private static let displayNames: [String: String] = [
        "zh-hans": "简体中文",
        "zh-cn": "简体中文",
        "zh": "简体中文",
        "zh-hant": "繁体中文",
        "zh-tw": "繁体中文",
        "zh-hk": "繁体中文",
        "en": "英文",
        "en-us": "英文",
        "en-gb": "英文",
        "ja": "日文",
        "ko": "韩文",
        "fr": "法文",
        "de": "德文",
        "es": "西班牙文",
        "pt": "葡萄牙文",
        "pt-br": "葡萄牙文",
        "pt-pt": "葡萄牙文",
        "ru": "俄文",
        "it": "意大利文",
        "ar": "阿拉伯文",
        "th": "泰文",
        "vi": "越南文",
        "id": "印尼文",
        "nl": "荷兰文",
        "pl": "波兰文",
        "tr": "土耳其文",
        "uk": "乌克兰文",
        "hi": "印地文",
    ]
}

// MARK: - 轻量 SwiftUI .translationTask 桥接宿主

@MainActor
private final class TranslationBridgeState {
    private var continuation: CheckedContinuation<OfflineTranslationResult, Error>?
    private var finished = false
    var hostView: NSView?
    var ephemeralWindow: NSWindow?

    func attach(continuation: CheckedContinuation<OfflineTranslationResult, Error>) -> Bool {
        if finished {
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        return true
    }

    func complete(with result: Result<OfflineTranslationResult, Error>) {
        guard !finished else { return }
        finished = true
        let cont = continuation
        continuation = nil

        hostView?.removeFromSuperview()
        hostView = nil
        ephemeralWindow?.orderOut(nil)
        ephemeralWindow = nil

        cont?.resume(with: result)
    }
}

private struct UncheckedTranslationSessionBox: @unchecked Sendable {
    let session: TranslationSession

    nonisolated func translate(_ text: String) async throws -> String {
        let response = try await session.translate(text)
        return response.targetText
    }
}

private struct TranslationBridgeView: View {
    let configuration: TranslationSession.Configuration
    let text: String
    let sourceCode: String
    let targetCode: String
    let onFinish: @Sendable (Result<OfflineTranslationResult, Error>) -> Void

    var body: some View {
        let sourceText = text
        let src = sourceCode
        let dst = targetCode
        let finish = onFinish

        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .translationTask(configuration) { session in
                let sessionBox = UncheckedTranslationSessionBox(session: session)
                do {
                    let targetText = try await sessionBox.translate(sourceText)
                    finish(.success(OfflineTranslationResult(
                        sourceText: sourceText,
                        translatedText: targetText,
                        sourceLanguageCode: src,
                        targetLanguageCode: dst
                    )))
                } catch {
                    finish(.failure(AppleOfflineTranslator.mapTranslationError(
                        error,
                        sourceCode: src,
                        targetCode: dst
                    )))
                }
            }
            .onDisappear {
                finish(.failure(CancellationError()))
            }
    }
}
