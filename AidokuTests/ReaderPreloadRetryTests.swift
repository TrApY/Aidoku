//
//  ReaderPreloadRetryTests.swift
//  AidokuTests
//
//  SUWA-49 A1 (Aidoku PR 1181): a chapter whose preload failed is asked for again, but not at every scroll: with the
//  server down the webtoon asks for the next chapter each time the finger is lifted.
//

import AidokuRunner
import AsyncDisplayKit
import Foundation
import Testing
import UIKit

@testable import Aidoku

@MainActor struct ReaderPreloadRetryTests {
    private let manga = AidokuRunner.Manga(sourceKey: "s49.lector", key: "m", title: "Precarga")
    private let a = AidokuRunner.Chapter(key: "a", chapterNumber: 1)
    private let b = AidokuRunner.Chapter(key: "b", chapterNumber: 2)
    private let url = URL(string: "https://example.invalid/1.jpg")

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func model(_ runner: ReaderTestRunner, _ clock: Clock) -> ReaderPagedViewModel {
        let model = ReaderPagedViewModel(source: runner.source(manga.sourceKey), manga: manga)
        model.now = { clock.now }
        return model
    }

    /// Fails the first time and answers the second.
    private func failsOnce() throws -> ReaderTestRunner {
        let url = try #require(url)
        return ReaderTestRunner { _, time in
            if time == 1 { throw URLError(.timedOut) }
            return [url]
        }
    }

    @Test func afterTheWaitItIsAskedForAgain() async throws {
        let clock = Clock()
        let runner = try failsOnce()
        let model = model(runner, clock)
        #expect(await model.preload(chapter: a).isEmpty)
        #expect(model.preloadedChapter == nil)
        clock.now += 10
        #expect(await model.preload(chapter: a).count == 1)
        #expect(model.preloadedChapter == a)
        #expect(runner.count("a") == 2)
    }

    @Test func untilThenItIsNotAskedForHoweverManyTimes() async throws {
        let clock = Clock()
        let runner = ReaderTestRunner { _, _ in throw URLError(.cannotConnectToHost) }
        let model = model(runner, clock)
        for _ in 0..<10 {
            #expect(await model.preload(chapter: a).isEmpty)
            #expect(await model.preload(chapter: b).isEmpty)
            clock.now += 0.9
        }
        #expect(runner.count("a") == 1)
        #expect(runner.count("b") == 1)
        #expect(model.preloadedPages.isEmpty)
        #expect(model.preloadedChapter == nil)
        // what another chapter left is not given for this one
        model.preloadedPages = [.init(sourceId: manga.sourceKey, chapterId: "c")]
        #expect(await model.preload(chapter: a).isEmpty)
        #expect(model.preloadedPages.isEmpty)
    }

    @Test func openingItNeverWaits() async throws {
        let runner = try failsOnce()
        let model = model(runner, Clock())
        #expect(await model.preload(chapter: a).isEmpty)
        await model.loadPages(chapter: a)
        #expect(model.pages.count == 1)
        #expect(runner.count("a") == 2)
    }

    /// A preload cancelled half way (the reader moved on) did not fail: it is asked for at once.
    @Test func aCancelledOneDoesNotWait() async throws {
        let runner = try failsOnce()
        let model = model(runner, Clock())
        let a = a
        let task = Task { await model.preload(chapter: a) }
        task.cancel()
        #expect(await task.value.isEmpty)
        #expect(await model.preload(chapter: a).count == 1)
    }
}

extension ImagePipelineSwappingTests.ReaderReturnPositionTests {
    /// The next chapter fails the first time: ten seconds later, at the end of the next scroll, it comes in.
    @Test(.timeLimit(.minutes(2))) func theWebtoonGetsTheNextChapterThatFailed() async throws {
        let manga = manga("reintento", [c2, c1])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reintento-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [String: [URL]] = [:]
        for chapter in [c1, c2] {
            files[chapter.key] = try Self.files(manga, chapter, in: folder).compactMap { $0.imageURL.flatMap(URL.init) }
        }
        let runner = ReaderTestRunner { [files] chapter, time in
            if chapter == "c2", time == 1 { throw URLError(.timedOut) }
            return files[chapter] ?? []
        }
        let opened = try await webtoon(manga, on: c1, source: runner.source(manga.sourceKey))
        let webtoon = opened.webtoon
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        webtoon.viewModel.now = { now }

        func scrollToTheEnd() {
            webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
            let y = webtoon.collectionNode.view.contentSize.height - webtoon.collectionNode.bounds.height
            webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        }
        scrollToTheEnd()
        try #require(try await eventually { runner.count("c2") == 1 }, "chapter 2 was not asked for")
        // the finger lifted again and again with it down
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(100))
            scrollToTheEnd()
        }
        #expect(runner.count("c2") == 1)
        #expect(webtoon.chapters.map(\.key) == ["c1"])
        now += 10
        #expect(try await eventually {
            scrollToTheEnd()
            return webtoon.chapters.map(\.key) == ["c1", "c2"]
        })
        #expect(runner.count("c2") == 2)
        await opened.close()
    }
}
