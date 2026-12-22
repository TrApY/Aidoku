//
//  ReaderReloadTests.swift
//  AidokuTests
//
//  SUWA-49 A2 (Aidoku PR 1176): loading a chapter again (a setting changed) shows its pages, never another chapter's
//  nor none.
//

import AidokuRunner
import AsyncDisplayKit
import Foundation
import Testing
import UIKit

@testable import Aidoku

/// A source whose pages are the ones the test says; it counts what each chapter is asked for.
final class ReaderTestRunner: AidokuRunner.Runner, @unchecked Sendable {
    let features = AidokuRunner.SourceFeatures()
    private let lock = NSLock()
    private var asked: [String: Int] = [:]
    private var answer: @Sendable (String, Int) throws -> [URL]
    private let isText: Bool
    private let length: Int
    /// The chapters whose pages don't come yet.
    let held = Box<Set<String>>([])
    /// The chapters whose pages came, in order.
    let answered = Box<[String]>([])

    /// `answer`: the pages of a chapter the nth time (from 1) it is asked for. `isText`: they are pages of text, as long
    /// as `length` says.
    init(isText: Bool = false, length: Int = 1, answer: @escaping @Sendable (String, Int) throws -> [URL]) {
        self.isText = isText
        self.length = length
        self.answer = answer
    }

    func count(_ chapter: String) -> Int { lock.withLock { asked[chapter] ?? 0 } }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga { manga }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        let time = lock.withLock {
            asked[chapter.key, default: 0] += 1
            return asked[chapter.key] ?? 1
        }
        while held.value.contains(chapter.key) { try await Task.sleep(for: .milliseconds(5)) }
        defer { answered.change { $0.append(chapter.key) } }
        return try answer(chapter.key, time).map { .init(content: isText ? .text(String(repeating: "Texto de \(chapter.key). ", count: length)) : .url(url: $0)) }
    }

    func source(_ key: String) -> AidokuRunner.Source {
        .init(key: key, name: "Lector", version: 1, contentRating: .safe, runner: self)
    }
}

@MainActor struct ReaderReloadModelTests {
    private let manga = AidokuRunner.Manga(sourceKey: "s49.lector", key: "m", title: "Recarga")
    private let a = AidokuRunner.Chapter(key: "a", chapterNumber: 1)
    private let b = AidokuRunner.Chapter(key: "b", chapterNumber: 2)

    private func page(_ chapter: AidokuRunner.Chapter, _ type: Aidoku.Page.PageType = .imagePage) -> Aidoku.Page {
        .init(type: type, sourceId: manga.sourceKey, chapterId: chapter.key, index: 0)
    }

    @Test func theSecondLoadDoesNotGiveThePagesOfThePreviousChapter() async {
        let model = ReaderPagedViewModel(source: nil, manga: manga)
        model.chapter = a
        model.pages = [page(a)]
        await model.loadPages(chapter: b)
        #expect(model.pages.isEmpty)
        await model.loadPages(chapter: b)
        #expect(model.pages.isEmpty)
        #expect(model.chapter == b)
        // and going back has them at hand
        #expect(model.preloadedChapter == a)
        await model.loadPages(chapter: a)
        #expect(model.pages.map(\.chapterId) == ["a"])
        #expect(model.chapter == a)
    }

    @Test func enteringThePreloadedChapterLeavesNothingPreloaded() {
        let model = ReaderWebtoonViewModel(source: nil, manga: manga)
        model.preloadedChapter = b
        model.preloadedPages = [page(b)]
        model.setPages(chapter: b, pages: [page(b, .prevInfoPage), page(b), page(b, .nextInfoPage)])
        #expect(model.preloadedChapter == nil)
        #expect(model.preloadedPages.isEmpty)
        #expect(model.pages.map(\.type) == [.imagePage])
    }
}

extension ImagePipelineSwappingTests.ReaderReturnPositionTests {
    /// Down from chapter 1 into chapter 2, «crop borders» changed there: chapter 2 is still on screen, at its page.
    @Test(.timeLimit(.minutes(2))) func changingASettingInAChapterReachedByScrollingKeepsIt() async throws {
        let key = "Reader.cropBorders"
        let crop = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(crop, forKey: key) }
        let manga = manga("recorte", [c2, c1])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorte-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [String: [URL]] = [:]
        for chapter in [c1, c2] {
            files[chapter.key] = try Self.files(manga, chapter, in: folder).compactMap { $0.imageURL.flatMap(URL.init) }
        }
        let runner = ReaderTestRunner { [files] chapter, _ in files[chapter] ?? [] }
        let opened = try await webtoon(manga, on: c1, source: runner.source(manga.sourceKey))
        let webtoon = opened.webtoon

        func scroll(to y: CGFloat) {
            webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
            webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        }
        scroll(to: webtoon.collectionNode.view.contentSize.height - webtoon.collectionNode.bounds.height)
        try #require(try await eventually { webtoon.chapters.map(\.key) == ["c1", "c2"] }, "chapter 2 did not come in")
        // (into its middle: the pages change size as they load, so the page is the one it is at when it stops)
        let middle = webtoon.collectionNode.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 5, section: 1))
        scroll(to: (middle?.frame.minY ?? 0) + 50)
        try #require(try await eventually { opened.reader.chapter.key == "c2" }, "still at \(opened.reader.chapter.key)")
        let page = opened.reader.currentPage
        try #require(page > 2, "at page \(page)")

        let asked = runner.count("c2")
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        NotificationCenter.default.post(name: .init(key), object: nil)
        #expect(try await eventually { webtoon.chapters.map(\.key) == ["c2"] && webtoon.collectionNode.numberOfSections == 1
                && webtoon.collectionNode.numberOfItems(inSection: 0) == Self.pageCount + 2 })
        #expect(runner.count("c2") == asked + 1)
        #expect(try await eventually { opened.reader.currentPage == page })
        #expect(opened.reader.chapter.key == "c2")
        await opened.close()
    }
}
