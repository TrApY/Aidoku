//
//  MangaManager.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/14/22.
//

import AidokuRunner
import BackgroundTasks
import Nuke
import UIKit

actor MangaManager {
    static let shared = MangaManager()

    private static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".libraryRefresh"

    private(set) var libraryRefreshTask: Task<(), Never>?
    private var libraryRefreshProgressTask: Task<(), Never>?
    private var onLibraryRefreshProgress: (@MainActor (Progress) -> Void)?

    private var targetCategory: String?
    private var skipReachabilityCheck: Bool = false
    /// SUWA-34: the pending refresh was asked for by the user (pull to refresh in the library).
    private var fromUser: Bool = false

    /// Replaces the body of a library refresh and the rescheduling after it (tests).
    typealias LibraryRefreshBody = @Sendable (_ forceOrigin: Bool) async -> Void
    private let libraryRefreshBodyOverride: LibraryRefreshBody?
    private let rescheduleOverride: (@Sendable () -> Void)?

    /// What a library refresh uses outside of it (injectable for tests).
    struct RefreshEnvironment: Sendable {
        /// The user agent, the sources and the tracker updates that failed, before anything.
        var prepare: @Sendable () async -> Void = {
            _ = await UserAgentProvider.shared.getUserAgent()
            await SourceManager.shared.waitForSourcesLoad()
            // process failed tracker updates first
            await TrackerManager.shared.processPendingUpdates()
        }
        var repositories: @Sendable () -> DataRepositories = { .shared }
        var loadedSourceKeys: @Sendable () async -> Set<String> = { await Set(SourceManager.shared.getLoadedSources().map { $0.key }) }
        var source: @Sendable (String) async -> AidokuRunner.Source? = { await SourceManager.shared.source(for: $0) }
        var isOnWifi: @Sendable () -> Bool = { Reachability.getConnectionType() == .wifi }
        var isInBackground: @Sendable () async -> Bool = { await UIApplication.shared.applicationState != .active }
        var ensureAhead: @Sendable (AidokuRunner.Manga) async -> Void = {
            await DownloadManager.shared.ensureAheadDownloaded(manga: $0)
        }
        var notifications: NotificationManager = .shared
        var newChapters: NewChaptersCheck = .shared
        var writes: SuwayomiSearchLimiter = .libraryWrites
    }

    private let refreshEnvironment: RefreshEnvironment

    init(
        libraryRefreshBody: LibraryRefreshBody? = nil,
        refreshEnvironment: RefreshEnvironment = .init(),
        reschedule: (@Sendable () -> Void)? = nil
    ) {
        libraryRefreshBodyOverride = libraryRefreshBody
        self.refreshEnvironment = refreshEnvironment
        rescheduleOverride = reschedule
    }

    private static let maxConcurrentLibraryUpdateTasks = 10

    nonisolated func getNextChapter(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        readingHistory: [String: (page: Int, date: Int)],
        sortAscending: Bool,
        rereading: [String: Int] = [:]
    ) -> AidokuRunner.Chapter? {
        let resumeLastOpened = AppSettings.library.resumeLastOpenedChapter.get()

        // 1. Resume Reading: Find the most recently read chapter that isn't
        // completed, unless the "resume last opened" option is enabled. A completed chapter being read again
        // (rereading: its page) counts as not completed (SUWA-17 D2).
        var selectedChapter: AidokuRunner.Chapter?
        var selectedDate: Int = -1
        // the last read of the manga, completed chapters included: a chapter being read again is taken up only if
        // it is that one; if the last one read is a completed one, on as before (SUWA-17 F1)
        let lastRead = chapters.compactMap { readingHistory[$0.id]?.date }.max() ?? -1

        for chapter in chapters {
            guard
                let history = readingHistory[chapter.id],
                resumeLastOpened || history.page != -1 || (rereading[chapter.id] != nil && history.date == lastRead),
                history.date > selectedDate
            else { continue }

            if chapter.locked {
                let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
                let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
                guard isDownloaded else { continue }
            }

            selectedDate = history.date
            selectedChapter = chapter
        }

        if let selectedChapter {
            return selectedChapter
        }

        // 2. Fallback: Find first uncompleted chapter in sort order (Start Reading)
        let sorted = sortAscending ? chapters : chapters.reversed()

        return sorted.first(where: { chapter in
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
            let isUnlocked = !chapter.locked || isDownloaded
            let history = readingHistory[chapter.id]
            let isCompleted = history?.page ?? 0 == -1

            return isUnlocked && !isCompleted
        })
    }

    /// Fetches the stored chapters for a manga in the user's sort order, along with the next chapter to read.
    nonisolated func getNextChapter(
        mangaId: MangaIdentifier,
        fallbackChapters: [AidokuRunner.Chapter]? = nil,
        fetchIfNeeded: Bool = false
    ) async -> (chapters: [AidokuRunner.Chapter], nextChapter: AidokuRunner.Chapter?) {
        let entries = await DataRepositories.shared.history.readingHistory(of: mangaId)
        let readingHistory = entries.pagesAndDates
        var chapters = await DataRepositories.shared.chapters.chaptersBlankAsNil(of: mangaId)

        // chapters are only stored for manga in the library, so fall back to the ones we have loaded
        if chapters.isEmpty {
            if let fallbackChapters, !fallbackChapters.isEmpty {
                chapters = fallbackChapters
            } else if fetchIfNeeded, let source = await SourceManager.shared.source(for: mangaId.sourceKey) {
                let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
                let updatedManga = try? await source.getMangaUpdate(
                    manga: manga,
                    needsDetails: false,
                    needsChapters: true
                )
                chapters = updatedManga?.chapters ?? []
            }
        }

        let filters = await DataRepositories.shared.manga.chapterFilters(mangaId)
        let sortOption = ChapterSortOption(flags: filters.flags)
        let sortAscending = filters.flags & ChapterFlagMask.sortAscending != 0

        let sortedChapters: [AidokuRunner.Chapter] = switch sortOption {
            case .sourceOrder:
                sortAscending ? chapters.reversed() : chapters
            case .chapter:
                chapters.sorted {
                    let lhs = $0.chapterNumber ?? -1
                    let rhs = $1.chapterNumber ?? -1
                    return sortAscending ? lhs < rhs : lhs > rhs
                }
            case .uploadDate:
                chapters.sorted {
                    let lhs = $0.dateUploaded ?? .distantPast
                    let rhs = $1.dateUploaded ?? .distantPast
                    return sortAscending ? lhs < rhs : lhs > rhs
                }
        }

        let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
        let nextChapter = getNextChapter(
            manga: manga,
            chapters: sortedChapters,
            readingHistory: readingHistory,
            sortAscending: sortAscending,
            rereading: RereadRule.rereadPages(entries, manga: mangaId)
        )

        return (sortedChapters, nextChapter)
    }
}

// MARK: - Library Managing
extension MangaManager {
    func addToLibrary(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter] = [],
        fetchMangaDetails: Bool = false,
        bindTrackers: Bool = true
    ) async {
        var manga = manga
        var chapters = chapters
        // update manga or chapters
        if fetchMangaDetails || chapters.isEmpty {
            if let source = await SourceManager.shared.source(for: manga.sourceKey) {
                manga = (try? await source.getMangaUpdate(manga: manga, needsDetails: fetchMangaDetails, needsChapters: chapters.isEmpty)) ?? manga
                chapters = manga.chapters ?? chapters
            }
        }
        // the order chosen out of the library goes to its flags (synced), if they have none. SUWA-12 H5
        let local = ChapterSortMemory.local(for: manga.identifier)
        let adoptChapterFlags: (@Sendable (Int) -> Int?)? = local.map { local in
            { @Sendable flags in ChapterSortMemory.chosen(inFlags: flags) == nil ? ChapterSortMemory.flags(local, into: flags) : nil }
        }
        // added to the default category if it exists
        await DataRepositories.shared.library.add(
            manga,
            chapters: chapters,
            defaultCategory: AppSettings.library.defaultCategory.get(),
            adoptChapterFlags: adoptChapterFlags
        )
        ChapterSortMemory.forgetLocal(manga.identifier)
        // add enhanced trackers
        if bindTrackers {
            await TrackerManager.shared.bindEnhancedTrackers(manga: manga)
        }

        let mangaId = manga.identifier
        await MainActor.run {
            SuwayomiRecs.libraryAdded(sourceKey: manga.sourceKey, mangaKey: manga.key) // SUWA-45 D8
            NotificationCenter.default.post(name: .addToLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
        }
    }

    func removeFromLibrary(mangaId: MangaIdentifier) async {
        let removed = await DataRepositories.shared.library.remove(mangaId)
        if let flags = removed.chapterFlagsBefore[mangaId], ChapterSortMemory.chosen(inFlags: flags) != nil {
            ChapterSortMemory.forgetLocal(mangaId) // the order was in the library flags (SUWA-12 H6)
        }
        DownloadAheadSetting.set(0, for: mangaId)
        await MainActor.run {
            NotificationCenter.default.post(name: .removeFromLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
    }

    func removeFromLibrary(mangaIds: [MangaIdentifier]) async {
        if mangaIds.count > 100 {
            await UIApplication.shared.appDelegate?.showLoadingIndicator()
        }
        let removed = await DataRepositories.shared.library.remove(mangaIds)
        for (mangaId, flags) in removed.chapterFlagsBefore where ChapterSortMemory.chosen(inFlags: flags) != nil {
            ChapterSortMemory.forgetLocal(mangaId) // SUWA-12 H6
        }
        for mangaId in mangaIds {
            DownloadAheadSetting.set(0, for: mangaId)
        }
        await MainActor.run {
            for id in mangaIds {
                NotificationCenter.default.post(name: .removeFromLibrary, object: id)
            }
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
        await UIApplication.shared.appDelegate?.hideLoadingIndicator()
    }

    /// - downloadAhead: the manga's «descarga adelantada» setting when it was removed (undo).
    func restoreToLibrary(_ snapshot: LibrarySnapshot, downloadAhead: Int = 0) async {
        await DataRepositories.shared.library.restore(snapshot)
        if downloadAhead > 0 {
            DownloadAheadSetting.set(downloadAhead, for: snapshot.manga.identifier)
        }
    }

    static func shouldAskForCategories() async -> Bool {
        let categories = await DataRepositories.shared.categories.titles(includeFilterGroups: false)
        guard !categories.isEmpty else { return false }
        if
            let defaultCategory = AppSettings.library.defaultCategory.get(),
            defaultCategory == "none" || categories.contains(defaultCategory)
        {
            return false
        }
        return true
    }
}

// MARK: - Category Managing
extension MangaManager {
    func setCategories(mangaId: MangaIdentifier, categories: [String]) async {
        await DataRepositories.shared.categories.set(categories, for: mangaId)
        NotificationCenter.default.post(name: .updateMangaCategories, object: MangaInfo(id: mangaId))
    }
}

// MARK: - Library Updating
extension MangaManager {
    nonisolated func register() {
#if !targetEnvironment(simulator)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { @Sendable [weak self] task in
            guard let self else { return }

            task.expirationHandler = {
                Task {
                    await self.libraryRefreshTask?.cancel()
                }
                task.setTaskCompleted(success: false)
            }

            Task { @Sendable in
                await self.refreshLibrary(category: self.targetCategory, task: task as? ProgressReporting)

                task.setTaskCompleted(success: true)
            }
        }
#endif
    }

    func scheduleLibraryRefresh() {
        let lastUpdated = AppSettings.library.lastUpdated.get()
        let interval: Double = switch AppSettings.library.updateInterval.get() {
            case "12hours": 43200
            case "daily": 86400
            case "2days": 172800
            case "weekly": 604800
            default: 0
        }
        guard interval > 0 else {
#if !targetEnvironment(simulator)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
#endif
            return
        }
        let nextUpdateTime = lastUpdated + interval

        if nextUpdateTime < Date.now {
            guard !AppSettings.flags.libraryRefreshInProgress.get() else { return }
            // interval time has passed, refresh now
            Task {
                await refreshLibrary()
            }
        } else {
#if !targetEnvironment(simulator)
            // schedule task for the future
            let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
            request.earliestBeginDate = nextUpdateTime
            request.requiresExternalPower = false
            request.requiresNetworkConnectivity = true

            Task {
                do {
                    try await BGTaskScheduler.shared.submit(request: request)
                } catch {
                    LogManager.logger.error("Could not schedule library refresh: \(error)")
                }
            }
#endif
        }
    }

    func backgroundRefreshLibrary(category: String? = nil, skipReachabilityCheck: Bool = false, fromUser: Bool = false) async {
        targetCategory = category
        self.skipReachabilityCheck = skipReachabilityCheck
        // remembered like the two above: the task can start later, inside the background task's handler
        self.fromUser = fromUser

#if !targetEnvironment(simulator)
        if AppSettings.library.backgroundRefresh.get(), !ProcessInfo.processInfo.isMacCatalystApp {
            let request = BGContinuedProcessingTaskRequest(
                identifier: Self.taskIdentifier,
                title: NSLocalizedString("REFRESHING_LIBRARY"),
                subtitle: NSLocalizedString("PROCESSING_ENTRIES")
            )
            do {
                try await BGTaskScheduler.shared.submit(request: request)
                return
            } catch {
                LogManager.logger.error("Failed to start background library refresh: \(error)")
            }
        }
#endif

        await refreshLibrary(category: category)
    }

    /// Refresh manga objects in library.
    func refreshLibrary(
        category: String? = nil,
        forceAll: Bool = false,
        task: (ProgressReporting & Sendable)? = nil
    ) async {
        let tabController = await UIApplication.shared.firstKeyWindow?.rootViewController as? TabBarController

        if libraryRefreshTask != nil {
            // wait for already running library refresh
            await libraryRefreshTask?.value
        } else {
            // spawn new library refresh
            AppSettings.flags.libraryRefreshInProgress.set(true)
            libraryRefreshTask = Task {
                let refresh = { @Sendable [self] in
                    await doLibraryRefresh(
                        category: category,
                        skipReachabilityCheck: skipReachabilityCheck,
                        forceOrigin: fromUser,
                        forceAll: forceAll,
                        task: task,
                        refreshStarted: {
                            await tabController?.showLibraryRefreshView()

                            await self.setLibraryRefreshProgress { progress in
                                tabController?.setLibraryRefreshProgress(Float(progress.fractionCompleted))
                                task?.progress.totalUnitCount = progress.totalUnitCount
                                task?.progress.completedUnitCount = progress.completedUnitCount
                                if let task = task as? BGContinuedProcessingTask {
                                    task.updateTitle(
                                        NSLocalizedString("REFRESHING_LIBRARY"),
                                        subtitle: String(format: NSLocalizedString("%i_OF_%i"), progress.completedUnitCount, progress.totalUnitCount)
                                    )
                                }
                            }
                        }
                    )
                }
                // never at the same time as a series read again by the check of new chapters (SUWA-50 D17); cancelled
                // while it waits for its turn, it does nothing
                try? await refreshEnvironment.writes.run(refresh)
                libraryRefreshTask = nil
                AppSettings.flags.libraryRefreshInProgress.reset()
            }
            await libraryRefreshTask?.value
        }

        self.targetCategory = nil
        self.skipReachabilityCheck = false
        self.fromUser = false

        // wait 0.5s for final progress animation to complete
        try? await Task.sleep(nanoseconds: 500_000_000)
        await tabController?.hideAccessoryView()

        NotificationCenter.default.post(name: .updateLibrary, object: nil)

        if let reschedule = rescheduleOverride {
            reschedule()
        } else {
            scheduleLibraryRefresh()
        }
    }

    /// Check if a manga should skip updating based on skip options.
    private func shouldSkip(
        manga: Manga,
        options: [String],
        excludedCategories: [String] = [],
        loadedSourceKeys: Set<String>
    ) async -> Bool {
        // next update time hasn't been reached
        if let nextUpdateTime = manga.nextUpdateTime {
            if nextUpdateTime > Date() {
                return true
            }
        }
        // source is missing
        if !loadedSourceKeys.contains(manga.sourceId) {
            return true
        }
        return await Self.isSkippedBySettings(
            manga, options: options, excludedCategories: excludedCategories, repositories: refreshEnvironment.repositories()
        )
    }

    /// Whether the settings leave a manga out of the updates (also of the notices of new chapters: SUWA-50 D13).
    static func isSkippedBySettings(
        _ manga: Manga,
        options: [String],
        excludedCategories: [String],
        repositories: DataRepositories
    ) async -> Bool {
        // update strategy is never
        if manga.updateStrategy == .never {
            return true
        }
        // completed
        if options.contains("completed") && manga.status == .completed {
            return true
        }
        // has unread chapters
        if options.contains("hasUnread"), await repositories.chapters.unreadCount(
            of: manga.identifier,
            language: manga.langFilter,
            scanlators: manga.scanlatorFilter
        ) > 0 {
            return true
        }
        // has no read chapters
        if options.contains("notStarted"), await repositories.chapters.readCount(
            of: manga.identifier,
            language: manga.langFilter,
            scanlators: manga.scanlatorFilter
        ) == 0 {
            return true
        }

        if !excludedCategories.isEmpty {
            // check if excluded via category
            let categories = await repositories.categories.categories(of: manga.identifier)

            if !categories.isEmpty {
                if excludedCategories.contains(where: categories.contains) {
                    return true
                }
            }
        }

        return false
    }

    private func doLibraryRefresh(
        category: String?,
        skipReachabilityCheck: Bool,
        forceOrigin: Bool,
        forceAll: Bool,
        task: ProgressReporting? = nil,
        refreshStarted: (() async -> Void)? = nil
    ) async {
        if let body = libraryRefreshBodyOverride {
            await body(forceOrigin)
            return
        }

        let environment = refreshEnvironment

        // make sure user agent and sources have loaded before doing library refresh
        await environment.prepare()

        // fetch all library items from db
        let allManga = await environment.repositories().library.refreshEntries(category: category).map { $0.toManga() }

        // ensure there are manga to update
        guard !allManga.isEmpty else {
            return
        }

        let isBackground = await environment.isInBackground()
        let notificationsEnabled = isBackground && environment.notifications.isEnabled()
        // the series of the Suwayomi servers are told by their own check, made now in case the system never gave it its
        // task; this refresh says nothing of the ones that check answers for (SUWA-50 D17)
        let covered = notificationsEnabled ? await environment.newChapters.run(.daily) : []

        // check if connected to wi-fi
        if
            !skipReachabilityCheck,
            AppSettings.library.updateOnlyOnWifi.get(),
            !environment.isOnWifi()
        {
            return
        }

        let skipOptions = forceAll ? [] : AppSettings.library.skipTitles.get()
        let excludedCategories = forceAll ? [] : AppSettings.library.excludedUpdateCategories.get().filter { $0 != category }
        let updateMetadata = forceAll || AppSettings.library.refreshMetadata.get()

        await refreshStarted?()

        let allLoadedSourceKeys = await environment.loadedSourceKeys()

        // filter items that we should skip
        var filteredManga: [Manga] = []
        for manga in allManga {
            let skip = await shouldSkip(
                manga: manga,
                options: skipOptions,
                excludedCategories: excludedCategories,
                loadedSourceKeys: allLoadedSourceKeys
            )
            if !skip {
                filteredManga.append(manga)
            }
        }

        let total = filteredManga.count
        var completed = 0

        var pendingNotifications: [NotificationManager.NewChaptersSummary] = []

        let newDetails = await {
            var results: [Int: AidokuRunner.Manga] = [:]
            let progress = Progress(totalUnitCount: Int64(total))

            for manga in filteredManga {
                guard !Task.isCancelled else { return results }

                // the user's pull to refresh makes Suwayomi search the scan's website now (SUWA-34)
                guard
                    let newManga = try? await SuwayomiServerSources.withOriginFetch(forced: forceOrigin, {
                        try await environment.source(manga.sourceId)?
                            .getMangaUpdate(manga: manga.toNew(), needsDetails: updateMetadata, needsChapters: true)
                    })
                else {
                    completed += 1
                    progress.completedUnitCount = Int64(completed)
                    updateLibraryRefreshProgress(progress)
                    continue
                }

                if updateMetadata {
                    results[manga.hashValue] = newManga
                }

                let mangaId = manga.identifier
                let mangaTitle = manga.title

                let outcome = await environment.repositories().library.refresh(mangaId, with: newManga, updateMetadata: updateMetadata)
                let foundNewChapters = (outcome?.newChapterCount ?? 0) > 0
                let summary: NotificationManager.NewChaptersSummary? = if let outcome, outcome.notifiableCount > 0 {
                    NotificationManager.NewChaptersSummary(
                        mangaIdentifier: mangaId,
                        mangaTitle: outcome.title.isEmpty ? (mangaTitle ?? "") : outcome.title,
                        chapterCount: outcome.notifiableCount,
                        lastChapter: newManga.chapters?.first?.key ?? "" // newest first
                    )
                } else {
                    nil
                }

                if foundNewChapters {
                    // «descarga adelantada»: queue the new chapters that fall in the window
                    await environment.ensureAhead(manga.toNew())
                }

                if notificationsEnabled, let summary, !covered.contains(mangaId) {
                    pendingNotifications.append(summary)
                }

                completed += 1
                progress.completedUnitCount = Int64(completed)
                updateLibraryRefreshProgress(progress)
            }

            return results
        }()

        if notificationsEnabled, !pendingNotifications.isEmpty {
            await environment.notifications.notifyNewChapters(pendingNotifications)
        }

        if updateMetadata {
            for mangaItem in filteredManga {
                guard let newInfo = newDetails[mangaItem.hashValue] else { continue }
                mangaItem.load(from: newInfo.toOld())
            }
        }

        AppSettings.library.lastUpdated.set(Date.now)
    }

    private func setLibraryRefreshProgress(_ onProgress: @escaping @MainActor @Sendable (Progress) -> Void) {
        onLibraryRefreshProgress = onProgress
    }

    private func updateLibraryRefreshProgress(_ progress: Progress) {
        libraryRefreshProgressTask?.cancel()
        libraryRefreshProgressTask = Task {
            // buffer progress updates by 100ms
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            await onLibraryRefreshProgress?(progress)
        }
    }
}

// MARK: - Detail Editing
extension MangaManager {
    // sets uploaded cover image and returns the new cover url
    func setCover(manga: AidokuRunner.Manga, cover: PlatformImage) async -> String? {
        if manga.isLocal() {
            return await LocalFileManager.shared.setCover(for: manga.key, image: cover)
        }

        // upload cover image to Documents/Covers/id.png
        let documentsDirectory = FileManager.default.documentDirectory
        let targetDirectory = documentsDirectory.appendingPathComponent("Covers")
        let ext = "heic"
        var targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        while targetUrl.exists {
            targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        }
        targetDirectory.createDirectory()
        do {
            let data = cover.heicData()
            try data?.write(to: targetUrl)
        } catch {
            LogManager.logger.error("MangaManager.setMangaCover: \(error.localizedDescription)")
            return nil
        }

        // set cover in coredata
        let coverUrl = "aidoku-image:///Covers/\(targetUrl.lastPathComponent)"
        await DataRepositories.shared.manga.setCover(manga.identifier, url: coverUrl, original: false)

        return coverUrl
    }

    func resetCover(manga: AidokuRunner.Manga) async -> String? {
        var cover: String?
        defer {
            // set new cover and get old cover url
            let originalCover = await DataRepositories.shared.manga.setCover(manga.identifier, url: cover, original: true)

            // if the original cover is an aidoku image, remove it
            if originalCover != cover, let originalCover, let url = URL(string: originalCover)?.toAidokuFileUrl() {
                url.removeItem()
            }
        }

        guard let source = await SourceManager.shared.source(for: manga.sourceKey) else { return nil }

        // fetch new manga details (for cover)
        let newManga = try? await source.getMangaUpdate(
            manga: manga,
            needsDetails: true,
            needsChapters: false
        )

        cover = newManga?.cover

        return cover
    }
}

// MARK: Migration
extension MangaManager {
    /// The old choices (Copy / Migrate / Migrate and keep history), carrying everything over.
    @discardableResult
    func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool = false,
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        progressReport: (@Sendable (Float) -> Void)? = nil
    ) async -> MigrationReport {
        await migrate(
            options: .init(copy: copy, forceRemoveFromLibrary: forceRemoveFromLibrary),
            fromSeries: fromSeries,
            toSeries: toSeries,
            withChapters: withChapters,
            progressReport: progressReport
        )
    }

    /// Each entry on its own: one whose destination doesn't answer, has no chapters, falls short (unless
    /// `allowShortfall`) or can't be saved stays exactly as it was, and the report says why (SUWA-53). Those without a
    /// destination are not in the report.
    @discardableResult
    func migrate(
        options: MigrationOptions,
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        allowShortfall: Bool = false,
        environment: MigrationEnvironment = .live,
        progressReport: (@Sendable (Float) -> Void)? = nil
    ) async -> MigrationReport {
        let newDetails = await fetchNewDetails(
            fromSeries: fromSeries,
            toSeries: toSeries,
            withChapters: withChapters,
            environment: environment,
            progressReport: { counter in
                if let progressReport {
                    progressReport(Float(counter) / Float(fromSeries.count * 2))
                }
            }
        )

        @Sendable func migrateOne(_ oldManga: AidokuRunner.Manga) async -> MigrationReport {
            let id = oldManga.identifier
            guard let details = newDetails[id] else { return .init() }

            var reason = details.failure
            if reason == nil {
                let migrated = await Self.migrate(
                    options: options,
                    from: oldManga,
                    to: details.manga,
                    withChapters: details.chapters,
                    allowShortfall: allowShortfall,
                    environment: environment,
                    onFailure: { reason = $0 }
                )
                if let migrated {
                    return .init(migrated: [.init(from: migrated.0, to: migrated.1)])
                }
            }
            return .init(failures: [
                .init(series: oldManga, destination: details.manga, sourceName: details.sourceName, reason: reason ?? .notSaved)
            ])
        }

        var report = await withTaskGroup(of: MigrationReport.self) { group in
            let batchSize = 10
            var counter = fromSeries.count
            var report = MigrationReport()

            for i in stride(from: 0, to: fromSeries.count, by: batchSize) {
                let batch = Array(fromSeries[i..<min(i + batchSize, fromSeries.count)])

                // the ones with the same destination go one after another: at once, none sees what the others stored, and
                // the destination ends up there twice
                var waiting: [MangaIdentifier: [AidokuRunner.Manga]] = [:]
                for oldManga in batch {
                    if let destination = newDetails[oldManga.identifier]?.manga.identifier {
                        if waiting[destination] != nil {
                            waiting[destination]?.append(oldManga)
                            continue
                        }
                        waiting[destination] = []
                    }
                    group.addTask { await migrateOne(oldManga) }
                }

                for await result in group {
                    counter += 1
                    if let progressReport {
                        progressReport(Float(counter) / Float(fromSeries.count * 2))
                    }
                    report.add(result)
                    if let destination = result.migrated.first?.to.identifier ?? result.failures.first?.destination.identifier,
                       let next = waiting[destination]?.first {
                        waiting[destination]?.removeFirst()
                        group.addTask { await migrateOne(next) }
                    }
                    // the enhanced trackers are bound with the server work, after the migration
                    if !options.keepOriginal {
                        for migrated in result.migrated {
                            NotificationCenter.default.post(name: .migratedManga, object: (from: migrated.from, to: migrated.to))
                        }
                    }
                }
            }
            return report
        }
        report.sortFailures(by: fromSeries)
        return report
    }

    /// The manga's own settings on the device go to the new entry (copied if the old one stays).
    static func moveMangaSettings(
        from oldId: MangaIdentifier,
        to newId: MangaIdentifier,
        copy: Bool,
        defaults: UserDefaults = .standard
    ) {
        var prefixes = ["Reader.readingMode"]
        prefixes.append("Manga.chapterSort") // the order chosen out of the library (SUWA-12 H6)
        for prefix in prefixes {
            guard let value = defaults.object(forKey: "\(prefix).\(oldId)") else { continue }
            defaults.set(value, forKey: "\(prefix).\(newId)")
            if !copy {
                defaults.removeObject(forKey: "\(prefix).\(oldId)")
            }
        }
    }

    /// One entry. Internal for tests (no source needed: the new details and chapters come in). nil if it was not
    /// migrated: `onFailure` says why, and nothing of the original was touched.
    static func migrate(
        options: MigrationOptions,
        from oldManga: AidokuRunner.Manga,
        to newManga: AidokuRunner.Manga,
        withChapters newChapters: [AidokuRunner.Chapter],
        allowShortfall: Bool = false,
        environment: MigrationEnvironment = .live,
        onFailure: (MigrationFailure.Reason) -> Void = { _ in }
    ) async -> (AidokuRunner.Manga, AidokuRunner.Manga)? {
        // before the first write (SUWA-53 M1): without chapters there is nowhere to take what was read
        guard !newChapters.isEmpty else {
            onFailure(.noChapters)
            return nil
        }
        // nor one that does not reach where the user is, unless they said so (SUWA-53 M9)
        let checksShortfall = switch environment.shortfallPolicy {
            case .ask: !allowShortfall
            case .block: true
            case .allow: false
        }
        // only replacing and carrying what was read over loses the place
        if checksShortfall && options.readChapters && !options.keepOriginal {
            let read = await DataRepositories.shared.history.migrationEntries(of: oldManga.identifier)
            if let shortfall = MigrationShortfall.check(old: read, newChapters: newChapters) {
                onFailure(.shortfall(shortfall))
                return nil
            }
        }
        // keep the original = add the new entry next to it (the old «copy»); otherwise replace it
        let copy = options.keepOriginal
        // was the new entry already in the library (it keeps its own categories)
        var newWasInLibrary = false
        // or stored out of it, with what it had
        var newWasStored = false
        // add new item to library if copying
        if copy {
            // stored is not in the library (SUWA-53 M8)
            let inLibrary = await DataRepositories.shared.library.contains(newManga.identifier)
            newWasInLibrary = inLibrary
            newWasStored = await DataRepositories.shared.manga.contains(newManga.identifier)
            if !inLibrary {
                // the enhanced trackers are bound once the history is carried over
                await MangaManager.shared.addToLibrary(
                    manga: newManga,
                    chapters: newChapters,
                    bindTrackers: false
                )
            }
        }

        // Suwayomi server (JoTa): the new server manga is tracked by its own id and only it stays in the
        // server library when the old one leaves the Aidoku library
        let suwayomiTracker = environment.suwayomiTracker
        let suwayomiPlan = suwayomiTracker.map {
            SuwayomiMigrationPlan.make(
                old: oldManga.identifier,
                new: newManga.identifier,
                oldIsServer: $0.canRegister(mangaId: oldManga.identifier),
                newIsServer: $0.canRegister(mangaId: newManga.identifier),
                oldLeavesLibrary: !copy
            )
        } ?? .none
        let suwayomiTrackerId = suwayomiTracker?.id

        // migrate/copy data: one transaction in the repository (D-L11-1)
        let trackerLookup = environment.trackerLookup
        let newMangaId = newManga.identifier
        let outcome = await DataRepositories.shared.library.migrate(MigrationRequest(
            options: options,
            old: oldManga,
            new: newManga,
            newChapters: newChapters,
            newWasInLibrary: newWasInLibrary,
            suwayomiTrackerId: suwayomiTrackerId,
            suwayomiNewTrackId: suwayomiPlan.newTrackId,
            canTrackNew: { trackerLookup($0)?.canRegister(mangaId: newMangaId) == true }
        ))
        // the completion journal once saved (D-L11-2: it used to be written before the save, also when it failed)
        for completion in outcome?.completions ?? [] {
            CompletionJournal.record(completion.chapter, reason: completion.reason)
        }
        let result = outcome.map { ($0.from, $0.to) }

        if result == nil {
            // the new entry was added just for this (SUWA-53 M7)
            if copy && !newWasInLibrary {
                if newWasStored {
                    // it goes back to where it was, with its chapters, its tracks and its download ahead
                    await DataRepositories.shared.library.removeEntry(newManga.identifier)
                    await MainActor.run {
                        NotificationCenter.default.post(name: .removeFromLibrary, object: newManga.identifier)
                        NotificationCenter.default.post(name: .updateLibrary, object: nil)
                    }
                } else {
                    await MangaManager.shared.removeFromLibrary(mangaId: newManga.identifier)
                }
            }
            onFailure(.notSaved)
        }

        if result != nil {
            // the manga's own settings, only once it is saved: a failed migration leaves them (SUWA-53 M4)
            moveMangaSettings(from: oldManga.identifier, to: newManga.identifier, copy: copy)
            DownloadAheadSetting.migrate(from: oldManga.identifier, to: newManga.identifier, copy: copy)
        }

        if result != nil, (suwayomiTracker != nil && suwayomiPlan != .none) || environment.bindEnhancedTrackers {
            // the server (Suwayomi library, enhanced trackers) after the migration, in a task of its own: the
            // loading screen doesn't wait for it, every request has a short timeout, failures are logged and
            // never undo the migration on the device
            let newId = newManga.identifier
            // without the read chapters, the server gets no last read chapter
            let highestRead = options.readChapters
                ? await DataRepositories.shared.history.highestReadNumber(of: newId, mode: .stored(for: newId))
                : nil
            let oldId = oldManga.identifier
            let bind = environment.bindEnhancedTrackers
            let queueKey = suwayomiTracker != nil && suwayomiPlan != .none ? "suwayomi" : "enhancedTrackers"
            let task = environment.serverQueue.enqueue(queueKey) {
                await SuwayomiHelper.$requestTimeout.withValue(SuwayomiTracker.migrationRequestTimeout) {
                    if let suwayomiTracker, suwayomiPlan != .none {
                        await suwayomiTracker.applyMigration(suwayomiPlan, old: oldId, new: newId, highestChapterRead: highestRead)
                    }
                    if bind {
                        await TrackerManager.shared.bindEnhancedTrackers(manga: newManga)
                    }
                }
            }
            environment.serverTasks?.add(task)
        }

        // the original's downloads, only once the migration went well
        if options.shouldDeleteDownloads(old: oldManga.identifier, new: newManga.identifier, succeeded: result != nil) {
            await environment.deleteDownloads(oldManga.identifier)
        }

        if copy && result != nil {
            await MainActor.run {
                NotificationCenter.default.post(name: .updateLibrary, object: nil)
            }
        }

        return result
    }

    /// The destination of one entry, as it came.
    private struct NewDetails: Sendable {
        var manga: AidokuRunner.Manga
        var chapters: [AidokuRunner.Chapter] = []
        var sourceName: String
        var failure: MigrationFailure.Reason?
    }

    /// The destinations of the entries that have one, by the whole identifier of the entry (SUWA-53 M6).
    private func fetchNewDetails(
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]],
        environment: MigrationEnvironment,
        progressReport: (Int) -> Void
    ) async -> [MangaIdentifier: NewDetails] {
        await withTaskGroup(
            of: (MangaIdentifier, NewDetails)?.self,
            returning: [MangaIdentifier: NewDetails].self
        ) { group in
            let batchSize = 5
            var ret: [MangaIdentifier: NewDetails] = [:]
            var counter = 0

            for i in stride(from: 0, to: fromSeries.count, by: batchSize) {
                let batch = Array(fromSeries[i..<min(i + batchSize, fromSeries.count)])

                for oldManga in batch {
                    group.addTask {
                        guard let newManga = toSeries[oldManga.identifier], let newManga else { return nil }
                        let id = oldManga.identifier
                        return (id, await Self.newDetails(of: newManga, chapters: withChapters[oldManga.identifier], environment: environment))
                    }
                }

                // wait for all results in batch to finish before continuing
                for await result in group {
                    counter += 1
                    progressReport(counter)
                    if let result {
                        ret[result.0] = result.1
                    }
                }
            }

            return ret
        }
    }

    /// The details and the chapters of a destination, asked to its source (only the details if the chapters are given).
    private static func newDetails(
        of manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]?,
        environment: MigrationEnvironment
    ) async -> NewDetails {
        guard let source = await environment.source(manga.sourceKey) else {
            return .init(manga: manga, sourceName: manga.sourceKey, failure: .noResponse)
        }
        do {
            let updated = try await source.getMangaUpdate(manga: manga, needsDetails: true, needsChapters: chapters == nil)
            let newChapters = chapters ?? updated.chapters ?? []
            return .init(
                manga: updated,
                chapters: newChapters,
                sourceName: source.name,
                failure: newChapters.isEmpty ? .noChapters : nil
            )
        } catch {
            LogManager.logger.error("Migration: unable to read \(manga.identifier): \(error)")
            return .init(manga: manga, sourceName: source.name, failure: .noResponse)
        }
    }
}
