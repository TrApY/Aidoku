//
//  ReaderWebtoonAnchorLayoutTests.swift
//  AidokuTests
//
//  SUWA-19 revisión (W6), hallazgo 4: the anchor against real relayouts, on screen. The images come from a loader
//  that holds the pages the test says until it lets them go, so cells grow (or shrink) when the test wants: above
//  the screen, at the anchor, during a drag or a deceleration, inside a chapter entered from below. Through the real
//  ReaderViewController and webtoon reader. Most of these protect what the anchor already does (born green, as the
//  spec foresaw); what each one checks is the anchor's point on screen, not only the anchor's fields.
//

import AidokuRunner
import AsyncDisplayKit
import Foundation
import Nuke
import Testing
import UIKit

@testable import Aidoku

/// Serves the page files at once, except the ones `holding` says: those wait until `release()`.
final class HeldImageLoader: DataLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var holding: @Sendable (String) -> Bool
    private var held: [DispatchWorkItem] = []

    init(holding: @escaping @Sendable (String) -> Bool) {
        self.holding = holding
    }

    /// The held pages come, and nothing is held from now on.
    func release() {
        lock.lock()
        let items = held
        held = []
        holding = { _ in false }
        lock.unlock()
        for item in items {
            DispatchQueue.global().async(execute: item)
        }
    }

    private final class Work: Cancellable, @unchecked Sendable {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) {
            self.item = item
        }
        func cancel() {
            item.cancel()
        }
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        let path = request.url?.path ?? ""
        let item = DispatchWorkItem {
            guard let url = request.url, let data = try? Data(contentsOf: URL(fileURLWithPath: url.path)) else {
                completion(URLError(.cannotOpenFile))
                return
            }
            didReceiveData(data, URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil))
            completion(nil)
        }
        lock.lock()
        if holding(path) {
            held.append(item)
            lock.unlock()
            return Work(item)
        }
        lock.unlock()
        DispatchQueue.global().async(execute: item)
        return Work(item)
    }
}

extension ImagePipelineSwappingTests {
@MainActor
@Suite(.serialized) struct ReaderWebtoonAnchorLayoutTests {
    private static let pageCount = 12

    /// Chapter 2's pages are tall (300×900 and 300×860: about 1200 pt on screen, the provisional height is ~577);
    /// chapter 1's are short (300×100: ~134 pt), so they shrink when they come (by more than a screen, three of them).
    /// SUWA-39 R2: `count` pages, of the size `size` says (nil: as above).
    private static func pages(
        sourceKey: String,
        chapterKey: String,
        in directory: URL,
        count: Int = pageCount,
        size customSize: (@Sendable (String, Int) -> CGSize)? = nil
    ) throws -> [Aidoku.Page] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        var pages: [Aidoku.Page] = []
        for index in 0..<count {
            let size = customSize?(chapterKey, index)
                ?? CGSize(width: 300, height: chapterKey == "c1" ? 100 : (index % 2 == 0 ? 900 : 860))
            let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                UIColor(hue: CGFloat(index % 12) / 12, saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            let url = directory.appendingPathComponent("\(chapterKey)-\(index).png")
            try data.write(to: url)
            pages.append(Aidoku.Page(sourceId: sourceKey, chapterId: chapterKey, index: index, imageURL: SlowImageLoader.serverURL(url)))
        }
        return pages
    }

    @MainActor
    private struct Opened {
        let reader: ReaderViewController
        let webtoon: ReaderWebtoonViewController
        let ids: [ChapterIdentifier]
        let window: UIWindow
        let center: NotificationCenter
        let directory: URL
        let modeKey: String
        let pipeline: ImagePipeline
        let loader: HeldImageLoader
        /// The manga's chapters, oldest first, as the reader has them (SUWA-39).
        let chain: [AidokuRunner.Chapter]
        let sourceKey: String
        /// How many pages each chapter has and the size of them (nil: the default ones) (SUWA-39 R2).
        var pageCount = ReaderWebtoonAnchorLayoutTests.pageCount
        var pageSize: (@Sendable (String, Int) -> CGSize)?

        func close() async {
            window.isHidden = true
            loader.release()
            ImagePipeline.shared = pipeline
            UserDefaults.standard.removeObject(forKey: modeKey)
            try? FileManager.default.removeItem(at: directory)
            for id in ids {
                await removeTestHistory(id)
            }
        }

        var sections: Int { webtoon.collectionNode.numberOfSections }

        func frame(row: Int, section: Int) throws -> CGRect {
            try #require(webtoon.collectionNode.collectionViewLayout.layoutAttributesForItem(at: IndexPath(row: row, section: section))?.frame)
        }

        /// Where the anchor's point is on the screen against where it should be (0: in its place).
        func distanceFromTheAnchor() throws -> CGFloat {
            let anchor = try #require(webtoon.anchor, "no anchor")
            // the section of the anchor's chapter in the reader's own list (with two chapters, c1 above c2)
            let section = webtoon.chapters.firstIndex { $0.key == anchor.chapterKey } ?? 0
            let frame = try frame(row: anchor.item, section: section)
            let point = frame.minY + frame.height * anchor.fraction - webtoon.collectionNode.contentOffset.y
            return point - anchor.screenFraction * webtoon.collectionNode.bounds.height
        }

        /// Both scroll views (the zoom's and the collection's) have the same offset (I9).
        var scrollViewsAgree: Bool {
            abs(webtoon.scrollView.contentOffset.y - webtoon.collectionNode.contentOffset.y) < 0.5
        }
    }

    /// Opens chapter 2 ("c2", with "c1" before it) at `startPage`; the pages whose file name `holding` says wait.
    /// SUWA-39: `chain` (oldest first) and `startKey` open another chapter of a longer manga (its pages all tall).
    private func open(
        mangaKey: String,
        startPage: Int,
        holding: @escaping @Sendable (String) -> Bool,
        chain keys: [String] = ["c1", "c2"],
        startKey: String = "c2",
        windowSize: CGSize = CGSize(width: 402, height: 874),
        pageCount: Int = ReaderWebtoonAnchorLayoutTests.pageCount,
        pageSize: (@Sendable (String, Int) -> CGSize)? = nil
    ) async throws -> Opened {
        let chain = keys.enumerated().map { AidokuRunner.Chapter(key: $0.element, chapterNumber: Float($0.offset + 1)) }
        let startIndex = try #require(keys.firstIndex(of: startKey))
        let chapter = chain[startIndex]
        let previous = chain[safe: startIndex - 1]
        let manga = AidokuRunner.Manga(sourceKey: "lectoranclalayout", key: mangaKey, title: "Webtoon", chapters: Array(chain.reversed()))
        let ids = chain.map { ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: $0.key) }
        for id in ids {
            await removeTestHistory(id)
        }
        await DataRepositories.shared.history.savePage(PageSave(chapter: ids[startIndex], page: startPage, totalPages: pageCount))
        let modeKey = "Reader.readingMode.\(manga.identifier)"
        UserDefaults.standard.set("webtoon", forKey: modeKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("anclalayout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pages = try Self.pages(sourceKey: manga.sourceKey, chapterKey: chapter.key, in: directory, count: pageCount, size: pageSize)
        let previousPages = try previous.map {
            try Self.pages(sourceKey: manga.sourceKey, chapterKey: $0.key, in: directory, count: pageCount, size: pageSize)
        } ?? []

        let pipeline = ImagePipeline.shared
        let loader = HeldImageLoader { path in holding((path as NSString).lastPathComponent) }
        ImagePipeline.shared = ImagePipeline {
            $0.dataLoader = loader
            $0.isLocalResourcesSupportEnabled = false
            $0.imageCache = nil
        }
        let reader = ReaderViewController(source: nil, manga: manga, chapter: chapter)
        let center = NotificationCenter()
        reader.appActivity = ReaderAppActivity(center: center, active: true)
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: windowSize)
        window.rootViewController = reader
        window.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(1))
        let webtoon = try #require(reader.reader as? ReaderWebtoonViewController, "not the webtoon reader")
        reader.presentedViewController?.dismiss(animated: false)
        webtoon.viewModel.preloadedChapter = chapter
        webtoon.viewModel.preloadedPages = pages
        reader.loadCurrentChapter()
        try await Task.sleep(for: .seconds(3))
        webtoon.viewModel.preloadedChapter = previous
        webtoon.viewModel.preloadedPages = previousPages
        return Opened(
            reader: reader, webtoon: webtoon, ids: ids, window: window, center: center, directory: directory, modeKey: modeKey,
            pipeline: pipeline, loader: loader, chain: chain, sourceKey: manga.sourceKey, pageCount: pageCount, pageSize: pageSize
        )
    }

    /// Chapter 2's file of page index `index` (row index + 1).
    private static func c2(_ indices: Range<Int>) -> @Sendable (String) -> Bool {
        { name in indices.contains(where: { name == "c2-\($0).png" }) }
    }

    private static let allOfC1: @Sendable (String) -> Bool = { $0.hasPrefix("c1-") }

    /// The user drags until the middle of the screen is at `fraction` of `row` of `section`, and lets go.
    private func userScrolls(_ opened: Opened, toRow row: Int, section: Int, at fraction: CGFloat = 0.5, decelerating: Bool = false) throws {
        let webtoon = opened.webtoon
        let frame = try opened.frame(row: row, section: section)
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: frame.minY + frame.height * fraction - webtoon.collectionNode.bounds.height / 2), animated: false)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: decelerating)
    }

    /// Waits (up to `seconds`) until `condition` holds: the held pages come when the reader asks for them again,
    /// which under the whole suite's load can take longer than a fixed wait.
    private func waitUntil(seconds: Double = 8, _ condition: () throws -> Bool) async throws {
        let start = ContinuousClock.now
        while try !condition(), ContinuousClock.now - start < .milliseconds(Int(seconds * 1000)) {
            try await Task.sleep(for: .milliseconds(250))
        }
        // and the layout settles
        try await Task.sleep(for: .milliseconds(500))
    }

    /// Up to chapter 2's transition: chapter 1 goes in above (its pages as `open` held them).
    private func putThePreviousChapterIn(_ opened: Opened) async throws {
        if opened.sections < 2 {
            try userScrolls(opened, toRow: 0, section: 0, at: 0.6)
            try await Task.sleep(for: .seconds(3))
        }
        if opened.sections < 2 {
            opened.webtoon.scrollViewWillBeginDragging(opened.webtoon.scrollView)
            opened.webtoon.scrollViewDidEndDragging(opened.webtoon.scrollView, willDecelerate: false)
        }
        for _ in 0..<24 where opened.sections < 2 {
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(opened.sections == 2, "chapter 1 did not go in above")
        try await Task.sleep(for: .seconds(1))
    }

    // MARK: - Paso 3

    /// SUWA-16's visible part: opened at page 8, the pages above come after it and grow: the top of page 8 is
    /// still at the top of the screen (before, the end of page 7 showed there).
    @Test func reopeningShowsTheTopOfTheStartPageAfterThePagesAboveLoad() async throws {
        let opened = try await open(mangaKey: "reabrirarriba", startPage: 8, holding: Self.c2(0..<7))
        let before = try opened.frame(row: 7, section: 0).height
        opened.loader.release()
        try await waitUntil { try opened.frame(row: 7, section: 0).height > before + 100 }
        try #require(try opened.frame(row: 7, section: 0).height > before + 100, "page 7 did not grow")
        let top = try opened.frame(row: 8, section: 0).minY - opened.webtoon.collectionNode.contentOffset.y
        #expect(abs(top) < 0.5, "the top of page 8 is \(top) pt from the top of the screen")
        #expect(opened.scrollViewsAgree)
        await opened.close()
    }

    /// I2: the user reads page 8 at 37 %; the pages above come and grow: the anchor's point stays on the anchor's
    /// line, to half a point.
    @Test func pagesAboveGrowingKeepTheAnchorExactly() async throws {
        let opened = try await open(mangaKey: "crecenarriba", startPage: 8, holding: Self.c2(0..<7))
        try userScrolls(opened, toRow: 8, section: 0, at: 0.37)
        try await Task.sleep(for: .milliseconds(500))
        let anchor = try #require(opened.webtoon.anchor)
        let before = try opened.frame(row: 7, section: 0).height
        opened.loader.release()
        try await waitUntil { try opened.frame(row: 7, section: 0).height > before + 100 }
        try #require(try opened.frame(row: 7, section: 0).height > before + 100, "page 7 did not grow")
        #expect(opened.webtoon.anchor == anchor)
        let distance = try opened.distanceFromTheAnchor()
        #expect(abs(distance) < 0.5, "the anchor's point is \(distance) pt from its place")
        #expect(opened.scrollViewsAgree)
        await opened.close()
    }

    /// D6: the anchor taken on a page with its provisional height (30 % into it); the page then gets its real height
    /// (about twice): the line stays at the same distance from the top of the page.
    @Test func theMiddleItemGrowingFromItsProvisionalHeightKeepsItsTop() async throws {
        let opened = try await open(mangaKey: "creceancla", startPage: 8, holding: Self.c2(9..<10))
        let provisional = try opened.frame(row: 10, section: 0)
        try #require(provisional.height < 700, "page 10 is not provisional: \(provisional.height)")
        try userScrolls(opened, toRow: 10, section: 0, at: 0.3)
        try await Task.sleep(for: .milliseconds(500))
        let webtoon = opened.webtoon
        try #require(webtoon.anchor?.measured == false, "the anchor is not on a provisional page")
        let line = webtoon.collectionNode.contentOffset.y + webtoon.collectionNode.bounds.height / 2
        let intoBefore = line - (try opened.frame(row: 10, section: 0).minY)
        opened.loader.release()
        try await waitUntil { try opened.frame(row: 10, section: 0).height > 1000 }
        let real = try opened.frame(row: 10, section: 0)
        try #require(real.height > 1000, "page 10 did not grow: \(real.height)")
        let lineAfter = webtoon.collectionNode.contentOffset.y + webtoon.collectionNode.bounds.height / 2
        #expect(abs((lineAfter - real.minY) - intoBefore) < 1, "into page 10: \(intoBefore) → \(lineAfter - real.minY)")
        #expect(webtoon.anchor?.measured == true)
        #expect(opened.scrollViewsAgree)
        await opened.close()
    }

    /// A chapter put in above (its pages provisional), then its pages coming and shrinking: the anchor and its place
    /// on screen stay.
    @Test func insertingAChapterAboveAndItsPagesComingKeepTheAnchor() async throws {
        let opened = try await open(mangaKey: "insertarancla", startPage: 2, holding: Self.allOfC1)
        try userScrolls(opened, toRow: 0, section: 0, at: 0.6)
        try await Task.sleep(for: .milliseconds(300))
        let anchor = try #require(opened.webtoon.anchor)
        try await putThePreviousChapterIn(opened)
        #expect(opened.webtoon.anchor == anchor)
        var distance = try opened.distanceFromTheAnchor()
        #expect(abs(distance) < 0.5, "after the insert: \(distance) pt")
        #expect(opened.scrollViewsAgree)
        let last = opened.webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        let before = try opened.frame(row: last, section: 0).height
        opened.loader.release()
        try await waitUntil { try opened.frame(row: last, section: 0).height < before - 100 }
        try #require(try opened.frame(row: last, section: 0).height < before - 100, "chapter 1's last page did not shrink")
        #expect(opened.webtoon.anchor == anchor)
        distance = try opened.distanceFromTheAnchor()
        #expect(abs(distance) < 0.5, "after chapter 1's pages came: \(distance) pt")
        #expect(opened.scrollViewsAgree)
        await opened.close()
    }

    /// C4: the transitions reloaded (refreshInfoPages): the anchor and its place stay.
    @Test func reloadingTheTransitionsKeepsTheAnchor() async throws {
        let opened = try await open(mangaKey: "transicionesancla", startPage: 3, holding: { _ in false })
        try userScrolls(opened, toRow: 4, section: 0, at: 0.3)
        try await Task.sleep(for: .milliseconds(500))
        let anchor = try #require(opened.webtoon.anchor)
        opened.webtoon.refreshInfoPages()
        try await Task.sleep(for: .seconds(1))
        #expect(opened.webtoon.anchor == anchor)
        let distance = try opened.distanceFromTheAnchor()
        #expect(abs(distance) < 0.5, "\(distance) pt")
        #expect(opened.scrollViewsAgree)
        await opened.close()
    }

    /// I9: after every kind of relayout (pages above growing, the window's width changing and back), both scroll
    /// views have the same offset.
    @Test func bothScrollViewsHaveTheSameOffsetAfterEveryRelayout() async throws {
        let opened = try await open(mangaKey: "dosscroll", startPage: 8, holding: Self.c2(0..<7))
        try userScrolls(opened, toRow: 9, section: 0, at: 0.5)
        try await Task.sleep(for: .milliseconds(500))
        opened.loader.release()
        try await Task.sleep(for: .seconds(3))
        #expect(opened.scrollViewsAgree, "after the pages above grew")
        opened.window.frame = CGRect(x: 0, y: 0, width: 600, height: 874)
        opened.window.layoutIfNeeded()
        try await Task.sleep(for: .seconds(1))
        #expect(opened.scrollViewsAgree, "600 wide")
        opened.window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        opened.window.layoutIfNeeded()
        try await Task.sleep(for: .seconds(1))
        #expect(opened.scrollViewsAgree, "back to 402")
        await opened.close()
    }

    // MARK: - Paso 4

    /// A rotation with its transition (portrait → landscape → portrait): the anchor and its place stay, to half a
    /// point (the H tests allow 2 % of the page).
    @Test func aRotationKeepsTheAnchor() async throws {
        let opened = try await open(mangaKey: "giroancla", startPage: 5, holding: { _ in false })
        try userScrolls(opened, toRow: 6, section: 0, at: 0.35)
        try await Task.sleep(for: .milliseconds(500))
        let anchor = try #require(opened.webtoon.anchor)
        for size in [CGSize(width: 874, height: 402), CGSize(width: 402, height: 874)] {
            let coordinator = SteppedTransitionCoordinator()
            opened.webtoon.viewWillTransition(to: size, with: coordinator)
            opened.window.frame = CGRect(origin: .zero, size: size)
            coordinator.runAnimations()
            opened.window.layoutIfNeeded()
            coordinator.complete()
            try await Task.sleep(for: .seconds(1))
            #expect(opened.webtoon.anchor == anchor, "\(size)")
            let distance = try opened.distanceFromTheAnchor()
            #expect(abs(distance) < 0.5, "\(size): \(distance) pt")
            #expect(opened.scrollViewsAgree, "\(size)")
        }
        await opened.close()
    }

    /// Out of front, the window takes other sizes without a transition (iPadOS: landscape, a shorter one, back):
    /// back in front, the anchor and its place are as they were, and so is the page.
    @Test func aRotationOutOfFrontKeepsTheAnchor() async throws {
        let opened = try await open(mangaKey: "girofuera", startPage: 5, holding: { _ in false })
        try userScrolls(opened, toRow: 6, section: 0, at: 0.35)
        try await Task.sleep(for: .seconds(1))
        let anchor = try #require(opened.webtoon.anchor)
        let page = opened.reader.currentPage
        opened.center.post(name: UIApplication.willResignActiveNotification, object: nil)
        opened.center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        for size in [CGSize(width: 874, height: 402), CGSize(width: 402, height: 700), CGSize(width: 402, height: 874)] {
            opened.window.frame = CGRect(origin: .zero, size: size)
            opened.window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
        }
        opened.center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .seconds(1))
        #expect(opened.webtoon.anchor == anchor)
        let distance = try opened.distanceFromTheAnchor()
        #expect(abs(distance) < 0.5, "\(distance) pt")
        #expect(opened.reader.currentPage == page)
        await opened.close()
    }

    // MARK: - Paso 5

    /// Risk 6: in chapter 2 at its top, the user lets go with speed (decelerating) while chapter 1's pages above
    /// come and shrink: the chapter and the anchor stay.
    @Test func aLayoutChangeDuringADecelerationDoesNotChangeTheChapter() async throws {
        let opened = try await open(mangaKey: "inerciacapitulo", startPage: 2, holding: Self.allOfC1)
        try await putThePreviousChapterIn(opened)
        // the middle of the screen near the top of chapter 2's transition: chapter 1's last page is on screen above it
        // (so the reader asks for its image; just above the screen it may not, under the suite's load)
        try userScrolls(opened, toRow: 0, section: 1, at: 0.2)
        try await Task.sleep(for: .seconds(1))
        try #require(opened.reader.chapter.key == "c2")
        let webtoon = opened.webtoon
        let anchor = try #require(webtoon.anchor)
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: true)
        let last = webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        let before = try opened.frame(row: last, section: 0).height
        opened.loader.release()
        try await waitUntil { try opened.frame(row: last, section: 0).height < before - 100 }
        try #require(try opened.frame(row: last, section: 0).height < before - 100, "chapter 1's pages did not shrink")
        webtoon.scrollViewDidEndDecelerating(webtoon.scrollView)
        try await Task.sleep(for: .seconds(1))
        #expect(opened.reader.chapter.key == "c2")
        #expect(webtoon.anchor?.chapterKey == "c2" && webtoon.anchor?.item == anchor.item, "\(String(describing: webtoon.anchor))")
        let distance = try opened.distanceFromTheAnchor()
        #expect(abs(distance) < 0.5, "\(distance) pt")
        await opened.close()
    }

    /// F3/G1 against a real relayout: up into chapter 1's last page from below (entered from below), then, during
    /// a deceleration, chapter 1's pages above come and shrink: the content moves up by more than a screen,
    /// but the user did not go up inside the chapter. Back down into chapter 2: chapter 1 is not completed (it was
    /// only peeked at from below). With the direction taken from the offset (before step 5), the shrinking counted
    /// as going up and reading down completed it.
    @Test func pagesShrinkingAboveDuringADecelerationAreNotGoingUpInsideTheChapter() async throws {
        let opened = try await open(mangaKey: "encogenarriba", startPage: 2, holding: Self.allOfC1)
        try await putThePreviousChapterIn(opened)
        let webtoon = opened.webtoon
        let last = webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        // near the top of the page: once it shrinks, the anchor is still inside it (D6 keeps the distance to its top)
        try userScrolls(opened, toRow: last, section: 0, at: 0.15)
        try await Task.sleep(for: .seconds(1))
        try #require(opened.reader.chapter.key == "c1", "not in chapter 1")
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: true)
        let offset = webtoon.collectionNode.contentOffset.y
        opened.loader.release()
        try await waitUntil { offset - webtoon.collectionNode.contentOffset.y > webtoon.collectionNode.bounds.height + 100 }
        // more than a screen: taken as the user going up, it would make reading down count (G1)
        try #require(offset - webtoon.collectionNode.contentOffset.y > webtoon.collectionNode.bounds.height + 100,
                     "the content did not move up by a screen: \(offset) → \(webtoon.collectionNode.contentOffset.y)")
        webtoon.scrollViewDidEndDecelerating(webtoon.scrollView)
        try await Task.sleep(for: .seconds(1))
        #expect(opened.reader.chapter.key == "c1")
        // back down into chapter 2's first page, 100 points a drag
        let target = try opened.frame(row: 1, section: 1).midY
        var y = webtoon.collectionNode.contentOffset.y + webtoon.collectionNode.bounds.height / 2
        while y < target {
            y = min(y + 100, target)
            webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
            webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: y - webtoon.collectionNode.bounds.height / 2), animated: false)
            webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
            try await Task.sleep(for: .milliseconds(150))
        }
        try await Task.sleep(for: .seconds(3))
        #expect(opened.reader.chapter.key == "c2")
        // only peeked at from below: nothing of chapter 1 is saved, nor completed (SUWA-17 D4, F3)
        let previous = await storedProgress(opened.ids[0])
        #expect(previous.progress == nil, "chapter 1 saved at page \(String(describing: previous.progress)): it was only peeked at from below")
        #expect(previous.completed == false, "chapter 1 completed: it was only peeked at from below")
        await opened.close()
    }

    // MARK: - SUWA-39 A: the screen while a chapter is put in or trimmed

    /// Chapters d1...d5 of a manga, all tall (each one is several screens), opened at `start`.
    private static let chain = ["d1", "d2", "d3", "d4", "d5"]

    /// Nobody is dragging: the flags of the last scroll are cleared (a layout's own scroll sets «scrolling»).
    private func settle(_ opened: Opened) async throws {
        opened.webtoon.scrollViewWillBeginDragging(opened.webtoon.scrollView)
        opened.webtoon.scrollViewDidEndDragging(opened.webtoon.scrollView, willDecelerate: false)
        try await Task.sleep(for: .milliseconds(300))
    }

    /// The next chapter the reader will be asked for: its pages are there when `appendNextChapter`/`prependPreviousChapter` ask.
    private func preload(_ opened: Opened, _ key: String) throws {
        let chapter = try #require(opened.chain.first { $0.key == key })
        opened.webtoon.viewModel.preloadedPages = try Self.pages(
            sourceKey: opened.sourceKey, chapterKey: key, in: opened.directory, count: opened.pageCount, size: opened.pageSize
        )
        opened.webtoon.viewModel.preloadedChapter = chapter
    }

    /// The user drags until the middle of the screen is at `row` of the chapter `key` (already put in), and lets go.
    private func readInto(_ opened: Opened, _ key: String, row: Int) async throws {
        let section = try #require(opened.webtoon.chapters.firstIndex { $0.key == key }, "\(key) is not in the reader")
        try userScrolls(opened, toRow: row, section: section, at: 0.5)
        try await Task.sleep(for: .milliseconds(800))
        try #require(opened.reader.chapter.key == key, "the reader is in \(opened.reader.chapter.key), not in \(key)")
        try await settle(opened)
    }

    /// Reading chapter d3 of [d1, d2, d3] (the ones above and the one being read are taller than the screen),
    /// d4 is next: appending it takes the window over its limit and trims d1.
    private func readingTheThirdOfThree(_ mangaKey: String, preloadingTheNext: Bool = true) async throws -> Opened {
        let opened = try await open(mangaKey: mangaKey, startPage: 6, holding: { _ in false }, chain: Self.chain, startKey: "d1")
        for key in ["d2", "d3"] {
            try await settle(opened)
            try preload(opened, key)
            await opened.webtoon.appendNextChapter()
            try await readInto(opened, key, row: 3)
        }
        try #require(opened.webtoon.chapters.map(\.key) == ["d1", "d2", "d3"], "\(opened.webtoon.chapters.map(\.key))")
        if preloadingTheNext {
            try preload(opened, "d4")
        }
        return opened
    }

    /// Reading chapter d2 of [d2, d3, d4] (d1 is next up): putting d1 in above takes the window over its limit and trims d4.
    private func readingTheFirstOfThree(_ mangaKey: String) async throws -> Opened {
        let opened = try await open(mangaKey: mangaKey, startPage: 6, holding: { _ in false }, chain: Self.chain, startKey: "d4")
        for key in ["d3", "d2"] {
            try await settle(opened)
            try preload(opened, key)
            await opened.webtoon.prependPreviousChapter()
            try await readInto(opened, key, row: 8)
        }
        try #require(opened.webtoon.chapters.map(\.key) == ["d2", "d3", "d4"], "\(opened.webtoon.chapters.map(\.key))")
        try preload(opened, "d1")
        return opened
    }

    /// The user drags a little, in the middle of a change of sections.
    private func userDrags(_ opened: Opened) {
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: webtoon.scrollView.contentOffset.y + 30), animated: false)
    }

    /// A page of a chapter above the screen changes its height (another ratio), in the middle of a change of sections.
    /// False if there was no such page.
    private func aPageAboveChangesItsHeight(_ opened: Opened) -> Bool {
        let webtoon = opened.webtoon
        guard
            let node = webtoon.collectionNode.nodeForItem(at: IndexPath(item: 2, section: 1)) as? ReaderWebtoonPageNode,
            case let before = webtoon.collectionNode.view.contentSize.height
        else { return false }
        node.ratio = (node.ratio ?? 1.5) * 0.4
        webtoon.collectionNode.collectionViewLayout.invalidateLayout()
        webtoon.collectionNode.view.layoutIfNeeded()
        return webtoon.collectionNode.view.contentSize.height < before - 100
    }

    /// After the change: the reader still reads what it read, and the screen is where it was.
    private func expectStill(_ opened: Opened, readingKey: String, readingItem: Int, sections: [String], _ what: String) throws {
        let webtoon = opened.webtoon
        #expect(webtoon.anchor?.item == readingItem, "\(what): the anchor is at item \(String(describing: webtoon.anchor?.item)), not \(readingItem)")
        #expect(webtoon.chapters.map(\.key) == sections, "\(what): the chapters are \(webtoon.chapters.map(\.key))")
        #expect(opened.sections == sections.count, "\(what): the collection has \(opened.sections) sections")
        #expect(opened.reader.chapter.key == readingKey, "\(what): the chapter is \(opened.reader.chapter.key)")
        #expect(webtoon.anchor?.chapterKey == readingKey, "\(what): the anchor is \(String(describing: webtoon.anchor))")
        if let distance = try? opened.distanceFromTheAnchor() {
            #expect(abs(distance) <= 1, "\(what): the anchor's point is \(distance) pt from its place")
        } else {
            Issue.record("\(what): no anchor to measure from")
        }
        #expect(opened.scrollViewsAgree, "\(what): the two scroll views have other offsets")
    }

    /// A·1 (i): the user drags while the first chapter is trimmed (the arrays have 3 chapters, the collection 4): the
    /// anchor, the chapter and the screen stay where they were.
    @Test func aDragWhileTheFirstChapterIsTrimmedKeepsTheAnchorAndTheChapter() async throws {
        let opened = try await readingTheThirdOfThree("recortearrastre")
        let webtoon = opened.webtoon
        let item = try #require(webtoon.anchor?.item)
        webtoon.onSectionsMutated = { self.userDrags(opened) }
        await webtoon.appendNextChapter()
        webtoon.onSectionsMutated = nil
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await Task.sleep(for: .seconds(1))
        try expectStill(opened, readingKey: "d3", readingItem: item, sections: ["d2", "d3", "d4"], "drag")
        await opened.close()
    }

    /// A·1 (ii): a page above the screen changes its height in the same moment.
    @Test func aPageAboveChangingItsHeightWhileTheFirstChapterIsTrimmedKeepsTheAnchor() async throws {
        let opened = try await readingTheThirdOfThree("recortealto")
        let webtoon = opened.webtoon
        let item = try #require(webtoon.anchor?.item)
        var changes = 0
        webtoon.onSectionsMutated = {
            if self.aPageAboveChangesItsHeight(opened) {
                changes += 1
            }
        }
        await webtoon.appendNextChapter()
        webtoon.onSectionsMutated = nil
        try await Task.sleep(for: .seconds(1))
        #expect(changes > 0, "no page above changed its height")
        try expectStill(opened, readingKey: "d3", readingItem: item, sections: ["d2", "d3", "d4"], "height")
        await opened.close()
    }

    /// A·1 (iii): the same putting a chapter in above and trimming the last one.
    @Test func aDragWhileTheLastChapterIsTrimmedKeepsTheAnchorAndTheChapter() async throws {
        let opened = try await readingTheFirstOfThree("recortarprepend")
        let webtoon = opened.webtoon
        let item = try #require(webtoon.anchor?.item)
        webtoon.onSectionsMutated = { self.userDrags(opened) }
        await webtoon.prependPreviousChapter()
        webtoon.onSectionsMutated = nil
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await Task.sleep(for: .seconds(1))
        try expectStill(opened, readingKey: "d2", readingItem: item, sections: ["d1", "d2", "d3"], "prepend drag")
        await opened.close()
    }

    /// A·3: the user touches the content right before the trim: it is not done (the screen would move under their
    /// finger); when they let go, the next end of a scroll trims it.
    @Test func theTrimWaitsWhileTheUserIsTouchingAndIsDoneAfterwards() async throws {
        let opened = try await readingTheThirdOfThree("recortetocando")
        let webtoon = opened.webtoon
        let item = try #require(webtoon.anchor?.item)
        var touching = false
        webtoon.isUserTouchingOverride = { touching }
        // the user puts a finger down once the new chapter is in
        webtoon.onSectionsMutated = { touching = true }
        await webtoon.appendNextChapter()
        webtoon.onSectionsMutated = nil
        try await Task.sleep(for: .milliseconds(500))
        try expectStill(opened, readingKey: "d3", readingItem: item, sections: ["d1", "d2", "d3", "d4"], "touching")
        // lets go: the end of the scroll takes the trim that was left
        touching = false
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await waitUntil { webtoon.chapters.count == 3 }
        try expectStill(opened, readingKey: "d3", readingItem: item, sections: ["d2", "d3", "d4"], "after letting go")
        await opened.close()
    }

    // MARK: - SUWA-39 ronda 2

    /// A gate the test opens (a held `pagesLoadGate`).
    private actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            isOpen = true
            let continuations = waiting
            waiting = []
            for continuation in continuations {
                continuation.resume()
            }
        }
    }

    /// Whether the chapter is completed in the history, waiting up to `seconds` for it to be saved.
    private func completedInHistory(_ id: ChapterIdentifier, seconds: Double = 5) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(Int(seconds * 1000)) {
            if await storedProgress(id).completed { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    /// The lines of the journal for the chapter that start with `prefix` (the reader's own notes).
    private func journalLines(_ id: ChapterIdentifier, startingWith prefix: String) -> [String] {
        CompletionJournal.lines().compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 5, fields[1] == id.sourceKey, fields[2] == id.mangaKey, fields[3] == id.chapterKey, fields[4].hasPrefix(prefix) else {
                return nil
            }
            return fields[4]
        }
    }

    /// The user reads down: a drag at a time, each one to the page `rows` says (in order), in `section`.
    private func readsDown(_ opened: Opened, rows: [Int], section: Int = 0) async throws {
        for row in rows {
            try userScrolls(opened, toRow: row, section: section, at: 0.5)
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    /// R2-I1: pages of about 150 pt on an iPad's screen (1024 high): opened at page 1, the page the first drag tells is
    /// the one in the middle of the screen, about the fifth. That is not a jump: the screen it opened at showed them.
    /// Reading down with real drags to the final transition completes the chapter.
    @Test(.timeLimit(.minutes(2))) func goingDownShortPagesOnAnIPadScreenCompletesTheChapter() async throws {
        let opened = try await open(
            mangaKey: "paginascortas", startPage: 1, holding: { _ in false }, chain: ["e1"], startKey: "e1",
            windowSize: CGSize(width: 768, height: 1024), pageCount: 30, pageSize: { _, _ in CGSize(width: 768, height: 150) }
        )
        let chapterId = opened.ids[0]
        // short pages: seven of them, about, fit in the screen it opened at
        let seventh = try opened.frame(row: 7, section: 0)
        let screenHeight = opened.webtoon.collectionNode.bounds.height
        try #require(
            seventh.height < 200 && seventh.minY - opened.webtoon.collectionNode.contentOffset.y < screenHeight,
            "the pages are not short: \(seventh), the screen is \(screenHeight) high"
        )
        try await readsDown(opened, rows: Array(5...30))
        try await readsDown(opened, rows: [31])
        let completed = await completedInHistory(chapterId)
        let refusals = journalLines(chapterId, startingWith: "webtoon: no completa")
        #expect(completed, "not completed; the journal says \(refusals); at page \(opened.reader.currentPage)")
        #expect(refusals.isEmpty, "\(refusals)")
        await opened.close()
    }

    /// R2-I2: `setChapter` puts the new chapter in `chapters` at once and the old pages stay until the new ones come
    /// (seconds, with a WebView). A drag in that time must not anchor the new chapter on the old chapter's pages: no
    /// anchor, no page reported for the new chapter, and its descent goes on when the pages come.
    @Test(.timeLimit(.minutes(2))) func aDragWhileTheNewChapterLoadsDoesNotAnchorItOnTheOldPages() async throws {
        let opened = try await open(mangaKey: "cargandoarrastre", startPage: 6, holding: { _ in false }, chain: ["d1", "d2"], startKey: "d1")
        let webtoon = opened.webtoon
        try await settle(opened)
        try preload(opened, "d2")
        let gate = Gate()
        webtoon.pagesLoadGate = { await gate.wait() }
        let next = try #require(opened.chain.first { $0.key == "d2" })
        opened.reader.setChapter(next)
        opened.reader.loadCurrentChapter()
        try await Task.sleep(for: .milliseconds(500))
        try #require(webtoon.chapters.map(\.key) == ["d2"], "\(webtoon.chapters.map(\.key))")
        try #require(opened.sections == 1, "the collection has \(opened.sections) sections")
        // the user drags on the old pages
        try userScrolls(opened, toRow: 8, section: 0, at: 0.5)
        try await Task.sleep(for: .milliseconds(500))
        #expect(webtoon.anchor == nil, "anchored on the old pages: \(String(describing: webtoon.anchor))")
        #expect(opened.reader.currentPage < 1, "the new chapter was told at page \(opened.reader.currentPage)")
        await gate.open()
        webtoon.pagesLoadGate = nil
        try await waitUntil { webtoon.anchor?.chapterKey == "d2" }
        try #require(webtoon.anchor?.chapterKey == "d2", "d2 did not open: \(String(describing: webtoon.anchor))")
        // its descent goes on: reading it down to the end completes it
        try await readsDown(opened, rows: Array(2...12))
        try await readsDown(opened, rows: [13])
        let completed = await completedInHistory(opened.ids[1])
        #expect(completed, "d2 not completed: \(journalLines(opened.ids[1], startingWith: "webtoon:"))")
        await opened.close()
    }

    /// R2-m2: a batch that never comes back (the chapter in, the collection not told) must not freeze the reader for
    /// good: opening another chapter starts from nothing, and its pages are told and it is completed.
    @Test(.timeLimit(.minutes(2))) func aBatchThatNeverComesBackDoesNotFreezeTheNextChapter() async throws {
        let opened = try await open(mangaKey: "lotecolgado", startPage: 6, holding: { _ in false }, chain: ["d1", "d2", "d3", "d4"], startKey: "d1")
        let webtoon = opened.webtoon
        try await settle(opened)
        try preload(opened, "d2")
        webtoon.sectionBatchGate = { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
        // the end of the scroll asks for the next chapter by the normal way (`checkInfiniteLoad`): the batch never comes
        // back, so its load stays «loading» (SUWA-39 R3-H3)
        try await scrollsToTheEnd(opened)
        try await waitUntil(seconds: 5) { webtoon.isChangingSections }
        try #require(webtoon.isChangingSections, "the change of the sections did not start")
        webtoon.sectionBatchGate = nil
        // another chapter is opened
        try preload(opened, "d3")
        let third = try #require(opened.chain.first { $0.key == "d3" })
        opened.reader.setChapter(third)
        opened.reader.loadCurrentChapter()
        try await waitUntil { webtoon.anchor?.chapterKey == "d3" }
        try #require(webtoon.anchor?.chapterKey == "d3", "d3 did not open: \(String(describing: webtoon.anchor))")
        #expect(!webtoon.isChangingSections, "the change that never came back still holds the reader")
        try await readsDown(opened, rows: [2, 3])
        #expect(opened.reader.currentPage == 3, "the new chapter is at page \(opened.reader.currentPage)")
        try await readsDown(opened, rows: Array(4...12))
        try await readsDown(opened, rows: [13])
        let completed = await completedInHistory(opened.ids[2])
        #expect(completed, "d3 not completed: \(journalLines(opened.ids[2], startingWith: "webtoon:"))")
        // R3-H3: the load that never came back no longer holds the reader: at the end of d3, by the normal way
        // (`checkInfiniteLoad`, not `appendNextChapter()` by hand), the next chapter comes in
        try preload(opened, "d4")
        try await scrollsToTheEnd(opened)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["d3", "d4"] }
        #expect(webtoon.chapters.map(\.key) == ["d3", "d4"], "the chapters are \(webtoon.chapters.map(\.key))")
        await opened.close()
    }

    /// The user drags to the very end: the bottom of the screen at the end of the content, the final transition entirely
    /// on screen and the middle of the screen still on the last page. That is the reader's own completion
    /// (`checkInfiniteLoad`), not a page report.
    /// The pages on screen are those of the new offset when the drag ends (it takes the collection a moment, as it does
    /// the real drag: its end is after many frames).
    private func scrollsToTheEnd(_ opened: Opened) async throws {
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollView.setContentOffset(
            CGPoint(x: 0, y: webtoon.collectionNode.view.contentSize.height - webtoon.collectionNode.bounds.height),
            animated: false
        )
        try await Task.sleep(for: .milliseconds(500))
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
    }

    /// R2 limpieza / T2: the user jumps down without the slider (2 → 11 of 12) and goes on to the very end, where the
    /// reader sees the final transition by itself (`checkInfiniteLoad`, not a page report): the chapter is not
    /// completed, the journal says why (once) and, with a refusal, does not note «webtoon: transición final» before it.
    @Test(.timeLimit(.minutes(2))) func aJumpWithoutTheSliderThenTheFinalTransitionDoesNotCompleteNorNoteTheEnd() async throws {
        let opened = try await open(mangaKey: "saltofinal", startPage: 2, holding: { _ in false }, chain: ["f1"], startKey: "f1")
        let chapterId = opened.ids[0]
        let webtoon = opened.webtoon
        try await readsDown(opened, rows: [11, 12])
        try await scrollsToTheEnd(opened)
        try await Task.sleep(for: .seconds(2))
        // the moment is the one: the final transition whole on screen, the page reported the last one (not the transition)
        let last = webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        let transition = try opened.frame(row: last, section: 0)
        let viewport = CGRect(origin: webtoon.collectionNode.contentOffset, size: webtoon.collectionNode.bounds.size)
        try #require(
            transition.minY >= viewport.minY - 1 && transition.maxY <= viewport.maxY + 1,
            "the final transition is not whole on screen: \(transition) in \(viewport)"
        )
        try #require(opened.reader.currentPage == 12, "the reader is at page \(opened.reader.currentPage)")
        #expect(await storedProgress(chapterId).completed == false, "completed after a jump from page 2 to 11")
        #expect(journalLines(chapterId, startingWith: "webtoon: no completa") == ["webtoon: no completa, salto 2→11"])
        #expect(journalLines(chapterId, startingWith: "webtoon: transición final").isEmpty, "the end was noted before the refusal")
        await opened.close()
    }

    /// T1: while the sections change the collection has other sections than the arrays: what `checkInfiniteLoad` reads
    /// from them (a transition fully on screen at the end of the chapters) is not the reader's. In the middle of the
    /// trim of the first chapter, with the collection's last transition of d3 on screen and the reader moved on to d4
    /// (the iPad's «página visible 0 de 32»), the end of a scroll completes nothing and notes nothing.
    @Test(.timeLimit(.minutes(2))) func theEndOfAScrollInTheMiddleOfAChangeOfSectionsNeitherCompletesNorNotesTheEnd() async throws {
        let opened = try await readingTheThirdOfThree("finencambio", preloadingTheNext: false)
        let webtoon = opened.webtoon
        // the user goes to d3's final transition, whole on screen (there is no d4 yet: it is not asked for)
        let lastItem = webtoon.collectionNode.numberOfItems(inSection: 2) - 1
        try userScrolls(opened, toRow: lastItem, section: 2, at: 0.5)
        try await Task.sleep(for: .seconds(1))
        try #require(opened.reader.chapter.key == "d3")
        try await settle(opened)
        try preload(opened, "d4")
        let d4 = opened.ids[3]
        var calls = 0
        var armed = false
        webtoon.onSectionsMutated = {
            calls += 1
            // the second one is the trim: the arrays are [d2, d3, d4] and the collection [d1, d2, d3, d4]
            guard calls == 2 else { return }
            webtoon.moveNextChapter()
            // d4 has been gone down (its pages told one after the other): the reader would complete it
            for page in 1...opened.pageCount {
                opened.reader.setCurrentPage(page, position: nil)
            }
            let viewport = CGRect(origin: webtoon.collectionNode.contentOffset, size: webtoon.collectionNode.bounds.size)
            let transition = try? opened.frame(row: lastItem, section: 2)
            armed = webtoon.chapters.map(\.key) == ["d2", "d3", "d4"] && opened.sections == 4 && webtoon.chapter?.key == "d4"
                && transition.map { $0.minY >= viewport.minY - 1 && $0.maxY <= viewport.maxY + 1 } == true
            webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        }
        await webtoon.appendNextChapter()
        webtoon.onSectionsMutated = nil
        try await Task.sleep(for: .seconds(2))
        #expect(armed, "the moment was not the one: chapters \(webtoon.chapters.map(\.key)), sections \(opened.sections)")
        #expect(journalLines(d4, startingWith: "webtoon: transición final").isEmpty, "the end was noted in the middle of the change")
        #expect(await storedProgress(d4).completed == false, "completed in the middle of the change")
        await opened.close()
    }

    /// T3: the slider from one end of the chapter to the other, through the slider's own handlers (not `sliderJump` by
    /// hand): letting go of it is deliberate, so from there going down to the final transition completes the chapter.
    @Test(.timeLimit(.minutes(2))) func theSliderFromEndToEndAndGoingDownCompletes() async throws {
        let opened = try await open(mangaKey: "barrapuntaapunta", startPage: 1, holding: { _ in false }, chain: ["g1"], startKey: "g1")
        let chapterId = opened.ids[0]
        let slider = opened.reader.pageSlider
        slider.currentValue = 0.92
        opened.reader.sliderMoved(slider)
        opened.reader.sliderStopped(slider)
        try await Task.sleep(for: .seconds(1))
        let page = opened.reader.currentPage
        try #require(page >= 10, "the slider dropped the user at page \(page)")
        try await readsDown(opened, rows: Array((page + 1)...12))
        try await readsDown(opened, rows: [13])
        let completed = await completedInHistory(chapterId)
        #expect(completed, "not completed after the slider: \(journalLines(chapterId, startingWith: "webtoon:"))")
        #expect(journalLines(chapterId, startingWith: "webtoon: no completa").isEmpty)
        await opened.close()
    }

    /// T5: the user touches the content while the previous chapter comes in above: the last chapter is not trimmed
    /// (the screen would move under the finger); at the end of the next scroll it is.
    @Test(.timeLimit(.minutes(2))) func thePrependWaitsWhileTheUserIsTouchingAndTrimsAfterwards() async throws {
        let opened = try await readingTheFirstOfThree("recortetocandoprepend")
        let webtoon = opened.webtoon
        let item = try #require(webtoon.anchor?.item)
        var touching = false
        webtoon.isUserTouchingOverride = { touching }
        // the user puts a finger down once the previous chapter is in
        webtoon.onSectionsMutated = { touching = true }
        await webtoon.prependPreviousChapter()
        webtoon.onSectionsMutated = nil
        try await Task.sleep(for: .milliseconds(500))
        try expectStill(opened, readingKey: "d2", readingItem: item, sections: ["d1", "d2", "d3", "d4"], "touching")
        touching = false
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await waitUntil { webtoon.chapters.count == 3 }
        try expectStill(opened, readingKey: "d2", readingItem: item, sections: ["d1", "d2", "d3"], "after letting go")
        await opened.close()
    }


    // MARK: - SUWA-39 ronda 3

    /// R3-H1: a chapter of `pageCount` pages of `pageHeight` pt on an iPad's screen (`window`), opened at `startPage`:
    /// the pages from there to the last one all show on the screen it opened at (the final transition is a square as wide
    /// as the screen, so it shows whole only when `transitionWhole`).
    private func aShortChapterOnAnIPad(
        _ mangaKey: String,
        pageCount: Int,
        startPage: Int,
        window: CGSize = CGSize(width: 768, height: 1024),
        pageHeight: CGFloat = 150,
        transitionWhole: Bool = false
    ) async throws -> Opened {
        let opened = try await open(
            mangaKey: mangaKey, startPage: startPage, holding: { _ in false }, chain: ["h1"], startKey: "h1",
            windowSize: window, pageCount: pageCount, pageSize: { _, _ in CGSize(width: window.width, height: pageHeight) }
        )
        let webtoon = opened.webtoon
        let viewport = CGRect(origin: webtoon.collectionNode.contentOffset, size: webtoon.collectionNode.bounds.size)
        try #require(webtoon.lowestVisiblePage() == pageCount, "the opening screen shows down to page \(String(describing: webtoon.lowestVisiblePage())), not \(pageCount): \(viewport)")
        let last = webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        let transition = try opened.frame(row: last, section: 0)
        if transitionWhole {
            try #require(
                transition.minY >= viewport.minY - 1 && transition.maxY <= viewport.maxY + 1,
                "the final transition is not whole on the opening screen: \(transition) in \(viewport)"
            )
        } else {
            try #require(transition.maxY > viewport.maxY + 1, "the final transition is whole on the opening screen: \(transition) in \(viewport)")
        }
        try #require(opened.reader.currentPage == startPage, "opened at page \(opened.reader.currentPage), not at \(startPage)")
        return opened
    }

    /// The user puts a finger on the content and lets go (the chapter fits in the screen: there is nothing to move).
    private func touchesAndLetsGo(_ opened: Opened) {
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
    }

    /// R3-H1 (i): 5 pages of 150 pt on an iPad, opened at the first: the screen shows all of them. The user drags up to
    /// the end in one go (the final transition whole, the middle of the screen in it) and lets go: the screen it opened
    /// at does not complete the chapter. The last page and the one before it only count with a real page report going
    /// down.
    @Test(.timeLimit(.minutes(2))) func aShortChapterWhoseEndShowsWhenItOpensIsNotCompletedByTheFirstTouch() async throws {
        let opened = try await aShortChapterOnAnIPad("cortoabrir", pageCount: 5, startPage: 1)
        let chapterId = opened.ids[0]
        try await scrollsToTheEnd(opened)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(await storedProgress(chapterId).completed == false, "completed by the screen it opened at; the journal says \(notes); at page \(opened.reader.currentPage)")
        #expect(journalLines(chapterId, startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }

    /// R3-H1 (ii), protector (born green): the same chapter read down for real, page after page, to the transition:
    /// completed.
    @Test(.timeLimit(.minutes(2))) func goingDownTheShortChapterForRealToItsTransitionCompletes() async throws {
        let opened = try await aShortChapterOnAnIPad("cortobajar", pageCount: 5, startPage: 1)
        let chapterId = opened.ids[0]
        try await readsDown(opened, rows: [2, 3, 4, 5])
        try await readsDown(opened, rows: [6])
        let completed = await completedInHistory(chapterId)
        let refusals = journalLines(chapterId, startingWith: "webtoon: no completa")
        #expect(completed, "not completed; the journal says \(refusals); at page \(opened.reader.currentPage)")
        #expect(refusals.isEmpty, "\(refusals)")
        await opened.close()
    }

    /// R3-H1 (iii): reopened at total − 3 (page 5 of 8, 80 pt pages on a 1024×1366 iPad) with everything down to the
    /// final transition, whole, in view, and letting go without going down: not completed.
    @Test(.timeLimit(.minutes(2))) func reopeningThreePagesFromTheEndWithEverythingInViewAndLettingGoDoesNotComplete() async throws {
        let opened = try await aShortChapterOnAnIPad(
            "cortoreabrir", pageCount: 8, startPage: 5, window: CGSize(width: 1024, height: 1366), pageHeight: 80, transitionWhole: true
        )
        let chapterId = opened.ids[0]
        touchesAndLetsGo(opened)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(await storedProgress(chapterId).completed == false, "completed by letting go at page 5 of 8; the journal says \(notes)")
        #expect(journalLines(chapterId, startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }


    // MARK: - SUWA-39 ronda 3, H2

    /// R3-H2: j1 (17 pages) with its final transition whole on screen; then the reader is told j2 (40 pages), which opens
    /// at `openAt`, and its pages are held: until they come `chapters` is [j2] and the pages, the collection and the toolbar
    /// are j1's.
    /// SUWA-41 M2 (A7): `chain`, `window`, and the number and size of j2's pages can be others (defaults: as before).
    private func theNewChapterLoadingOverTheEndOfTheOld(
        _ mangaKey: String,
        openAt: Int,
        gate: Gate,
        chain: [String] = ["j1", "j2"],
        window: CGSize = CGSize(width: 402, height: 874),
        nextPageCount: Int = 40,
        nextPageSize: (@Sendable (String, Int) -> CGSize)? = nil,
        oldEndOnScreen: Bool = true
    ) async throws -> Opened {
        let opened = try await open(
            mangaKey: mangaKey, startPage: oldEndOnScreen ? 16 : 3, holding: { _ in false }, chain: chain, startKey: "j1",
            windowSize: window, pageCount: 17
        )
        let webtoon = opened.webtoon
        if oldEndOnScreen {
            try await scrollsToTheEnd(opened)
            try await Task.sleep(for: .seconds(2))
        }
        let next = try #require(opened.chain.first { $0.key == "j2" })
        await DataRepositories.shared.history.savePage(PageSave(chapter: opened.ids[1], page: openAt, totalPages: nextPageCount))
        webtoon.viewModel.preloadedChapter = next
        webtoon.viewModel.preloadedPages = try Self.pages(
            sourceKey: opened.sourceKey, chapterKey: "j2", in: opened.directory, count: nextPageCount, size: nextPageSize
        )
        webtoon.pagesLoadGate = { await gate.wait() }
        opened.reader.setChapter(next)
        opened.reader.loadCurrentChapter()
        try await Task.sleep(for: .milliseconds(500))
        try #require(webtoon.chapters.map(\.key) == ["j2"], "\(webtoon.chapters.map(\.key))")
        try #require(opened.sections == 1, "the collection has \(opened.sections) sections")
        // j1's final transition is still whole on the screen
        let last = webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        let transition = try opened.frame(row: last, section: 0)
        let viewport = CGRect(origin: webtoon.collectionNode.contentOffset, size: webtoon.collectionNode.bounds.size)
        try #require(
            !oldEndOnScreen || (transition.minY >= viewport.minY - 1 && transition.maxY <= viewport.maxY + 1),
            "the old final transition is not whole on screen: \(transition) in \(viewport)"
        )
        return opened
    }

    /// The pages of the new chapter come: the reader opens it.
    private func theNewChapterComes(_ opened: Opened, gate: Gate) async throws {
        await gate.open()
        opened.webtoon.pagesLoadGate = nil
        try await waitUntil { opened.webtoon.anchor?.chapterKey == "j2" }
    }

    /// R3-H2 (i): j2 opens at page 20 and the old transition is on screen: the end of a scroll completes nothing.
    @Test(.timeLimit(.minutes(2))) func theEndOfAScrollOverTheOldTransitionWhileTheNewChapterLoadsDoesNotCompleteIt() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld("cargandofin", openAt: 20, gate: gate)
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(await storedProgress(opened.ids[1]).completed == false, "j2 completed by the old chapter's end; the journal says \(notes)")
        try await theNewChapterComes(opened, gate: gate)
        await opened.close()
    }

    /// R3-H2 (i), the other way in: a page turn by tap ends with the end of its animation.
    @Test(.timeLimit(.minutes(2))) func aPageTurnTapOverTheOldTransitionWhileTheNewChapterLoadsDoesNotCompleteIt() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld("cargandotoque", openAt: 20, gate: gate)
        let webtoon = opened.webtoon
        webtoon.moveRight()
        webtoon.scrollViewDidEndScrollingAnimation(webtoon.scrollView)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(await storedProgress(opened.ids[1]).completed == false, "j2 completed by the old chapter's end; the journal says \(notes)")
        try await theNewChapterComes(opened, gate: gate)
        await opened.close()
    }

    /// R3-H2 (ii): j2 opens at page 3: it is not completed and the journal does not say «no completa» about it either
    /// (the old chapter's end is not its end).
    @Test(.timeLimit(.minutes(2))) func theOldTransitionWhileTheNewChapterLoadsAtPage3NeitherCompletesNorNotesAnything() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld("cargandotres", openAt: 3, gate: gate)
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        webtoon.moveRight()
        webtoon.scrollViewDidEndScrollingAnimation(webtoon.scrollView)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(await storedProgress(opened.ids[1]).completed == false, "j2 completed by the old chapter's end")
        #expect(notes.isEmpty, "the journal says \(notes) about j2")
        try await theNewChapterComes(opened, gate: gate)
        await opened.close()
    }


    // MARK: - SUWA-39 ronda 3, H4

    /// R3-H4: the slider on short pages (150 pt on an iPad's screen): letting go of it drops the user at a page and the
    /// screen shows the ones below it. The first drag that follows tells the page in the middle of the screen, which is
    /// beyond the margin from the page the slider reported but not from the last one the screen showed: not a jump. It
    /// kills the mutant that does not tell the screen when the slider is let go (after a first touch: before it, the opening
    /// screen's pending report would tell the screen the slider dropped them at on the next touch anyway).
    @Test(.timeLimit(.minutes(2))) func theSliderOnShortPagesCountsWhatTheScreenShowsWhereItDropsTheUser() async throws {
        let opened = try await open(
            mangaKey: "barracorta", startPage: 1, holding: { _ in false }, chain: ["k1"], startKey: "k1",
            windowSize: CGSize(width: 768, height: 1024), pageCount: 30, pageSize: { _, _ in CGSize(width: 768, height: 150) }
        )
        let chapterId = opened.ids[0]
        // the user moves first (a drag of a page): the screen it opened at has been told, so what tells the screen where the
        // slider drops them is the slider itself and not that first touch
        try await readsDown(opened, rows: [3])
        let slider = opened.reader.pageSlider
        slider.currentValue = 0.2
        opened.reader.sliderMoved(slider)
        // the finger stays on the slider a moment: the pages where it dropped are measured (they shrink from their
        // provisional height to 150 pt) and the screen shows the ones below
        try await Task.sleep(for: .seconds(2))
        opened.reader.sliderStopped(slider)
        try await Task.sleep(for: .seconds(1))
        let page = opened.reader.currentPage
        let lowest = try #require(opened.webtoon.lowestVisiblePage(), "no page on screen after the slider")
        try #require(lowest - page >= 3, "the screen after the slider shows pages \(page)...\(lowest): too few for the test")
        try #require(lowest + 1 < 30, "the slider dropped the user too low: \(page)...\(lowest)")
        // the first drag: the middle of the screen at the page below the lowest one the screen showed
        try await readsDown(opened, rows: [lowest + 1])
        try await readsDown(opened, rows: Array((lowest + 2)...30))
        try await readsDown(opened, rows: [31])
        let completed = await completedInHistory(chapterId)
        let refusals = journalLines(chapterId, startingWith: "webtoon: no completa")
        #expect(completed, "not completed after the slider (dropped at \(page), screen down to \(lowest)); the journal says \(refusals)")
        #expect(refusals.isEmpty, "\(refusals)")
        await opened.close()
    }

    // MARK: - SUWA-41 M3: the load of before `setChapter` and the indicator of the load of after

    /// An `adjacentPreloadGate` that holds each call until the test lets that call go (by its number, from 1): `entries`
    /// says how many calls came in, so a third load that should not start is seen as a third entry.
    private final class CallGates: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
        private var released: Set<Int> = []

        var entries: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                count += 1
                let number = count
                if released.contains(number) {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiting[number] = continuation
                lock.unlock()
            }
        }

        func release(_ number: Int) {
            lock.lock()
            released.insert(number)
            let continuation = waiting.removeValue(forKey: number)
            lock.unlock()
            continuation?.resume()
        }
    }

    /// M3 (T7): a load of the next chapter from before `setChapter` ends while another one, of the chapter `setChapter`
    /// opened, is going: it must not free the other one's indicator (a third load would start, and the trim could run
    /// with one half done). Both waits are alive at once: the first one is let go alone.
    @Test(.timeLimit(.minutes(2))) func aLoadOfTheNextChapterFromBeforeSetChapterDoesNotFreeTheIndicatorOfTheOneGoingOn() async throws {
        let opened = try await open(mangaKey: "cargaviejasig", startPage: 6, holding: { _ in false }, chain: ["m1", "m2", "m3", "m4"], startKey: "m1")
        let webtoon = opened.webtoon
        let gates = CallGates()
        webtoon.adjacentPreloadGate = { await gates.wait() }
        try await settle(opened)
        // m1's end: the next chapter is asked for and its load waits at the gate (call 1)
        try await scrollsToTheEnd(opened)
        try await waitUntil { gates.entries >= 1 }
        try #require(gates.entries == 1, "calls at the gate: \(gates.entries)")
        try #require(webtoon.isLoadingNext, "the first load is not going on")
        // the reader opens m2: the load of before no longer counts
        try preload(opened, "m2")
        let m2 = try #require(opened.chain.first { $0.key == "m2" })
        opened.reader.setChapter(m2)
        opened.reader.loadCurrentChapter()
        try await waitUntil { webtoon.anchor?.chapterKey == "m2" }
        try #require(webtoon.anchor?.chapterKey == "m2", "m2 did not open: \(String(describing: webtoon.anchor))")
        try #require(!webtoon.isLoadingNext, "setChapter did not free the indicator")
        try #require(gates.entries == 1, "calls at the gate after opening m2: \(gates.entries)")
        // m2's end: its next chapter is asked for and its load waits too (call 2)
        try preload(opened, "m3")
        try await scrollsToTheEnd(opened)
        try await waitUntil { gates.entries >= 2 }
        try #require(gates.entries == 2, "calls at the gate: \(gates.entries)")
        try #require(webtoon.isLoadingNext, "the load of m2's next chapter is not going on")
        // the first load ends, alone
        gates.release(1)
        try await Task.sleep(for: .seconds(2))
        #expect(webtoon.isLoadingNext, "the load of before setChapter freed the indicator of the one going on")
        // the end of another scroll does not start a third load
        try await scrollsToTheEnd(opened)
        try await Task.sleep(for: .seconds(1))
        #expect(gates.entries == 2, "a third load started: \(gates.entries) calls at the gate")
        // the second load ends: m3 comes in (the first one took the preloaded slot with its own chapter)
        try preload(opened, "m3")
        gates.release(2)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["m2", "m3"] }
        #expect(webtoon.chapters.map(\.key) == ["m2", "m3"], "the chapters are \(webtoon.chapters.map(\.key))")
        #expect(!webtoon.isLoadingNext, "the indicator is still up after the load ended")
        await opened.close()
    }

    /// M3 (T7b, A9): the load of before `setChapter` that comes back after the same chapter was opened again (its pages
    /// still the old ones while the new ones load) does not put its chapter in: the arrays would say `[n1, n2]` over the
    /// pages of before.
    @Test(.timeLimit(.minutes(2))) func aLoadFromBeforeReopeningTheSameChapterDoesNotPutItsChapterIn() async throws {
        let opened = try await open(mangaKey: "cargaviejamisma", startPage: 6, holding: { _ in false }, chain: ["n1", "n2"], startKey: "n1")
        let webtoon = opened.webtoon
        let gates = CallGates()
        webtoon.adjacentPreloadGate = { await gates.wait() }
        try await settle(opened)
        try await scrollsToTheEnd(opened)
        try await waitUntil { gates.entries >= 1 }
        try #require(gates.entries == 1 && webtoon.isLoadingNext, "the load did not start: \(gates.entries) calls")
        // the same chapter is opened again, and its pages are late
        let n1 = try #require(opened.chain.first { $0.key == "n1" })
        try preload(opened, "n1")
        let pagesGate = Gate()
        webtoon.pagesLoadGate = { await pagesGate.wait() }
        webtoon.setChapter(n1, startPage: 6)
        try await Task.sleep(for: .milliseconds(300))
        try #require(webtoon.chapters.map(\.key) == ["n1"] && opened.sections == 1, "\(webtoon.chapters.map(\.key)), \(opened.sections) sections")
        // the load of before comes back with its chapter
        try preload(opened, "n2")
        gates.release(1)
        try await Task.sleep(for: .seconds(2))
        #expect(webtoon.chapters.map(\.key) == ["n1"], "the load of before put its chapter in: \(webtoon.chapters.map(\.key))")
        #expect(opened.sections == 1, "the collection has \(opened.sections) sections")
        // the pages of the reopened chapter come: it reads and brings its next one in as any other
        try preload(opened, "n1")
        await pagesGate.open()
        webtoon.pagesLoadGate = nil
        try await waitUntil { webtoon.anchor?.chapterKey == "n1" }
        try #require(webtoon.anchor?.chapterKey == "n1", "n1 did not open again: \(String(describing: webtoon.anchor))")
        try await settle(opened)
        try preload(opened, "n2")
        try await scrollsToTheEnd(opened)
        try await waitUntil { gates.entries >= 2 }
        try #require(gates.entries == 2, "calls at the gate: \(gates.entries)")
        gates.release(2)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["n1", "n2"] }
        #expect(webtoon.chapters.map(\.key) == ["n1", "n2"], "the chapters are \(webtoon.chapters.map(\.key))")
        await opened.close()
    }

    /// M3 (T8): the same as T7 with the previous chapter (the top of the chapter: `isLoadingPrevious`).
    @Test(.timeLimit(.minutes(2))) func aLoadOfThePreviousChapterFromBeforeSetChapterDoesNotFreeTheIndicatorOfTheOneGoingOn() async throws {
        let opened = try await open(
            mangaKey: "cargaviejaprev", startPage: 6, holding: { _ in false }, chain: ["p1", "p2", "p3", "p4"], startKey: "p3"
        )
        let webtoon = opened.webtoon
        let gates = CallGates()
        webtoon.adjacentPreloadGate = { await gates.wait() }
        try await settle(opened)
        // p3's top: the previous chapter is asked for and its load waits at the gate (call 1)
        try userScrolls(opened, toRow: 0, section: 0, at: 0.6)
        try await waitUntil { gates.entries >= 1 }
        try #require(gates.entries == 1, "calls at the gate: \(gates.entries)")
        try #require(webtoon.isLoadingPrevious, "the first load is not going on")
        // the reader opens p2: the load of before no longer counts
        try preload(opened, "p2")
        let p2 = try #require(opened.chain.first { $0.key == "p2" })
        opened.reader.setChapter(p2)
        opened.reader.loadCurrentChapter()
        try await waitUntil { webtoon.anchor?.chapterKey == "p2" }
        try #require(webtoon.anchor?.chapterKey == "p2", "p2 did not open: \(String(describing: webtoon.anchor))")
        try #require(!webtoon.isLoadingPrevious, "setChapter did not free the indicator")
        try #require(gates.entries == 1, "calls at the gate after opening p2: \(gates.entries)")
        // p2's top: its previous chapter is asked for and its load waits too (call 2)
        try preload(opened, "p1")
        try userScrolls(opened, toRow: 0, section: 0, at: 0.6)
        try await waitUntil { gates.entries >= 2 }
        try #require(gates.entries == 2, "calls at the gate: \(gates.entries)")
        try #require(webtoon.isLoadingPrevious, "the load of p2's previous chapter is not going on")
        // the first load ends, alone
        gates.release(1)
        try await Task.sleep(for: .seconds(2))
        #expect(webtoon.isLoadingPrevious, "the load of before setChapter freed the indicator of the one going on")
        // the end of another scroll up there does not start a third load
        try userScrolls(opened, toRow: 0, section: 0, at: 0.6)
        try await Task.sleep(for: .seconds(1))
        #expect(gates.entries == 2, "a third load started: \(gates.entries) calls at the gate")
        // the second load ends: p1 comes in
        try preload(opened, "p1")
        gates.release(2)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["p1", "p2"] }
        #expect(webtoon.chapters.map(\.key) == ["p1", "p2"], "the chapters are \(webtoon.chapters.map(\.key))")
        #expect(!webtoon.isLoadingPrevious, "the indicator is still up after the load ended")
        await opened.close()
    }

    // MARK: - SUWA-41 M2: the retry after the new chapter loads completes nothing without a gesture

    private static let anIPad = CGSize(width: 768, height: 1024)
    private static let shortPagesOfAnIPad: @Sendable (String, Int) -> CGSize = { _, _ in CGSize(width: 768, height: 150) }

    /// j2's final transition is whole on the screen (the precondition of M2: with no gesture on it, it would complete).
    private func requireTheTransitionOfTheNewChapterWhole(_ opened: Opened) throws {
        let webtoon = opened.webtoon
        let section = try #require(webtoon.chapters.firstIndex { $0.key == "j2" }, "j2 is not in the reader: \(webtoon.chapters.map(\.key))")
        let last = webtoon.collectionNode.numberOfItems(inSection: section) - 1
        let transition = try opened.frame(row: last, section: section)
        let viewport = CGRect(origin: webtoon.collectionNode.contentOffset, size: webtoon.collectionNode.bounds.size)
        try #require(
            transition.minY >= viewport.minY - 1 && transition.maxY <= viewport.maxY + 1,
            "j2's final transition is not whole on screen: \(transition) in \(viewport)"
        )
    }

    /// M2 (T4): j2 is a chapter of one page of 50 pt on the phone's screen (402×874): all of it, both transitions included,
    /// is in the first layout, so its final transition is whole on screen the moment its pages come. A scroll end over j1's
    /// old pages was skipped meanwhile, and the retry that makes it again when the pages come completes j2 with no gesture
    /// on it (the gesture that was skipped was on j1). Nothing completes it and nothing is noted: not by the retry, and not
    /// by the end of a scroll that the system makes by itself.
    @Test(.timeLimit(.minutes(2))) func theRetryAfterTheNewChapterLoadsDoesNotCompleteItWithoutAGestureOnIt() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "reintentosingesto", openAt: 1, gate: gate, nextPageCount: 1, nextPageSize: { _, _ in CGSize(width: 402, height: 50) }
        )
        let webtoon = opened.webtoon
        // the end of a scroll while the pages come: skipped, to be made again when they come
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await theNewChapterComes(opened, gate: gate)
        webtoon.scrollViewDidEndScrollingAnimation(webtoon.scrollView)
        try await Task.sleep(for: .seconds(2))
        try requireTheTransitionOfTheNewChapterWhole(opened)
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(await storedProgress(opened.ids[1]).completed == false, "j2 completed with no gesture on it; the journal says \(notes)")
        #expect(journalLines(opened.ids[1], startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }

    /// M2 (T4 on the geometry the spec suggests): j2 (5 pages of 150 pt on an iPad) opens at its last page, its final
    /// transition whole on screen once the layout settles. The retry itself does not see the end yet (the cells of the end
    /// are not laid out when it runs), but the end of the scroll that the system makes right after (no gesture of the
    /// user's) checks it again and, without the fix, completes j2.
    @Test(.timeLimit(.minutes(2))) func theRetryAfterTheNewChapterLoadsOnAnIPadDoesNotCompleteItWithoutAGestureOnIt() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "reintentosingesto", openAt: 5, gate: gate, window: Self.anIPad, nextPageCount: 5, nextPageSize: Self.shortPagesOfAnIPad
        )
        let webtoon = opened.webtoon
        // the end of a scroll while the pages come: skipped, to be made again when they come
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await theNewChapterComes(opened, gate: gate)
        webtoon.scrollViewDidEndScrollingAnimation(webtoon.scrollView)
        try await Task.sleep(for: .seconds(2))
        try requireTheTransitionOfTheNewChapterWhole(opened)
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(await storedProgress(opened.ids[1]).completed == false, "j2 completed with no gesture on it; the journal says \(notes)")
        #expect(journalLines(opened.ids[1], startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }

    /// M2 (T4b, A6): the same, with j1 before j2 in the chain, brought in above by the retry itself (j2's chapter is one
    /// page of 50 pt on the phone: all of it, with both transitions, shows in the screen, so the top of the screen is the
    /// previous chapter's transition): the end of that change of sections checks the end again and must not complete j2 either.
    @Test(.timeLimit(.minutes(2))) func theRetryThatPutsThePreviousChapterInDoesNotCompleteTheNewChapterEither() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "reintentoprevio", openAt: 1, gate: gate, nextPageCount: 1, nextPageSize: { _, _ in CGSize(width: 402, height: 50) }
        )
        let webtoon = opened.webtoon
        // the previous chapter (j1) is there when the retry asks for it
        let j1 = try #require(opened.chain.first { $0.key == "j1" })
        let j1Pages = try Self.pages(sourceKey: opened.sourceKey, chapterKey: "j1", in: opened.directory, count: 17)
        webtoon.adjacentPreloadGate = {
            webtoon.viewModel.preloadedChapter = j1
            webtoon.viewModel.preloadedPages = j1Pages
        }
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await theNewChapterComes(opened, gate: gate)
        // the system ends the scroll that put the screen on the chapter (not a gesture of the user's): the load that waited
        // for the scroll to stop goes on
        webtoon.scrollViewDidEndScrollingAnimation(webtoon.scrollView)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["j1", "j2"] }
        try await Task.sleep(for: .seconds(2))
        try #require(webtoon.chapters.map(\.key) == ["j1", "j2"], "the retry did not put j1 in above: \(webtoon.chapters.map(\.key))")
        try requireTheTransitionOfTheNewChapterWhole(opened)
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(await storedProgress(opened.ids[1]).completed == false, "j2 completed with no gesture on it; the journal says \(notes)")
        #expect(journalLines(opened.ids[1], startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }

    /// M2 (T5, protector, born green): the retry goes on loading: with j3 after j2 in the chain, it comes in.
    @Test(.timeLimit(.minutes(2))) func theRetryAfterTheNewChapterLoadsStillBringsTheNextChapterIn() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "reintentosigue", openAt: 5, gate: gate, chain: ["j1", "j2", "j3"], window: Self.anIPad,
            nextPageCount: 5, nextPageSize: Self.shortPagesOfAnIPad
        )
        let webtoon = opened.webtoon
        let j3 = try #require(opened.chain.first { $0.key == "j3" })
        let j3Pages = try Self.pages(sourceKey: opened.sourceKey, chapterKey: "j3", in: opened.directory, count: 5, size: Self.shortPagesOfAnIPad)
        webtoon.adjacentPreloadGate = {
            webtoon.viewModel.preloadedChapter = j3
            webtoon.viewModel.preloadedPages = j3Pages
        }
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await theNewChapterComes(opened, gate: gate)
        // (the system ends the scroll that put the screen on the chapter, as in the test before)
        webtoon.scrollViewDidEndScrollingAnimation(webtoon.scrollView)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["j2", "j3"] }
        #expect(webtoon.chapters.map(\.key) == ["j2", "j3"], "the chapters are \(webtoon.chapters.map(\.key))")
        await opened.close()
    }

    /// M2 (T6, protector, born green): after the retry, the user's first real gesture on j2 (a touch, there is nothing to
    /// move: the screen is at the end) completes it.
    @Test(.timeLimit(.minutes(2))) func theFirstGestureOnTheNewChapterAfterTheRetryCompletesIt() async throws {
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "reintentogesto", openAt: 5, gate: gate, window: Self.anIPad, nextPageCount: 5, nextPageSize: Self.shortPagesOfAnIPad
        )
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await theNewChapterComes(opened, gate: gate)
        try await Task.sleep(for: .seconds(2))
        try requireTheTransitionOfTheNewChapterWhole(opened)
        touchesAndLetsGo(opened)
        let completed = await completedInHistory(opened.ids[1])
        #expect(completed, "j2 not completed by the touch; the journal says \(journalLines(opened.ids[1], startingWith: "webtoon:"))")
        await opened.close()
    }

    // MARK: - SUWA-41 M1: going down from an opening screen whose middle is already in the final transition

    /// 8 pages of 150 pt on an iPad, opened at the 6th (total − 2): the screen shows down to the end, the middle of it in
    /// the final transition, which is not whole yet.
    private func openedWithTheMiddleInTheTransition(
        _ mangaKey: String,
        pageHeight: CGFloat = 150,
        transitionWhole: Bool = false
    ) async throws -> Opened {
        let opened = try await aShortChapterOnAnIPad(mangaKey, pageCount: 8, startPage: 6, pageHeight: pageHeight, transitionWhole: transitionWhole)
        let middle = opened.webtoon.screenMiddlePage()
        try #require(middle == 9, "the middle of the opening screen is on page \(String(describing: middle)), not in the final transition (9)")
        return opened
    }

    /// The user drags the content `points` up the chapter (the content goes down: the screen goes up) and lets go.
    private func userGoesUp(_ opened: Opened, points: CGFloat) {
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: webtoon.collectionNode.contentOffset.y - points), animated: false)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
    }

    /// M1 (T1, J1 a): going down from the screen it opened at, whose middle is in the final transition, completes the
    /// chapter as if it had been read page by page.
    @Test(.timeLimit(.minutes(2))) func goingDownFromAnOpeningScreenWhoseMiddleIsInTheTransitionCompletesTheChapter() async throws {
        let opened = try await openedWithTheMiddleInTheTransition("centroentransicion")
        let chapterId = opened.ids[0]
        try await scrollsToTheEnd(opened)
        try await Task.sleep(for: .seconds(2))
        let completed = await completedInHistory(chapterId)
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(completed, "not completed; the journal says \(notes); at page \(opened.reader.currentPage)")
        #expect(journalLines(chapterId, startingWith: "webtoon: no completa").isEmpty, "\(notes)")
        await opened.close()
    }

    /// M1 (T1b, A1, protector): the page above the screen grows after the first gesture (re-measured), which moves the
    /// offset by more than the 30 pt the user then goes up; the user then goes up 30 pt: the screen did not go down,
    /// whatever the offset says, and nothing is completed.
    @Test(.timeLimit(.minutes(2))) func theScreenGoingUpWhilePagesAboveItGrowDoesNotCountAsGoingDown() async throws {
        let opened = try await open(
            mangaKey: "centrocrecenarriba", startPage: 6, holding: { name in (0..<5).contains { name == "h1-\($0).png" } },
            chain: ["h1"], startKey: "h1", windowSize: Self.anIPad, pageCount: 8,
            pageSize: { _, index in CGSize(width: 768, height: index < 5 ? 1800 : 150) }
        )
        let webtoon = opened.webtoon
        let chapterId = opened.ids[0]
        let middle = webtoon.screenMiddlePage()
        try #require(middle == 9, "the middle of the opening screen is on page \(String(describing: middle)), not in the final transition (9)")
        // the first gesture: the finger is down, nothing has moved
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        let before = try opened.frame(row: 5, section: 0).height
        let offsetBefore = webtoon.collectionNode.contentOffset.y
        // the page above the screen (the one the reader loads there) comes and grows
        opened.loader.release()
        try await waitUntil { try opened.frame(row: 5, section: 0).height > before + 100 }
        let after = try opened.frame(row: 5, section: 0).height
        try #require(after > before + 100, "page 5 did not grow: \(before) → \(after)")
        let offsetAfter = webtoon.collectionNode.contentOffset.y
        try #require(offsetAfter > offsetBefore + 100, "the pages above growing did not move the offset: \(offsetBefore) → \(offsetAfter)")
        // the user goes up 30 pt and lets go
        webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: webtoon.collectionNode.contentOffset.y - 30), animated: false)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(await storedProgress(chapterId).completed == false, "completed by going up 30 pt; the journal says \(notes)")
        #expect(journalLines(chapterId, startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }

    /// M1 (T2): with the next chapter loaded below, going down from that screen to the transition tells its page, and
    /// that completes the first chapter (by the page report, not by changing chapters); going on to the next chapter's
    /// first page keeps it so.
    @Test(.timeLimit(.minutes(2))) func goingDownFromTheOpeningScreenWithTheNextChapterLoadedCompletesTheFirstChapter() async throws {
        let opened = try await open(
            mangaKey: "centrotransicionsig", startPage: 6, holding: { _ in false }, chain: ["h1", "h2"], startKey: "h1",
            windowSize: Self.anIPad, pageCount: 8, pageSize: { _, _ in CGSize(width: 768, height: 150) }
        )
        let webtoon = opened.webtoon
        let middle = webtoon.screenMiddlePage()
        try #require(middle == 9, "the middle of the opening screen is on page \(String(describing: middle)), not in the final transition (9)")
        try preload(opened, "h2")
        // the first gesture, a touch that moves nothing: the end of it brings h2 in below
        try await settle(opened)
        try await waitUntil(seconds: 10) { webtoon.chapters.map(\.key) == ["h1", "h2"] }
        try #require(webtoon.chapters.map(\.key) == ["h1", "h2"], "the chapters are \(webtoon.chapters.map(\.key))")
        // down to h1's transition: its page (9) is told, going down
        let transition = webtoon.collectionNode.numberOfItems(inSection: 0) - 1
        try userScrolls(opened, toRow: transition, section: 0, at: 0.5)
        try await Task.sleep(for: .milliseconds(500))
        try #require(opened.reader.chapter.key == "h1", "the reader is in \(opened.reader.chapter.key)")
        let completedByTheReport = await completedInHistory(opened.ids[0])
        #expect(
            completedByTheReport,
            "h1 not completed by its transition's page report; the journal says \(journalLines(opened.ids[0], startingWith: "webtoon:"))"
        )
        // and on to h2's first page
        try await readsDown(opened, rows: [1], section: 1)
        try await Task.sleep(for: .seconds(1))
        try #require(opened.reader.chapter.key == "h2", "the reader is in \(opened.reader.chapter.key)")
        #expect(await completedInHistory(opened.ids[0]), "h1 not completed")
        #expect(journalLines(opened.ids[0], startingWith: "webtoon: no completa").isEmpty)
        await opened.close()
    }

    /// M1 (T3, protector of the direction): pages of 60 pt, the whole final transition on the opening screen and the
    /// middle of the screen in it: going UP 30 pt and letting go does not complete the chapter. It kills the mutant that
    /// takes the page the middle was on as going down whatever the direction.
    @Test(.timeLimit(.minutes(2))) func goingUpFromAnOpeningScreenWhoseMiddleIsInTheTransitionDoesNotComplete() async throws {
        let opened = try await openedWithTheMiddleInTheTransition("subirnocompleta", pageHeight: 60, transitionWhole: true)
        let chapterId = opened.ids[0]
        userGoesUp(opened, points: 30)
        try await Task.sleep(for: .seconds(2))
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(await storedProgress(chapterId).completed == false, "completed by going up 30 pt; the journal says \(notes)")
        #expect(journalLines(chapterId, startingWith: "webtoon: transición final").isEmpty, "the end was noted: \(notes)")
        await opened.close()
    }

    /// M1 (T3b, A2): going up 30 pt completes nothing, and going down for real to the whole transition afterwards does
    /// (going up did not break the descent for the whole session). Run on the screen of T1, whose final transition is
    /// not whole at the opening: with it whole there (T3) there is no lower screen to go down to.
    @Test(.timeLimit(.minutes(2))) func goingUpAndThenDownToTheWholeTransitionCompletesTheChapter() async throws {
        let opened = try await openedWithTheMiddleInTheTransition("subirybajar")
        let chapterId = opened.ids[0]
        userGoesUp(opened, points: 30)
        try await Task.sleep(for: .seconds(1))
        #expect(await storedProgress(chapterId).completed == false, "completed by going up 30 pt")
        try await scrollsToTheEnd(opened)
        try await Task.sleep(for: .seconds(2))
        let completed = await completedInHistory(chapterId)
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(completed, "not completed after going down; the journal says \(notes); at page \(opened.reader.currentPage)")
        await opened.close()
    }

    // MARK: - SUWA-41 ronda 2

    /// The user drags the content `points` down the chapter (the screen goes down) and lets go.
    private func userGoesDown(_ opened: Opened, points: CGFloat) {
        let webtoon = opened.webtoon
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: webtoon.collectionNode.contentOffset.y + points), animated: false)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
    }

    /// H1: 8 pages of 120 pt on an iPad, opened at the 5th (total − 3): the middle of the screen is in the final transition
    /// (page 9), which is not whole. Going down 100 pt completes the chapter as it does from the 6th (T1): the page report
    /// of the transition counts as if it came from the last page.
    @Test(.timeLimit(.minutes(2)))
    func goingDownFromAnOpeningScreenThreePagesFromTheEndWithTheMiddleInTheTransitionCompletesTheChapter() async throws {
        let opened = try await aShortChapterOnAnIPad("centroentransiciontres", pageCount: 8, startPage: 5, pageHeight: 120)
        let middle = opened.webtoon.screenMiddlePage()
        try #require(middle == 9, "the middle of the opening screen is on page \(String(describing: middle)), not in the final transition (9)")
        let chapterId = opened.ids[0]
        userGoesDown(opened, points: 100)
        try await Task.sleep(for: .seconds(2))
        let completed = await completedInHistory(chapterId)
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(completed, "not completed; the journal says \(notes); at page \(opened.reader.currentPage)")
        #expect(journalLines(chapterId, startingWith: "webtoon: no completa").isEmpty, "\(notes)")
        await opened.close()
    }

    /// H2: the first frame of a drag that moves the screen less than 1 pt does not note «webtoon: no completa, sin bajada»
    /// (the report of the transition, ignored because the screen has not gone down yet, completes nothing and notes
    /// nothing); going down after it completes the chapter.
    @Test(.timeLimit(.minutes(2))) func aDragThatMovesLessThanAPointFirstNotesNoRefusalAndGoingDownCompletes() async throws {
        let opened = try await openedWithTheMiddleInTheTransition("arrastremenosdeunpunto")
        let webtoon = opened.webtoon
        let chapterId = opened.ids[0]
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollView.setContentOffset(CGPoint(x: 0, y: webtoon.collectionNode.contentOffset.y + 0.5), animated: false)
        try await scrollsToTheEnd(opened)
        try await Task.sleep(for: .seconds(2))
        let completed = await completedInHistory(chapterId)
        let notes = journalLines(chapterId, startingWith: "webtoon:")
        #expect(completed, "not completed; the journal says \(notes); at page \(opened.reader.currentPage)")
        #expect(journalLines(chapterId, startingWith: "webtoon: no completa").isEmpty, "\(notes)")
        await opened.close()
    }

    /// H3: an auto scroll that was already going when `setChapter` was called (the keyboard shortcut of the next chapter
    /// does not stop it) is still going when the pages of the new chapter come: it takes the screen down j2 (two pages
    /// of 700 pt, more than a screen) to its end and completes it there, as it would have with no wait for the pages.
    @Test(.timeLimit(.minutes(2)), .puttingBack("Reader.autoScroll"))
    func anAutoScrollGoingWhenTheNewChapterLoadsCompletesItAtItsEnd() async throws {
        // the auto scroll button is on (with it off, the reader stops the auto scroll at the next page report)
        UserDefaults.standard.set(true, forKey: "Reader.autoScroll")
        defer { UserDefaults.standard.removeObject(forKey: "Reader.autoScroll") }
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "autoscrollenmarcha", openAt: 1, gate: gate, nextPageCount: 2, nextPageSize: { _, _ in CGSize(width: 402, height: 700) },
            oldEndOnScreen: false
        )
        let webtoon = opened.webtoon
        webtoon.toggleAutoScroll()
        // the end of a scroll while the pages come: skipped, to be made again when they come
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        try #require(webtoon.isAutoScrolling, "the auto scroll stopped before the pages came")
        try await theNewChapterComes(opened, gate: gate)
        try #require(webtoon.isAutoScrolling, "the auto scroll stopped as the pages came")
        let completed = await completedInHistory(opened.ids[1], seconds: 40)
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(completed, "j2 not completed at the end of the auto scroll; the journal says \(notes); auto scroll \(webtoon.isAutoScrolling)")
        webtoon.stopAutoScroll()
        await opened.close()
    }

    /// R2-H1: the same, but the user has a finger down (the auto scroll paused) when the pages of the new chapter come,
    /// and lets go after: the auto scroll goes on, takes the screen to the end of j2 and completes it there.
    @Test(.timeLimit(.minutes(2)), .puttingBack("Reader.autoScroll"))
    func anAutoScrollPausedByADragWhenTheNewChapterLoadsCompletesItAtItsEndOnceLetGo() async throws {
        UserDefaults.standard.set(true, forKey: "Reader.autoScroll")
        defer { UserDefaults.standard.removeObject(forKey: "Reader.autoScroll") }
        let gate = Gate()
        let opened = try await theNewChapterLoadingOverTheEndOfTheOld(
            "autoscrollpausado", openAt: 1, gate: gate, nextPageCount: 2, nextPageSize: { _, _ in CGSize(width: 402, height: 700) },
            oldEndOnScreen: false
        )
        let webtoon = opened.webtoon
        webtoon.toggleAutoScroll()
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        // a second finger down: the auto scroll is paused while the pages come
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        try #require(webtoon.isAutoScrolling, "the auto scroll stopped with the finger down")
        try await theNewChapterComes(opened, gate: gate)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        let completed = await completedInHistory(opened.ids[1], seconds: 40)
        let notes = journalLines(opened.ids[1], startingWith: "webtoon:")
        #expect(completed, "j2 not completed; the journal says \(notes); auto scroll \(webtoon.isAutoScrolling)")
        webtoon.stopAutoScroll()
        await opened.close()
    }

}
}
