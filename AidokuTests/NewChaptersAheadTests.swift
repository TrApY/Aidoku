//
//  NewChaptersAheadTests.swift
//  AidokuTests
//
//  SUWA-50 R1: what the background check writes gets its download ahead when the app comes back or in the daily refresh
//  (C1), and two runs at once read each series, and count its failure, once (C5).
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

struct NewChaptersAheadTests {
    /// Chapter 4 of the first series found and written by the task.
    private func written(series: Int = 1) async throws -> (NewChaptersWorld, NewChaptersCheck) {
        let world = try await NewChaptersWorld(series: series)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        await check.run(.background)
        try #require(await world.stored(1).first == "1004")
        #expect(world.ahead.value == []) // not in the background
        return (world, check)
    }

    // MARK: C1

    @Test(arguments: [NewChaptersTrigger.opening, .daily], [false, true])
    func whatTheTaskWroteIsDownloadedAheadNextTime(trigger: NewChaptersTrigger, closed: Bool) async throws {
        var (world, check) = try await written(series: 2)
        #expect(world.state?.ahead == [1])
        if closed { check = world.check() }
        world.time.change { $0 += 301 }
        await check.run(trigger)
        #expect(world.ahead.value == ["1"])
        #expect(world.aheadWhileAsking.value == [[1]]) // forgotten afterwards, not before
        #expect(world.state?.ahead == [])
        await check.run(trigger)
        #expect(world.ahead.value == ["1"])
        await world.close()
    }

    /// Neither the five minutes nor a server that is down hold it.
    @Test(arguments: [false, true])
    func itDoesNotNeedTheRequest(serverIsDown: Bool) async throws {
        let (world, check) = try await written()
        world.forget()
        if serverIsDown {
            world.backend.change { $0.isDown = true }
            world.time.change { $0 += 301 }
        }
        await check.run(.opening)
        #expect(world.questions == (serverIsDown ? 1 : 0))
        #expect(world.ahead.value == ["1"])
        await world.close()
    }

    @Test func withTheReaderOpenItWaits() async throws {
        let (world, check) = try await written()
        world.readerIsOpen.value = true
        await check.run(.opening)
        #expect(world.ahead.value == [])
        #expect(world.state?.ahead == [1])
        world.readerIsOpen.value = false
        await check.run(.opening)
        #expect(world.ahead.value == ["1"])
        await world.close()
    }

    @Test func aSeriesOutOfTheLibraryIsForgotten() async throws {
        let (world, check) = try await written()
        #expect(world.state?.ahead == [1])
        await world.store.repos.library.remove(world.identifier(1))
        await check.run(.opening)
        #expect(world.ahead.value == [])
        #expect(world.state?.ahead == [])
        await world.close()
    }

    @Test func anotherServerForgetsThemAndARestoredOneDoesNot() async throws {
        let (world, check) = try await written(series: 2)
        // an older copy of the same server: it is seeded again
        world.backend.change { $0.chapters.removeAll { $0.fetchedAt > NewChaptersWorld.start } }
        await check.run(.background)
        try #require(world.state.map { $0.mark < NewChaptersWorld.start } == true)
        #expect(world.state?.ahead == [1])
        world.setAddress("https://otro.example:4567")
        await check.run(.background)
        #expect(world.state?.address.contains("otro.example") == true)
        #expect(world.state?.ahead == [])
        await world.close()
    }

    @Test func aStateSavedBeforeHasNone() throws {
        let old = #"{"address":"https://a","mark":7,"seen":{"1":7},"known":[1,2],"pending":{"2":{"reason":"news","stamp":7,"failures":1}}}"#
        let state = try? JSONDecoder().decode(NewChaptersState.self, from: Data(old.utf8))
        #expect(state == .init(address: "https://a", mark: 7, seen: [1: 7], known: [1, 2], pending: [2: .init(reason: .news, stamp: 7, failures: 1)]))
        var new = try #require(state ?? .init(address: "https://a", mark: 7))
        new.ahead = [3]
        #expect(try JSONDecoder().decode(NewChaptersState.self, from: JSONEncoder().encode(new)) == new)
    }

    // MARK: C5

    /// Series 1 waits, with one failure, and does not answer yet.
    private func broken() async throws -> (NewChaptersWorld, NewChaptersCheck) {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.backend.change { $0.broken = [1] }
        world.find(1, 4, at: 100)
        await check.run(.background)
        try #require(world.state?.pending[1]?.failures == 1)
        world.forget()
        world.backend.change { $0.holdsSeries = [1] }
        return (world, check)
    }

    /// The app comes back and the library appears.
    @Test func twoOpeningsAtOnceSpendOneFailure() async throws {
        let (world, check) = try await broken()
        async let one = check.run(.opening)
        async let two = check.run(.opening)
        #expect(try await eventually { world.openings.value == 2 && world.seriesRead == [1] })
        world.backend.change { $0.holdsSeries = [] }
        _ = await (one, two)
        #expect(world.state?.pending[1]?.failures == 2)
        #expect(world.seriesRead == [1])
        // the next time it is tried again
        await check.run(.opening)
        #expect(world.state?.pending[1]?.failures == 3)
        await world.close()
    }

    /// The task cut while it waits for an opening: it ends at once, and the opening goes on.
    @Test func cancellingTheOneThatWaitsLeavesTheOther() async throws {
        let (world, check) = try await broken()
        let opening = Task { await check.run(.opening) }
        #expect(try await eventually { world.seriesRead == [1] })
        let asked = world.questions
        let ended = Box(false)
        let task = Task {
            await check.run(.background)
            ended.value = true
        }
        #expect(try await eventually { world.questions == asked + 1 })
        task.cancel()
        #expect(try await eventually { ended.value }) // it does not wait for the series that does not answer
        #expect(world.seriesRead == [1])
        world.backend.change { $0.holdsSeries = []; $0.broken = [] }
        _ = await opening.value
        #expect(await world.stored(1).first == "1004")
        #expect(world.state?.pending == [:])
        await world.close()
    }

    /// The app comes back while the task reads: what it writes gets its download ahead in that same opening.
    @Test func anOpeningThatWaitsForTheTaskAsksForWhatItWrote() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.backend.change { $0.holdsSeries = [1] }
        let task = Task { await check.run(.background) }
        #expect(try await eventually { world.seriesRead == [1] })
        let opening = Task { await check.run(.opening) }
        #expect(try await eventually { world.openings.value == 1 })
        world.backend.change { $0.holdsSeries = [] }
        _ = await (task.value, opening.value)
        #expect(world.seriesRead == [1])
        #expect(world.ahead.value == ["1"])
        #expect(world.state?.ahead == [])
        await world.close()
    }

    /// SUWA-50 R2, G1: the daily refresh asks with `libraryWrites` taken, which is what an opening that reads waits for.
    @Test func theDailyRefreshDoesNotWaitForAnOpeningThatWaitsForIt() async throws {
        let (world, check) = try await written(series: 2)
        world.backend.change { $0.broken = [2] }
        world.find(2, 4, at: 200)
        await check.run(.background)
        try #require(world.state?.pending[2] != nil && world.state?.ahead == [1])
        world.backend.change { $0.broken = [] }
        let (openingEnded, dailyEnded) = (Box(false), Box(false))
        let asked = world.sourcesAsked.value
        try await world.writes.run { () async throws -> Void in
            Task {
                await check.run(.opening)
                openingEnded.value = true
            }
            // it has the turn, and stops until it can write
            let stopped = try await eventually { world.sourcesAsked.value == asked + 1 }
            #expect(stopped)
            Task {
                await check.run(.daily)
                dailyEnded.value = true
            }
            let ended = try await eventually { dailyEnded.value }
            #expect(ended)
            #expect(world.ahead.value == ["1"])
            #expect(!openingEnded.value)
        }
        #expect(try await eventually { openingEnded.value })
        #expect(await world.stored(2).first == "2004")
        #expect(world.ahead.value == ["1", "2"])
        #expect(world.state?.pending == [:])
        #expect(world.state?.ahead == [])
        await world.close()
    }

    // MARK: SUWA-50 R2, G2

    /// Opened away from home with «download only on Wi-Fi»: it is asked for once back, not forgotten.
    @Test(arguments: [NewChaptersTrigger.opening, .daily])
    func whatTheNetworkDoesNotLetDownloadWaits(trigger: NewChaptersTrigger) async throws {
        let (world, check) = try await written()
        world.downloadsOnlyOnWifi.value = true
        world.network.value = .cellular
        await check.run(trigger)
        #expect(world.ahead.value == [])
        #expect(world.state?.ahead == [1])
        world.network.value = .wifi
        await check.run(trigger)
        await check.run(trigger)
        #expect(world.ahead.value == ["1"])
        #expect(world.state?.ahead == [])
        await world.close()
    }

    /// Nor is what the opening itself reads again with cellular data; and one out of the library does not stay forever.
    @Test func whatIsReadWithCellularWaitsTooWhileItIsInTheLibrary() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.downloadsOnlyOnWifi.value = true
        world.network.value = .cellular
        world.time.change { $0 += 301 }
        world.find(1, 4, at: 100)
        await check.run(.opening)
        #expect(await world.stored(1).first == "1004")
        #expect(world.ahead.value == [])
        #expect(world.state?.ahead == [1])
        await world.store.repos.library.remove(world.identifier(1))
        await check.run(.opening)
        #expect(world.ahead.value == [])
        #expect(world.state?.ahead == [])
        await world.close()
    }

    // MARK: SUWA-50 R3, K3

    /// The Wi-Fi is lost while it is being asked for: what is asked for with cellular data queues nothing.
    @Test(arguments: [NewChaptersTrigger.opening, .daily])
    func whatLosesTheWifiWhileItIsAskedForWaits(trigger: NewChaptersTrigger) async throws {
        let (world, check) = try await written()
        world.downloadsOnlyOnWifi.value = true
        world.whileAsking.value = { [network = world.network] in network.value = .cellular }
        await check.run(trigger)
        #expect(world.ahead.value == ["1"])
        #expect(world.state?.ahead == [1])
        world.whileAsking.value = nil
        world.network.value = .wifi
        await check.run(trigger)
        await check.run(trigger)
        #expect(world.ahead.value == ["1", "1"])
        #expect(world.state?.ahead == [])
        await world.close()
    }
}
