//
//  NotificationManager.swift
//  Aidoku
//

import Foundation
import UserNotifications

actor NotificationManager {
    static let shared = NotificationManager()

    struct NewChaptersSummary: Sendable {
        let mangaIdentifier: MangaIdentifier
        let mangaTitle: String
        let chapterCount: Int
        /// The key of the last of them.
        var lastChapter = ""
        /// When the Suwayomi server found it (its clock), if it is of one.
        var fetchedAt: Int?
    }

    /// The system's notifications (a struct, so tests can stand in for them).
    struct Center: Sendable {
        var isAuthorized: @Sendable () async -> Bool
        var add: @Sendable (UNNotificationRequest) async -> Void

        static let live = Self(
            isAuthorized: {
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                return status == .authorized || status == .provisional
            },
            add: { try? await UNUserNotificationCenter.current().add($0) }
        )
    }

    private let center: Center
    private let enabled: @Sendable () -> Bool

    init(center: Center = .live, enabled: @escaping @Sendable () -> Bool = { AppSettings.library.notifyNewChapters.get() }) {
        self.center = center
        self.enabled = enabled
    }

    static let categoryIdentifier = "newChapters"
    static let threadIdentifier = "newChapters"
    static let sourceIdInfoKey = "sourceId"
    static let mangaIdInfoKey = "mangaId"
    static let batchNotificationThreshold = 3

    nonisolated func isEnabled() -> Bool {
        enabled()
    }

    func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
            case .authorized, .provisional:
                return true
            case .notDetermined:
                return (try? await center.requestAuthorization(options: [.alert, .badge, .sound])) ?? false
            default:
                return false
        }
    }

    func notifyNewChapters(_ summaries: [NewChaptersSummary]) async {
        guard !summaries.isEmpty, isEnabled(), await center.isAuthorized() else { return }

        if summaries.count > Self.batchNotificationThreshold {
            await Self.sendNotification(
                identifier: Self.batchIdentifier(summaries),
                title: NSLocalizedString("NEW_CHAPTERS_AVAILABLE"),
                body: String(format: NSLocalizedString("X_SERIES_HAVE_NEW_CHAPTERS"), summaries.count),
                center: center
            )
            return
        }

        for summary in summaries {
            await Self.sendNotification(
                identifier: Self.identifier(summary),
                title: summary.mangaTitle,
                body: Self.body(for: summary),
                userInfo: [
                    Self.sourceIdInfoKey: summary.mangaIdentifier.sourceKey,
                    Self.mangaIdInfoKey: summary.mangaIdentifier.mangaKey
                ],
                center: center
            )
        }
    }

    /// By its series and its last chapter: the same news told twice replace each other, and newer ones don't hide them.
    static func identifier(_ summary: NewChaptersSummary) -> String {
        "newChapters.\(summary.mangaIdentifier.sourceKey).\(summary.mangaIdentifier.mangaKey).\(summary.lastChapter)"
    }

    /// By the latest thing it tells.
    static func batchIdentifier(_ summaries: [NewChaptersSummary]) -> String {
        let latest = summaries.compactMap(\.fetchedAt).max().map(String.init)
        return "newChapters.batch.\(latest ?? summaries.map(identifier).sorted().joined(separator: "|"))"
    }

    private static func sendNotification(
        identifier: String,
        title: String,
        body: String,
        userInfo: [AnyHashable: Any] = [:],
        center: Center
    ) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = threadIdentifier
        content.categoryIdentifier = categoryIdentifier
        content.userInfo = userInfo

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        await center.add(request)
    }

    private static func body(for summary: NewChaptersSummary) -> String {
        if summary.chapterCount == 1 {
            return NSLocalizedString("1_NEW_CHAPTER_AVAILABLE")
        }
        return String(format: NSLocalizedString("X_NEW_CHAPTERS_AVAILABLE"), summary.chapterCount)
    }
}
