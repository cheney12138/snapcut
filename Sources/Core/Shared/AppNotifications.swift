import Foundation

/// 应用内自定义通知名集中注册表（消除散落的裸字符串 `Notification.Name("app.snapcut....")`）
public enum AppNotificationName {
    public static let aiSavingsAuditDidChange = Notification.Name("app.snapcut.aiSavingsAuditDidChange")
    public static let textClipboardDidChange = Notification.Name("app.snapcut.textClipboardDidChange")
    public static let colorHistoryDidChange = Notification.Name("app.snapcut.colorHistory.didChange")
    public static let redactionConfigDidChange = Notification.Name("app.snapcut.redactionConfigDidChange")
}
