//
//  ReaderLateChapterTests.swift
//  AidokuTests
//
//  SUWA-49 R1: a chapter whose pages come after another one was opened shows none of them (C6), and going into the next
//  or the previous chapter in the paged text reader never waits (C8).
//

import AidokuRunner
import Foundation
import Testing
import UIKit

@testable import Aidoku

/// What a reader asks and tells, without the screen around it.
@MainActor private final class ReaderHolder: @MainActor ReaderHoldingDelegate {
    var next: AidokuRunner.Chapter?
    var previous: AidokuRunner.Chapter?
    private(set) var opened: [String] = []
    /// The chapters of each group of pages it was given.
    private(set) var shown: [[String]] = []
    private(set) var page = 0

    var barsHidden: Bool { false }
    let appActivity = ReaderAppActivity(center: NotificationCenter(), active: true)

    func hideBars() {}
    func getNextChapter() -> AidokuRunner.Chapter? { next }
    func getPreviousChapter() -> AidokuRunner.Chapter? { previous }
    func setChapter(_ chapter: AidokuRunner.Chapter) { opened.append(chapter.key) }
    func setCurrentPage(_ page: Int, position: Double?) { self.page = page }
    func setCurrentPages(_ pages: ClosedRange<Int>) {}
    func setPages(_ pages: [Aidoku.Page]) { shown.append(Set(pages.map(\.chapterId)).sorted()) }
    func displayPage(_ page: Int) {}
    func setSliderOffset(_ offset: CGFloat) {}
    func setCompleted() -> Bool { false }
}

@MainActor @Suite(.serialized) struct ReaderLateChapterTests {
    private let manga = AidokuRunner.Manga(sourceKey: "s49.lector", key: "m", title: "Tarde")
    private let a = AidokuRunner.Chapter(key: "a", chapterNumber: 1)
    private let b = AidokuRunner.Chapter(key: "b", chapterNumber: 2)
    private let c = AidokuRunner.Chapter(key: "c", chapterNumber: 3)

    private func runner(isText: Bool = false, length: Int = 1) throws -> ReaderTestRunner {
        let url = try #require(URL(string: "https://example.invalid/1.jpg"))
        return ReaderTestRunner(isText: isText, length: length) { _, _ in [url] }
    }

    // MARK: C6

    /// `late`: b comes once c is there; if not, before it.
    @Test(arguments: [false, true], [false, true])
    func thePagesOfEachChapterKeepItsName(webtoon: Bool, late: Bool) async throws {
        let runner = try runner()
        let source = runner.source(manga.sourceKey)
        let model = webtoon ? ReaderWebtoonViewModel(source: source, manga: manga) : ReaderPagedViewModel(source: source, manga: manga)
        await model.loadPages(chapter: a)
        #expect(model.pages.map(\.chapterId) == ["a"])

        runner.held.value = ["b", "c"]
        let (b, c) = (b, c)
        let slow = Task { await model.loadPages(chapter: b) }
        #expect(try await eventually { runner.count("b") == 1 })
        let last = Task { await model.loadPages(chapter: c) }
        #expect(try await eventually { runner.count("c") == 1 })
        if late {
            runner.held.value = ["b"]
            #expect(await last.value)
        }
        runner.held.value.remove("b")
        #expect(await !slow.value)
        runner.held.value = []
        #expect(await last.value)
        #expect(model.pages.map(\.chapterId) == ["c"])
        #expect(model.chapter == c)

        // a is still at hand, with its own name; and b is asked for again
        #expect(model.preloadedChapter == a)
        #expect(await model.preload(chapter: b).map(\.chapterId) == ["b"])
        #expect(runner.count("b") == 2)
    }

    enum Kind: CaseIterable { case paged, webtoon, text }

    /// Nor does the reader give them out as the ones of the chapter it shows.
    @Test(arguments: Kind.allCases)
    func theReaderOnlyShowsTheLastOneOpened(kind: Kind) async throws {
        let runner = try runner(isText: kind == .text)
        let source = runner.source(manga.sourceKey)
        let reader: any ReaderReaderDelegate = switch kind {
            case .paged: ReaderPagedViewController(source: source, manga: manga, temporaryPageStore: ReaderTemporaryPageStore())
            case .webtoon: ReaderWebtoonViewController(source: source, manga: manga, temporaryPageStore: ReaderTemporaryPageStore())
            case .text: ReaderTextViewController(source: source, manga: manga)
        }
        let holder = ReaderHolder()
        reader.delegate = holder
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = reader
        window.isHidden = false
        reader.setChapter(a, startPage: 1)
        #expect(try await eventually { holder.shown.last == ["a"] })

        runner.held.value = ["b", "c"]
        reader.setChapter(b, startPage: 1)
        #expect(try await eventually { runner.count("b") == 1 })
        reader.setChapter(c, startPage: 1)
        #expect(try await eventually { runner.count("c") == 1 })
        let before = holder.shown.count
        runner.held.value = ["c"]
        #expect(try await eventually { runner.answered.value.contains("b") })
        runner.held.value = []
        #expect(try await eventually { holder.shown.last == ["c"] })
        #expect(Array(holder.shown.dropFirst(before)) == [["c"]])
        window.isHidden = true
    }

    /// SUWA-49 R2, G3: the paged text reader, which opens chapters through `loadChapter`.
    @Test func aLateChapterDoesNotMoveThePageOfThePagedText() async throws {
        let runner = try runner(isText: true, length: 600)
        let holder = ReaderHolder()
        let reader = ReaderPagedTextViewController(source: runner.source(manga.sourceKey), manga: manga)
        reader.delegate = holder
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = reader
        window.isHidden = false
        await reader.loadChapter(a)
        runner.held.value = ["b"]
        let b = b
        let slow = Task { await reader.loadChapter(b) }
        #expect(try await eventually { runner.count("b") == 1 })
        await reader.loadChapter(c)
        reader.move(toPage: 2, animated: false)
        try #require(holder.page == 3)
        let shown = holder.shown
        #expect(shown.last == ["c"])
        runner.held.value = []
        await slow.value
        #expect(holder.page == 3)
        #expect(holder.shown == shown)
        window.isHidden = true
    }

    // MARK: C8

    @Test(arguments: [true, false])
    func goingIntoAChapterThatFailedAsksForItAtOnce(next: Bool) async throws {
        let url = try #require(URL(string: "https://example.invalid/1.jpg"))
        let runner = ReaderTestRunner(isText: true) { chapter, time in
            if chapter == "b", time == 1 { throw URLError(.timedOut) }
            return [url]
        }
        let holder = ReaderHolder()
        if next { holder.next = b } else { holder.previous = b }
        let reader = ReaderPagedTextViewController(source: runner.source(manga.sourceKey), manga: manga)
        reader.delegate = holder
        var failures = 0
        reader.viewModel.now = {
            failures += 1
            return Date(timeIntervalSince1970: 1_800_000_000)
        }
        reader.loadViewIfNeeded()
        await reader.loadChapter(a)

        func go() { if next { reader.loadNextChapter() } else { reader.loadPreviousChapter() } }
        go()
        #expect(try await eventually { runner.count("b") == 1 && failures == 1 })
        #expect(holder.opened == [])
        go()
        #expect(try await eventually { runner.count("b") == 2 })
        #expect(try await eventually { holder.opened == ["b"] })
    }
}
