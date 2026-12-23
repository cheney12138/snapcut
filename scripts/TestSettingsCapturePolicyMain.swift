import Foundation

@main
enum TestSettingsCapturePolicyMain {
    static func assertTrue(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("FAIL: \(msg)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        // 1. Classify: closed / minimized / other Space -> .notPresent
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: false, isMiniaturized: false, isOnActiveSpace: true,
                isSnapcutFrontmost: true, isSettingsKeyOrMain: true,
                hasOtherSnapcutKeyWindow: false, isOccluded: false
            ) == .notPresent,
            "hidden window should be notPresent"
        )
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: true, isMiniaturized: true, isOnActiveSpace: true,
                isSnapcutFrontmost: true, isSettingsKeyOrMain: true,
                hasOtherSnapcutKeyWindow: false, isOccluded: false
            ) == .notPresent,
            "miniaturized window should be notPresent"
        )
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: true, isMiniaturized: false, isOnActiveSpace: false,
                isSnapcutFrontmost: true, isSettingsKeyOrMain: true,
                hasOtherSnapcutKeyWindow: false, isOccluded: false
            ) == .notPresent,
            "window on inactive Space should be notPresent"
        )

        // 2. Classify: genuinely frontmost vs occluded vs side-by-side background vs PinWindow key
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: true, isMiniaturized: false, isOnActiveSpace: true,
                isSnapcutFrontmost: true, isSettingsKeyOrMain: true,
                hasOtherSnapcutKeyWindow: false, isOccluded: false
            ) == .frontmost,
            "visible active Settings window should be frontmost"
        )
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: true, isMiniaturized: false, isOnActiveSpace: true,
                isSnapcutFrontmost: true, isSettingsKeyOrMain: true,
                hasOtherSnapcutKeyWindow: false, isOccluded: true
            ) == .backgroundOccluded,
            "occluded Settings window must never be classified as frontmost"
        )
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: true, isMiniaturized: false, isOnActiveSpace: true,
                isSnapcutFrontmost: false, isSettingsKeyOrMain: false,
                hasOtherSnapcutKeyWindow: false, isOccluded: false
            ) == .backgroundVisible,
            "visible Settings behind another active app should be backgroundVisible"
        )
        assertTrue(
            SettingsCapturePolicy.classify(
                isVisible: true, isMiniaturized: false, isOnActiveSpace: true,
                isSnapcutFrontmost: true, isSettingsKeyOrMain: true,
                hasOtherSnapcutKeyWindow: true, isOccluded: false
            ) == .backgroundVisible,
            "visible Settings while another Snapcut key window (e.g. PinWindow) is active should be backgroundVisible"
        )

        // 3. Begin re-entry & rapid Esc->F1 pending quiet restore preservation
        assertTrue(
            SettingsCapturePolicy.resolveBeginPresentation(
                existing: .frontmost,
                pendingQuietPresentation: .notPresent,
                liveSnapshot: .notPresent
            ) == .frontmost,
            "same-session re-entry preserves frontmost"
        )
        assertTrue(
            SettingsCapturePolicy.resolveBeginPresentation(
                existing: .notPresent,
                pendingQuietPresentation: .backgroundOccluded,
                liveSnapshot: .notPresent
            ) == .backgroundOccluded,
            "rapid Esc->F1 preserves pending backgroundOccluded"
        )
        assertTrue(
            SettingsCapturePolicy.resolveBeginPresentation(
                existing: .notPresent,
                pendingQuietPresentation: .frontmost,
                liveSnapshot: .notPresent
            ) == .backgroundVisible,
            "pending quiet restore from prior frontmost (e.g. after Cmd+Enter) never promotes to frontmost"
        )

        // 4. End restore action: only frontmost + returning focus restores to front; all background states defer quietly
        assertTrue(
            SettingsCapturePolicy.restoreActionOnEnd(
                presentation: .notPresent, restorePreviousApp: true, restoreSettingsFocus: true
            ) == .none,
            "notPresent should do nothing on end"
        )
        assertTrue(
            SettingsCapturePolicy.restoreActionOnEnd(
                presentation: .frontmost, restorePreviousApp: true, restoreSettingsFocus: true
            ) == .restoreFrontmostBeforeDismiss,
            "frontmost + normal copy/cancel restores seamlessly before dismiss"
        )
        assertTrue(
            SettingsCapturePolicy.restoreActionOnEnd(
                presentation: .frontmost, restorePreviousApp: false, restoreSettingsFocus: false
            ) == .deferQuietOrderBack,
            "frontmost + Send to AI / Pin / OCR defers quiet orderBack"
        )
        assertTrue(
            SettingsCapturePolicy.restoreActionOnEnd(
                presentation: .backgroundOccluded, restorePreviousApp: true, restoreSettingsFocus: true
            ) == .deferQuietOrderBack,
            "backgroundOccluded + copy/cancel must NEVER pop Settings to foreground"
        )
        assertTrue(
            SettingsCapturePolicy.restoreActionOnEnd(
                presentation: .backgroundVisible, restorePreviousApp: true, restoreSettingsFocus: true
            ) == .deferQuietOrderBack,
            "backgroundVisible + copy/cancel must NEVER steal foreground focus"
        )

        // 5. External focus restoration skip logic
        assertTrue(
            SettingsCapturePolicy.shouldSkipExternalFocusRestore(
                presentation: .frontmost, restorePreviousApp: true, restoreSettingsFocus: true, previousAppIsSelf: true
            ) == true,
            "frontmost Settings returning focus skips external focus restore"
        )
        assertTrue(
            SettingsCapturePolicy.shouldSkipExternalFocusRestore(
                presentation: .backgroundOccluded, restorePreviousApp: true, restoreSettingsFocus: true, previousAppIsSelf: false
            ) == false,
            "background Settings must still restore previous external app focus"
        )

        // 6. Scroll / Recording live capture reveal: never pop occluded or non-intersecting Settings to front
        assertTrue(
            SettingsCapturePolicy.liveCaptureRevealAction(
                presentation: .frontmost, settingsFrameIntersectsTarget: true
            ) == .orderFront,
            "frontmost Settings intersecting scroll/record region reveals front"
        )
        assertTrue(
            SettingsCapturePolicy.liveCaptureRevealAction(
                presentation: .frontmost, settingsFrameIntersectsTarget: false
            ) == .none,
            "frontmost Settings outside scroll/record region stays hidden"
        )
        assertTrue(
            SettingsCapturePolicy.liveCaptureRevealAction(
                presentation: .backgroundOccluded, settingsFrameIntersectsTarget: true
            ) == .none,
            "backgroundOccluded Settings must NEVER be popped up during scroll/record"
        )
        assertTrue(
            SettingsCapturePolicy.liveCaptureRevealAction(
                presentation: .backgroundVisible, settingsFrameIntersectsTarget: true
            ) == .orderBack,
            "backgroundVisible Settings intersecting target restores via orderBack only"
        )
        assertTrue(
            SettingsCapturePolicy.liveCaptureRevealAction(
                presentation: .backgroundVisible, settingsFrameIntersectsTarget: false
            ) == .none,
            "backgroundVisible Settings outside target stays hidden"
        )

        print("PASS: SettingsCapturePolicy (22 assertions)")
    }
}
