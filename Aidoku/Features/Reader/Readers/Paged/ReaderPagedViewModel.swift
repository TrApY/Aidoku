//
//  ReaderPagedViewModel.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/15/22.
//

import Foundation
import AidokuRunner

@MainActor
class ReaderPagedViewModel {
    let source: AidokuRunner.Source?
    let manga: AidokuRunner.Manga
    let temporaryPageStore: ReaderTemporaryPageStore?

    var chapter: AidokuRunner.Chapter?
    var pages: [Page] = []

    var preloadedChapter: AidokuRunner.Chapter?
    var preloadedPages: [Page] = []

    /// How long a chapter that could not be preloaded waits to be asked for again: the readers preload at the end of
    /// each scroll, also with the server down (SUWA-49 D2). Opening it (`loadPages`) never waits.
    static let preloadRetryDelay: TimeInterval = 10
    /// When the preload of each chapter failed, by its key.
    private var failedPreloads: [String: Date] = [:]
    var now: () -> Date = { Date() }

    init(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        temporaryPageStore: ReaderTemporaryPageStore? = nil
    ) {
        self.source = source
        self.manga = manga
        self.temporaryPageStore = temporaryPageStore
    }

    func loadPages(chapter: AidokuRunner.Chapter) async {
        let previousChapter = self.chapter
        self.chapter = chapter
        if preloadedChapter == chapter {
            pages = preloadedPages
            preloadedPages = []
            preloadedChapter = nil
        } else {
            // keep the previous chapter's pages in case it's opened again
            if let previousChapter, previousChapter != chapter, !pages.isEmpty {
                preloadedChapter = previousChapter
                preloadedPages = pages
            }
            pages = await getPages(chapter: chapter)
        }
    }

    @discardableResult
    func preload(chapter: AidokuRunner.Chapter) async -> [Page] {
        guard preloadedChapter != chapter else { return preloadedPages }
        preloadedChapter = nil
        if let failedAt = failedPreloads[chapter.key], (0..<Self.preloadRetryDelay).contains(now().timeIntervalSince(failedAt)) {
            // some readers use these pages without looking at whose they are
            preloadedPages = []
            return []
        }
        let pages = await getPages(chapter: chapter)
        preloadedPages = pages
        // pages that failed to load are fetched again next time, e.g. after the source's captcha was solved
        preloadedChapter = pages.isEmpty ? nil : chapter
        // a preload that was cancelled did not fail
        failedPreloads[chapter.key] = pages.isEmpty && !Task.isCancelled ? now() : nil
        return pages
    }

    private func getPages(chapter: AidokuRunner.Chapter) async -> [Page] {
        let sourceId = source?.key ?? manga.sourceKey
        let identifier = ChapterIdentifier(
            sourceKey: sourceId,
            mangaKey: manga.key,
            chapterKey: chapter.key
        )
        let language = chapter.language ?? source?.languages.first
        let isDownloaded = DownloadManager.shared.isChapterDownloaded(chapter: identifier)
        if isDownloaded {
            return await DownloadManager.shared.getDownloadedPages(for: identifier)
                .map {
                    $0.toOld(sourceId: sourceId, chapterId: chapter.key, language: language)
                }
        } else {
            guard var sourcePages = try? await source?.getPageList(
                manga: manga,
                chapter: chapter
            ) else {
                return []
            }

            var pages: [Page] = []
            pages.reserveCapacity(sourcePages.count)

            // iterate in reverse so pages with image data are dropped
            while let sourcePage = sourcePages.popLast() {
                var page = sourcePage.toOld(
                    sourceId: sourceId,
                    chapterId: chapter.key,
                    language: language
                )
                if
                    let temporaryPageStore,
                    let image = page.image,
                    let fileURL = await temporaryPageStore.store(
                        image,
                        chapterKey: chapter.key,
                        pageIndex: sourcePages.count
                    )
                {
                    page.image = nil
                    page.imageURL = fileURL.absoluteString
                }
                pages.append(page)
            }

            return pages.reversed()
        }
    }
}
