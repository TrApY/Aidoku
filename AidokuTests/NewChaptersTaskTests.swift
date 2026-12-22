//
//  NewChaptersTaskTests.swift
//  AidokuTests
//
//  SUWA-50 D15: the background task. iOS never runs it in the simulator: what it calls is tested with a task of the
//  test's own.
//

import AidokuRunner
import Foundation
import Testing

@testable import Aidoku

private final class FakeTask: NewChaptersBackgroundTask, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?
    private var results: [Bool] = []

    var expirationHandler: (() -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }
    var completions: [Bool] { lock.withLock { results } }

    func setTaskCompleted(success: Bool) { lock.withLock { results.append(success) } }
}

struct NewChaptersTaskTests {
    /// Whether the work ends by itself (waiting for it without a limit, one that is not cut would hang the test).
    private func ends(_ work: Task<Void, Never>) async throws -> Bool {
        let ended = Box(false)
        Task {
            await work.value
            ended.value = true
        }
        return try await eventually { ended.value }
    }

    // MARK: 10

    @Test func itTellsReadsAndCompletesOnce() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        let task = FakeTask()
        await check.handle(task).value
        #expect(world.notified == ["Serie 1"])
        #expect(await world.stored(1).first == "1004")
        #expect(task.completions == [true])
        #expect(task.expirationHandler == nil)
        await world.close()
    }

    @Test(arguments: [false, true])
    func cutWhileReadingWhatWasToldStaysTold(byTheLimit: Bool) async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.find(1, 4, at: 100)
        world.find(2, 4, at: 100)
        world.backend.change { $0.holdsSeries = [2] }
        let task = FakeTask()
        let work = check.handle(task)
        #expect(try await eventually { world.seriesRead == [1, 2] })
        #expect(task.completions == [])
        if byTheLimit {
            world.limitReached.value = true
        } else {
            task.expirationHandler?()
        }
        #expect(try await ends(work))
        #expect(try await eventually { task.completions == [false] })
        #expect(world.notified == ["Serie 1", "Serie 2"])
        #expect(world.state?.mark == NewChaptersWorld.start + 100)
        #expect(world.state?.pending == [2: .init(reason: .news, stamp: NewChaptersWorld.start + 100, failures: 0)])
        #expect(await world.stored(2).first == "2003")
        // the next one, in another launch, does what was left without telling it again
        world.backend.change { $0.holdsSeries = [] }
        await world.check().run(.background)
        #expect(await world.stored(2).first == "2004")
        #expect(world.requests.value.count == 2)
        #expect(task.completions == [false])
        await world.close()
    }

    @Test func cutWhileAskingNothingChanges() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        let before = world.state
        world.find(1, 4, at: 100)
        world.backend.change { $0.holdsNews = true }
        let task = FakeTask()
        let work = check.handle(task)
        #expect(try await eventually { world.questions == 1 })
        task.expirationHandler?()
        #expect(try await ends(work))
        #expect(task.completions == [false])
        #expect(world.state == before)
        #expect(world.notified == [])
        world.backend.change { $0.holdsNews = false }
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        await world.close()
    }

    /// The expiry and the end at the same time, in any order: completed once.
    @Test func theRaceOfTheExpiry() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        for time in 0..<20 {
            let task = FakeTask()
            let work = check.handle(task)
            let expire = task.expirationHandler
            if time.isMultiple(of: 2) { await work.value } else { try await Task.sleep(for: .milliseconds(time)) }
            expire?()
            await work.value
            #expect(task.completions.count == 1)
        }
        await world.close()
    }

    // MARK: 13

    @Test func itIsAskedForOnlyWithTheNotificationsOn() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.notificationsOn.value = false
        check.schedule()
        #expect(world.submitted.value == [])
        #expect(world.cancelled.value == 1)
        world.notificationsOn.value = true
        check.schedule()
        #expect(world.submitted.value == [world.time.value.addingTimeInterval(3600)])
        // each run asks for the next one before anything else
        world.backend.change { $0.holdsNews = true }
        let work = check.handle(FakeTask())
        #expect(world.submitted.value.count == 2)
        world.backend.change { $0.holdsNews = false }
        await work.value
        // turned off with one already asked for
        world.notificationsOn.value = false
        let asked = world.questions
        world.find(1, 4, at: 100)
        await check.handle(FakeTask()).value
        #expect(world.questions == asked)
        #expect(world.submitted.value.count == 2)
        #expect(world.notified == [])
        await world.close()
    }

    /// iOS refuses (and crashes on) a task that is not in the Info.plist.
    @Test func theTaskIsDeclared() {
        let declared = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        #expect(declared?.contains(NewChaptersCheck.taskIdentifier) == true)
        #expect((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("fetch") == true)
    }
}
