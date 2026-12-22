//
//  NewChaptersOpeningTests.swift
//  AidokuTests
//
//  SUWA-50 D16, D19, D21: coming back to the app and the library appearing bring it up to date, without a notice.
//

import AidokuRunner
import Foundation
import Testing
import UIKit

@testable import Aidoku

struct NewChaptersOpeningTests {
    // MARK: 9

    @Test func comingBackUpdatesWithoutTelling() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.time.change { $0 += 301 }
        world.find(1, 4, at: 100)
        await check.run(.opening)
        #expect(world.questions == 1)
        #expect(await world.stored(1).first == "1004")
        #expect(world.libraryChanges.value == 1)
        #expect(world.ahead.value == ["1"])
        #expect(world.notified == [])
        // nor does the task after it; with something else, it does
        await check.run(.background)
        #expect(world.notified == [])
        world.find(2, 4, at: 200)
        await check.run(.background)
        #expect(world.notified == ["Serie 2"])
        // nothing new: nothing is drawn again
        world.forget()
        world.time.change { $0 += 301 }
        await check.run(.opening)
        #expect(world.questions == 1)
        #expect(world.libraryChanges.value < 1)
        await world.close()
    }

    @Test func theFiveMinutesOnlyHoldTheRequest() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.time.change { $0 += 301 }
        world.backend.change { $0.broken = [1] }
        world.find(1, 4, at: 100)
        await check.run(.opening)
        #expect(await world.stored(1).first == "1003")
        world.backend.change { $0.broken = [] }
        world.time.change { $0 += 299 }
        await check.run(.opening)
        #expect(world.questions == 1)
        #expect(await world.stored(1).first == "1004") // what waited is read anyway
        world.time.change { $0 += 1 }
        await check.run(.opening)
        #expect(world.questions == 2)
        // also after a check of the task
        await check.run(.background)
        await check.run(.opening)
        #expect(world.questions == 3)
        await world.close()
    }

    /// Without the request, a server that doesn't answer is not a failure of the series.
    @Test func withTheServerDownWhatWaitsIsNotSpent() async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = await world.seeded()
        world.time.change { $0 += 301 }
        world.backend.change { $0.broken = [1, 2] }
        world.find(1, 4, at: 100)
        world.find(2, 4, at: 100)
        await check.run(.opening)
        world.backend.change { $0.isDown = true }
        for _ in 0..<8 { await check.run(.opening) }
        #expect(world.state?.pending.mapValues(\.failures) == [1: 1, 2: 1])
        await world.close()
    }

    @Test func withTheReaderOpenItWaitsForTheLibrary() async throws {
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.time.change { $0 += 301 }
        world.find(1, 4, at: 100)
        world.readerIsOpen.value = true
        await check.run(.opening)
        #expect(world.questions < 1)
        world.readerIsOpen.value = false
        await check.run(.opening) // the library appears
        #expect(world.questions == 1)
        #expect(await world.stored(1).first == "1004")
        await world.close()
    }

    @MainActor @Test(.ownWindow) func aReaderInFrontIsKnown() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let manga = AidokuRunner.Manga(sourceKey: "s50.lector", key: "m", title: "Lector")
        let reader = ReaderViewController(source: nil, manga: manga, chapter: .init(key: "c", chapterNumber: 1))
        #expect(!reader.isInFront)
        let navigation = ReaderNavigationController(readerViewController: reader)
        navigation.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { done in root.present(navigation, animated: false) { done.resume() } }
        #expect(reader.isInFront)
        #expect(ReaderViewController.isAnyOpen)
        reader.presentedViewController?.dismiss(animated: false)
        await withCheckedContinuation { done in root.dismiss(animated: false) { done.resume() } }
        #expect(try await eventually { !reader.isInFront })
        window.isHidden = true
        previous?.makeKeyAndVisible()
    }

    /// SUWA-50 R1, C9: the two places that call it.
    @MainActor @Test(.ownWindow) func theAppComingBackAndTheLibraryAppearingAsk() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let world = try await NewChaptersWorld(series: 1)
        let check = await world.seeded()
        world.time.change { $0 += 301 }
        world.find(1, 4, at: 100)
        let delegate = SceneDelegate()
        delegate.newChapters = check
        delegate.sceneWillEnterForeground(scene)
        #expect(try await eventually { await world.stored(1).first == "1004" })
        #expect(world.questions == 1)

        world.time.change { $0 += 301 }
        world.find(1, 5, at: 200)
        let library = LibraryViewController()
        library.newChapters = check
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UINavigationController(rootViewController: library)
        window.makeKeyAndVisible()
        #expect(try await eventually { await world.stored(1).first == "1005" })
        #expect(world.questions == 2)
        window.isHidden = true
        previous?.makeKeyAndVisible()
        await world.close()
    }

    /// SUWA-50 R2, G3: leaving the app asks the system for the next check.
    @MainActor @Test func leavingTheAppAsksForTheTask() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let world = try await NewChaptersWorld()
        let delegate = SceneDelegate()
        delegate.newChapters = world.check()
        delegate.sceneDidEnterBackground(scene)
        delegate.contentHideView.removeFromSuperview()
        #expect(world.submitted.value == [world.time.value.addingTimeInterval(3600)])
        await world.close()
    }

    // MARK: 14

    @Test(arguments: [RereadOnCellular.whenOpeningApp, .never])
    func withCellular(cellular: RereadOnCellular) async throws {
        let world = try await NewChaptersWorld(series: 2)
        let check = world.check(cellular: cellular)
        world.network.value = .cellular
        await check.run(.background) // seeded, and nothing read: the two wait
        world.forget()
        world.find(1, 4, at: 100)
        await check.run(.background)
        #expect(world.notified == ["Serie 1"])
        #expect(world.seriesRead == [])
        world.time.change { $0 += 301 }
        await check.run(.opening)
        #expect(world.seriesRead == (cellular == .never ? [] : [1]))
        #expect(world.state?.pending[2]?.reason == .seeded)
        world.network.value = .wifi
        await check.run(.opening)
        #expect(world.seriesRead.sorted() == [1, 2])
        #expect(world.state?.pending == [:])
        await world.close()
    }

    // MARK: D19

    @Test(arguments: ["es", "en"])
    func theSettingSaysWhatItDoes(language: String) throws {
        let bundle = try #require(Bundle(path: Bundle.main.path(forResource: language, ofType: "lproj") ?? ""))
        let text = bundle.localizedString(forKey: "NEW_CHAPTER_NOTIFICATIONS_TEXT", value: "", table: nil)
        #expect(text == [
            "es": "Avisa cuando el servidor encuentra capítulos nuevos, aunque no abras la app. iOS decide cada cuánto comprobarlo.",
            "en": "Notifies you when the server finds new chapters, even if you don't open the app. iOS decides how often to check."
        ][language])
    }
}
