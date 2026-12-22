//
//  NewChaptersNoticeTests.swift
//  AidokuTests
//
//  SUWA-50 D17, D18: the notices don't repeat nor hide each other, and the daily refresh says nothing of what the
//  check answers for, and everything of the rest.
//

import AidokuRunner
import Foundation
import Testing
import UserNotifications

@testable import Aidoku

@Suite(.serialized, .stored(AppSettings.library.skipTitles, ["completed"])) struct NewChaptersNoticeTests {
    // MARK: Identifiers

    @Test func eachNoticeIsOfItsLastChapter() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.find(1, 5, at: 100)
        await check.run(.background)
        world.find(1, 6, at: 200)
        await check.run(.background)
        #expect(world.requests.value.map(\.identifier) == [
            "newChapters.\(world.sourceKey).1.1005", "newChapters.\(world.sourceKey).1.1006"
        ])
        let first = world.requests.value.first?.content
        #expect(first?.title == "Serie 1")
        #expect(first?.body == String(format: NSLocalizedString("X_NEW_CHAPTERS_AVAILABLE"), 2))
        #expect(first?.userInfo[NotificationManager.sourceIdInfoKey] as? String == world.sourceKey)
        #expect(first?.userInfo[NotificationManager.mangaIdInfoKey] as? String == "1")
        await world.close()
    }

    @Test func moreThanThreeSeriesAreOneNotice() async throws {
        let world = try await NewChaptersWorld(series: 5)
        let check = await world.seeded()
        for manga in 1...4 { world.find(manga, 4, at: 100 + manga) }
        await check.run(.background)
        #expect(world.requests.value.map(\.identifier) == ["newChapters.batch.\(NewChaptersWorld.start + 104)"])
        #expect(world.requests.value.first?.content.body == String(format: NSLocalizedString("X_SERIES_HAVE_NEW_CHAPTERS"), 4))
        for manga in 1...4 { world.find(manga, 5, at: 200) }
        await check.run(.background)
        #expect(Set(world.requests.value.map(\.identifier)).count == 2)
        // of sources without a server clock: the same news, the same notice
        func other(_ last: String) -> [NotificationManager.NewChaptersSummary] {
            (1...4).map { .init(mangaIdentifier: .init(sourceKey: "otra", mangaKey: "\($0)"), mangaTitle: "", chapterCount: 1, lastChapter: last) }
        }
        #expect(NotificationManager.batchIdentifier(other("a")) == NotificationManager.batchIdentifier(other("a").reversed()))
        #expect(NotificationManager.batchIdentifier(other("a")) != NotificationManager.batchIdentifier(other("b")))
        await world.close()
    }

    // MARK: 11 · the daily refresh

    /// The library refresh of the app on this world, in the background unless said.
    private func daily(_ world: NewChaptersWorld, _ check: NewChaptersCheck, inBackground: Bool = true) async {
        let key = AppSettings.library.lastUpdated.key
        let date = StoredSetting.value(key)
        defer { StoredSetting.putBack(date, for: key) }
        let manager = manager(world, check, inBackground: inBackground)
        await manager.refreshLibrary()
    }

    private func manager(_ world: NewChaptersWorld, _ check: NewChaptersCheck, inBackground: Bool = true) -> MangaManager {
        let source = world.source()
        let other = MigrationTestRunner.source("otra.fuente") { _ in
            [.init(key: "o2", chapterNumber: 2), .init(key: "o1", chapterNumber: 1)]
        }
        let store = world.store
        return MangaManager(
            refreshEnvironment: .init(
                prepare: {},
                repositories: { store.repos },
                loadedSourceKeys: { [source.key, other.key] },
                source: { $0 == source.key ? source : $0 == other.key ? other : nil },
                isOnWifi: { true },
                isInBackground: { inBackground },
                ensureAhead: { _ in },
                notifications: world.notifications,
                newChapters: check,
                writes: world.writes
            ),
            reschedule: {}
        )
    }

    /// The check never got its task all night: the refresh makes it. Each series is told once.
    @Test func theDailyRefreshTellsOnlyWhatTheCheckDoesNotAnswerFor() async throws {
        let world = try await NewChaptersWorld(series: 1)
        await world.add(2, inServerLibrary: false)
        let other = AidokuRunner.Manga(sourceKey: "otra.fuente", key: "x", title: "Otra", chapters: nil)
        await world.store.repos.library.add(other, chapters: [.init(key: "o1", chapterNumber: 1)], defaultCategory: nil, adoptChapterFlags: nil)
        let check = await world.seeded()
        await world.add(3, at: 10) // added since: this check seeds it
        for manga in 1...3 { world.find(manga, 4, at: 100) }
        await daily(world, check)
        #expect(world.notified == ["Otra", "Serie 1", "Serie 2", "Serie 3"])
        #expect(world.requests.value.count == 4)
        #expect(world.questions == 1)
        #expect(await world.stored(1).first == "1004")
        // again: nothing new
        await daily(world, check)
        #expect(world.requests.value.count == 4)
        await world.close()
    }

    @Test func whenItsCheckOnlySeedsItTellsAsToday() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = world.check()
        // never seeded
        world.find(1, 4, at: 100)
        await daily(world, check)
        #expect(world.requests.value.count == 1)
        // another server
        world.setAddress("https://otro.example:4567")
        world.find(1, 5, at: 5000)
        await daily(world, check)
        #expect(world.requests.value.count == 2)
        // an older copy of it
        world.backend.change { $0.chapters.removeAll { $0.id == 1005 } }
        world.find(1, 6, at: 2000)
        await daily(world, check)
        #expect(world.requests.value.count == 3)
        // and then the check answers for it
        world.find(1, 7, at: 2100)
        await daily(world, check)
        #expect(world.requests.value.count == 4)
        #expect(world.requests.value.last?.identifier == "newChapters.\(world.sourceKey).1.1007")
        await world.close()
    }

    @Test func whenItsCheckFailsItTellsAsToday() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.backend.change { $0.newsIsDown = true }
        world.find(1, 4, at: 100)
        await daily(world, check)
        #expect(world.notified == ["Serie 1"])
        // the check tells it again when it can: the same notice, not another one
        world.backend.change { $0.newsIsDown = false }
        await check.run(.background)
        #expect(Set(world.requests.value.map(\.identifier)).count == 1)
        await world.close()
    }

    /// Seen with the app open, not read yet: the daily refresh reads it and says nothing.
    @Test func inFrontItNeitherAsksNorTells() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        await daily(world, check, inBackground: false)
        #expect(world.questions < 1)
        #expect(world.requests.value.count < 1)
        #expect(await world.stored(1).first == "1004")
        world.find(1, 5, at: 200)
        await daily(world, check)
        #expect(world.requests.value.count == 1)
        await world.close()
    }

    // MARK: 12

    /// The refresh is reading a series, and the check has to read it too: one after the other.
    @Test func theCheckDuringARefresh() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.backend.change { $0.holdsSeries = [1, 2] }
        let refresh = Task { await daily(world, check, inBackground: false) }
        #expect(try await eventually { world.seriesRead.count == 1 })
        let run = Task { await check.run(.background) }
        #expect(try await eventually { world.notified == ["Serie 1"] }) // without waiting for it
        try await Task.sleep(for: .milliseconds(200))
        #expect(world.seriesRead.count == 1)
        world.backend.change { $0.holdsSeries = [] }
        _ = await (refresh.value, run.value)
        #expect(world.server.maxInFlight("GetMangaUpdate") == 1)
        #expect(await world.store.repos.mangaUpdates.recent(limit: 10, offset: 0).count == 1)
        await world.close()
    }

    @Test func aRefreshDuringTheCheck() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.backend.change { $0.holdsSeries = [1] }
        let run = Task { await check.run(.background) }
        #expect(try await eventually { world.seriesRead == [1] })
        let refresh = Task { await daily(world, check, inBackground: false) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(world.seriesRead == [1])
        world.backend.change { $0.holdsSeries = [] }
        _ = await (refresh.value, run.value)
        #expect(world.server.maxInFlight("GetMangaUpdate") == 1)
        #expect(world.seriesRead.sorted() == [1, 1, 2])
        #expect(await world.store.repos.mangaUpdates.recent(limit: 10, offset: 0).count == 1)
        await world.close()
    }
}
