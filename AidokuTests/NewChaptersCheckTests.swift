//
//  NewChaptersCheckTests.swift
//  AidokuTests
//
//  SUWA-50 D10-D14, D21: what the check asks, what it tells about and what it reads again. In every pass with
//  something that must not be told there is also something that must.
//

import AidokuRunner
import Foundation
import Testing
import UserNotifications

@testable import Aidoku

struct NewChaptersCheckTests {
    // MARK: 1

    @Test func oneRequestAndOnlyTheSeriesWithNews() async throws {
        let world = try await NewChaptersWorld(series: 36)
        // never fetched by the server from its website: reading it must not make the server do it
        world.backend.change { $0.initialized.remove(2) }
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.find(2, 4, at: 200)
        await check.run(.background)
        #expect(world.questions == 1)
        #expect(world.seriesRead.sorted() == [1, 2])
        #expect(world.mutations < 1)
        #expect(world.notified == ["Serie 1", "Serie 2"])
        #expect(await world.stored(1) == ["1004", "1003", "1002", "1001"])
        #expect(await world.stored(2).first == "2004")
        #expect(world.state?.mark == NewChaptersWorld.start + 200)
        #expect(world.state?.pending == [:])
        #expect(world.libraryChanges.value == 1)
        #expect(world.ahead.value == []) // only when the app comes back or in the daily refresh
        await world.close()
    }

    // MARK: 2

    @Test func theFirstTimeNothingIsNews() async throws {
        let world = try await NewChaptersWorld(series: 2)
        world.find(1, 4, at: -10) // inside the margin
        let check = world.check()
        await check.run(.background)
        #expect(world.notified == [])
        #expect(world.state?.mark == NewChaptersWorld.start - 10)
        #expect(world.state?.known == [1, 2])
        #expect(await world.stored(1).first == "1004") // but it is read
        await check.run(.background)
        #expect(world.notified == [])
        world.find(1, 5, at: 50)
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        // and what was looked at outlives the app
        await world.check().run(.background)
        #expect(world.requests.value.count == 1)
        await world.close()
    }

    // MARK: 3

    @Test func aChapterThatShowsUpLateIsToldOnce() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.find(1, 4, at: 1000)
        await check.run(.background)
        world.find(2, 4, at: 700) // saved after a later one
        await check.run(.background)
        #expect(world.notified == ["Serie 1", "Serie 2"])
        await check.run(.background)
        await check.run(.background)
        #expect(world.requests.value.count == 2)
        #expect(world.state?.mark == NewChaptersWorld.start + 1000)
        // what falls out of the margin is forgotten
        world.find(1, 5, at: 5000)
        await check.run(.background)
        #expect(world.state?.seen == [1005: NewChaptersWorld.start + 5000])
        await world.close()
    }

    // MARK: 4

    @Test func aSeriesThatCannotBeReadIsToldAndWaits() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.backend.change { $0.broken = [1] }
        world.find(1, 4, at: 100)
        world.find(2, 4, at: 100)
        await check.run(.background)
        #expect(world.notified == ["Serie 1", "Serie 2"])
        #expect(world.state?.mark == NewChaptersWorld.start + 100)
        #expect(world.state?.pending.keys.sorted() == [1])
        #expect(world.state?.pending[1]?.reason == .news)
        world.backend.change { $0.broken = [] }
        await check.run(.background)
        #expect(await world.stored(1).first == "1004")
        #expect(world.state?.pending == [:])
        #expect(world.requests.value.count == 2)
        await world.close()
    }

    @Test func afterFiveFailuresItIsNoLongerTried() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.backend.change { $0.broken = [1] }
        world.find(1, 4, at: 100)
        for time in 1...4 {
            await check.run(.background)
            #expect(world.state?.pending[1]?.failures == time)
        }
        await check.run(.background)
        #expect(world.state?.pending == [:])
        #expect(world.seriesRead.count == 5)
        await check.run(.background)
        #expect(world.seriesRead.count == 5)
        await world.close()
    }

    @Test func aSourceThatHasNotLoadedIsNotAFailure() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.sourcesLoaded.value = false
        world.find(1, 4, at: 100)
        for _ in 0..<6 { await check.run(.background) }
        #expect(world.notified == ["Serie 1"])
        #expect(world.state?.pending[1]?.failures == 0)
        world.sourcesLoaded.value = true
        await check.run(.background)
        #expect(await world.stored(1).first == "1004")
        await world.close()
    }

    // MARK: 5

    @Test(arguments: [false, true])
    func aSeriesTakenOutOfTheServerAndPutBackIsStillKnown(checkedWhileOut: Bool) async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.backend.change { $0.library.remove(1) }
        if checkedWhileOut {
            await check.run(.background)
            #expect(world.notified == [])
        }
        world.backend.change { $0.library.insert(1) }
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        await world.close()
    }

    // MARK: 6

    @Test func whatWasReadIsNotTold() async throws {
        let world = try await NewChaptersWorld(series: 6)
        let check = await world.seeded()
        // 1: already in the app, by iCloud, unread: told
        world.find(1, 4, at: 100)
        let manga = AidokuRunner.Manga(sourceKey: world.sourceKey, key: "1", title: "Serie 1")
        let read = try await world.source().getMangaUpdate(manga: manga, needsDetails: false, needsChapters: true)
        _ = await world.store.repos.library.refresh(manga.identifier, with: read, updateMetadata: false)
        try #require(await world.stored(1).first == "1004")
        // 2: read in the app
        world.find(2, 4, at: 100)
        await world.store.repos.history.markCompleted([world.chapter(2004, of: 2)], date: .now)
        // 3: another one with the same number read in the app
        await world.store.repos.history.markCompleted([world.chapter(3003, of: 3)], date: .now)
        world.find(3, 3, at: 100, id: 3999)
        // 4: two without number, one of them read
        world.find(4, -1, at: 100, read: true, id: 4998)
        world.find(4, -1, at: 100, id: 4999)
        // 5: read on the server
        world.find(5, 4, at: 100, read: true)
        // 6: another one with the same number read on the server
        world.find(6, 4, at: 100, read: true)
        world.find(6, 4, at: 100, id: 6999)
        await check.run(.background)
        #expect(world.notified == ["Serie 1", "Serie 4"])
        let body = NSLocalizedString("1_NEW_CHAPTER_AVAILABLE")
        #expect(world.requests.value.map(\.content.body) == [body, body])
        await world.close()
    }

    // MARK: 7

    @Test func onlyTheNormalOneIsTold() async throws {
        let world = try await NewChaptersWorld(series: 3)
        await world.add(4, status: .completed)
        await world.add(5)
        world.skipOptions.value = ["completed"]
        world.excluded.value = ["Fuera"]
        await world.store.repos.categories.create(title: "Fuera")
        await world.store.repos.categories.assign([world.identifier(5)], add: ["Fuera"])
        await world.store.seed.setManga(world.identifier(3), MangaSeed(scanlators: ["Olympus"], title: "Serie 3"))
        let check = await world.seeded()
        await world.add(9, count: 400, at: 50) // just migrated to
        for manga in [1, 4, 5] { world.find(manga, 4, at: 100) }
        world.find(3, 4, at: 100, scanlator: "Otro")
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        // the 400 are not news, the 401 is
        world.find(9, 401, at: 110)
        world.find(3, 5, at: 110)
        await check.run(.background)
        #expect(world.notified == ["Serie 1", "Serie 3", "Serie 9"])
        await world.close()
    }

    // MARK: 8

    @Test func anotherServerStartsAgain() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.setAddress("https://otro.example:4567")
        world.find(1, 4, at: 100)
        await check.run(.background)
        #expect(world.notified == [])
        world.find(1, 5, at: 200)
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        await world.close()
    }

    @Test func aRestoredServerStartsAgainAndKeepsWhatWaited() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.sourcesLoaded.value = false
        world.find(1, 4, at: 5000)
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        // back to an older copy, with a chapter the app had not seen
        world.backend.change { $0.chapters.removeAll { $0.fetchedAt > NewChaptersWorld.start } }
        world.find(2, 4, at: 1000)
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        #expect(world.state?.mark == NewChaptersWorld.start + 1000)
        #expect(world.state?.pending[1]?.reason == .news) // never downgraded
        world.find(2, 5, at: 1100)
        await check.run(.background)
        #expect(world.notified == ["Serie 1", "Serie 2"])
        await world.close()
    }

    @Test func aChapterTakenOutOfASeriesDoesNotStartAgain() async throws {
        let world = try await NewChaptersWorld(series: 2)
        world.find(99, 1, at: 100) // out of the library: the newest of the server
        let check = await world.seeded()
        let last = world.find(1, 4, at: 100)
        await check.run(.background)
        world.backend.change { $0.chapters.removeAll { $0.id == last } }
        world.find(2, 4, at: 50)
        await check.run(.background)
        #expect(world.notified == ["Serie 1", "Serie 2"])
        #expect(world.questions == 2)
        await world.close()
    }

    // MARK: 10, D20

    @Test func withoutAnAnswerNothingChanges() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        let before = world.state
        world.find(1, 4, at: 100)
        world.backend.change { $0.isDown = true }
        await check.run(.background)
        #expect(world.state == before && before != nil)
        #expect(world.notified == [])
        // cut while it asks
        world.backend.change { $0.isDown = false; $0.holdsNews = true }
        let asked = world.questions
        let run = Task { await check.run(.background) }
        #expect(try await eventually { world.questions == asked + 1 })
        run.cancel()
        _ = await run.value
        #expect(world.state == before)
        #expect(world.notified == [])
        world.backend.change { $0.holdsNews = false }
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        await world.close()
    }

    // MARK: 12

    @Test func theNoticeDoesNotWaitForALibraryRefresh() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        let refreshing = Box(true)
        let refresh = Task { [writes = world.writes] in
            try await writes.run { while refreshing.value { try await Task.sleep(for: .milliseconds(5)) } }
        }
        try await Task.sleep(for: .milliseconds(50))
        let run = Task { await check.run(.background) }
        #expect(try await eventually { world.notified == ["Serie 1"] })
        #expect(world.seriesRead == [])
        #expect(world.state?.pending[1] != nil) // saved before reading
        refreshing.value = false
        _ = await run.value
        try await refresh.value
        #expect(await world.stored(1).first == "1004")
        await world.close()
    }

    @Test func twoChecksAtOnceTellAndWriteOnce() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        async let one = check.run(.background)
        async let two = check.run(.background)
        _ = await (one, two)
        #expect(world.requests.value.count == 1)
        #expect(await world.store.repos.mangaUpdates.recent(limit: 10, offset: 0).count == 1)
        await world.close()
    }

    // MARK: 14

    @Test func whichSeriesAreReadAgainWithEachNetwork() {
        func may(
            _ reason: NewChaptersState.Reason, _ trigger: NewChaptersTrigger, _ network: NetworkDataType = .cellular, onlyOnWifi: Bool = true,
            _ cellular: RereadOnCellular = .whenOpeningApp
        ) -> Bool {
            NewChaptersRule.mayReread(reason, trigger: trigger, network: network, onlyOnWifi: onlyOnWifi, cellular: cellular)
        }
        #expect(may(.news, .opening))
        #expect(!may(.seeded, .opening))
        #expect(!may(.news, .background) && !may(.seeded, .background))
        #expect(!may(.news, .opening, .cellular, .never) && !may(.seeded, .opening, .cellular, .never))
        for cellular in RereadOnCellular.allCases {
            for reason in [NewChaptersState.Reason.news, .seeded] {
                for trigger in [NewChaptersTrigger.background, .opening] {
                    #expect(may(reason, trigger, .wifi, cellular))
                    #expect(may(reason, trigger, .cellular, onlyOnWifi: false, cellular))
                }
            }
        }
    }

    @Test func withCellularItTellsAndWaitsForWifi() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.network.value = .cellular
        world.find(1, 4, at: 100)
        for _ in 0..<6 { await check.run(.background) }
        #expect(world.notified == ["Serie 1"])
        #expect(world.seriesRead == [])
        #expect(world.state?.pending[1] == .init(reason: .news, stamp: NewChaptersWorld.start + 100, failures: 0))
        world.network.value = .wifi
        await check.run(.background)
        #expect(world.seriesRead == [1])
        // and with the setting off, any network
        world.network.value = .cellular
        world.onlyOnWifi.value = false
        world.find(1, 5, at: 200)
        await check.run(.background)
        #expect(await world.stored(1).first == "1005")
        await world.close()
    }
}
