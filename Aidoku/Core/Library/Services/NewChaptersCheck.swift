//
//  NewChaptersCheck.swift
//  Aidoku
//
//  SUWA-50: new chapters without opening the app. One request per connection says what the server found since the last
//  time; with that alone it decides and notifies. Then, if there is time, the series with something new are read again
//  into the library. Notifying does not wait for the sources, nor for a refresh of the library that is going on.
//

import AidokuRunner
import BackgroundTasks
import Foundation

/// What the check needs of a system background task (a protocol, so tests can stand in for it).
protocol NewChaptersBackgroundTask: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

#if !targetEnvironment(simulator)
extension BGAppRefreshTask: NewChaptersBackgroundTask {}
#endif

extension SuwayomiSearchLimiter {
    /// One at a time: the library refresh and the series read again after a check. The two write the chapters of a
    /// series from its whole list (SUWA-50 D17). A task cancelled while it waits leaves without its turn.
    static let libraryWrites = SuwayomiSearchLimiter(limit: 1)
}

actor NewChaptersCheck {
    static let shared = NewChaptersCheck()

    static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".newChapters"
    /// Between two checks asked to the system.
    static let interval: TimeInterval = 60 * 60
    /// What a background task may take: the system gives it about 30 s.
    static let taskLimit: TimeInterval = 25
    /// Between two requests when the app comes back, from the start of the last one.
    static let openingInterval: TimeInterval = 5 * 60
    static let requestTimeout: TimeInterval = 15

    /// The state is not in the backups («Flag», BackupManager), nor in iCloud: it is of this device.
    static func stateKey(_ connection: String) -> String {
        "Flag.newChapters.\(connection)"
    }

    /// A Suwayomi connection and which sources are of it.
    struct Connection: Sendable {
        let key: String
        var children: Set<String> = []

        func owns(_ sourceKey: String) -> Bool {
            if sourceKey == key || children.contains(sourceKey) { return true }
            // a server source that came by iCloud before its config
            guard sourceKey.hasPrefix("\(key).") else { return false }
            let id = sourceKey.dropFirst(key.count + 1)
            return !id.isEmpty && id.allSatisfy(\.isNumber)
        }
    }

    struct Scheduler: Sendable {
        var submit: @Sendable (Date) -> Void
        var cancel: @Sendable () -> Void
    }

    /// Everything outside of it (injectable for tests).
    struct Environment: Sendable {
        /// From the saved configs: the sources may not have loaded yet.
        var connections: @Sendable () async -> [Connection] = { await NewChaptersCheck.savedConnections() }
        var helper: @Sendable (String) -> SuwayomiHelper = { SuwayomiHelper(sourceKey: $0) }
        var repositories: @Sendable () -> DataRepositories = { .shared }
        var source: @Sendable (String) async -> AidokuRunner.Source? = { await SourceManager.shared.source(for: $0) }
        /// The sources and the Suwayomi start work (it goes on if the check is cancelled).
        var waitForSources: @Sendable () async -> Void = {
            await SourceManager.shared.waitForSourcesLoad()
            await SuwayomiStartup.shared.run()
        }
        var network: @Sendable () -> NetworkDataType = { Reachability.getConnectionType() }
        var onlyOnWifi: @Sendable () -> Bool = { AppSettings.library.updateOnlyOnWifi.get() }
        var cellular: RereadOnCellular = .current
        var skipOptions: @Sendable () -> [String] = { AppSettings.library.skipTitles.get() }
        var excludedCategories: @Sendable () -> [String] = { AppSettings.library.excludedUpdateCategories.get() }
        var isReaderOpen: @Sendable () async -> Bool = { await ReaderViewController.isAnyOpen }
        /// Whether the network lets downloads be queued now («download only on Wi-Fi»).
        var canDownload: @Sendable () -> Bool = {
            DownloadAheadPlanner.canQueue(
                onlyOnWifi: AppSettings.downloads.downloadOnlyOnWifi.get(), connection: Reachability.getConnectionType()
            )
        }
        var ensureAhead: @Sendable (AidokuRunner.Manga) async -> Void = {
            await DownloadManager.shared.ensureAheadDownloaded(manga: $0)
        }
        var libraryChanged: @Sendable () -> Void = { NotificationCenter.default.post(name: .updateLibrary, object: nil) }
        var notifications: NotificationManager = .shared
        var writes: SuwayomiSearchLimiter = .libraryWrites
        var scheduler: Scheduler = .live
        var load: @Sendable (String) -> Data? = { UserDefaults.standard.data(forKey: $0) }
        var save: @Sendable (String, Data) -> Void = { UserDefaults.standard.set($1, forKey: $0) }
        var now: @Sendable () -> Date = { Date() }
        var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    }

    private let environment: Environment
    private var states: [String: NewChaptersState] = [:]
    private var lastStart: Date?

    /// One run at a time reads again. The others wait for it; one cancelled while it waits leaves without cutting it.
    /// Whoever has `libraryWrites` never waits for this turn: the one that has it waits for `libraryWrites` to write
    /// each series, and neither would go on. The daily refresh runs its check with `libraryWrites` taken.
    private let readingTurn = SuwayomiSearchLimiter(limit: 1)
    /// How many have started, and whether the last one is still going.
    private var readings = 0
    private var isReading = false
    /// The last time each series could not be read: with which stamp, and in which reading.
    private var tried: [String: [Int: (stamp: Int, reading: Int)]] = [:]

    init(environment: Environment = .init()) {
        self.environment = environment
    }

    static func savedConnections() async -> [Connection] {
        var connections: [String: Connection] = [:]
        for config in await SourceManager.shared.customSourceConfigs() {
            switch config {
                case let .suwayomi(values):
                    connections[values.key] = connections[values.key] ?? .init(key: values.key)
                case let .suwayomiServerSource(values):
                    connections[values.parentKey, default: .init(key: values.parentKey)].children.insert(values.key)
                default:
                    break
            }
        }
        return connections.values.sorted { $0.key < $1.key }
    }

    // MARK: The check

    /// Asks, notifies and reads again. Returns the manga the daily refresh has to say nothing about.
    @discardableResult
    func run(_ trigger: NewChaptersTrigger) async -> Set<MangaIdentifier> {
        // what is tried from here on, also by the reading that is going on, is not tried again by this run
        let firstReading = isReading ? readings : readings + 1
        let start = await begin(trigger)
        guard start.goes else { return [] }
        let connections = await environment.connections()
        var answered: Set<String> = []
        var covered: Set<MangaIdentifier> = []
        if start.asks {
            var summaries: [NotificationManager.NewChaptersSummary] = []
            for connection in connections {
                guard let found = await check(connection) else { continue }
                answered.insert(connection.key)
                covered.formUnion(found.covered)
                summaries += found.summaries
            }
            if trigger != .opening {
                await environment.notifications.notifyNewChapters(summaries)
            }
            answered.forEach(persist)
        }
        await catchUp(connections, trigger: trigger, answered: answered, firstReading: firstReading)
        return covered
    }

    /// After telling: reads again the series that wait for it, and asks for the download ahead of what was written in
    /// the background. The reading, in one turn: two runs at once never read, nor count a failure, twice.
    private func catchUp(_ connections: [Connection], trigger: NewChaptersTrigger, answered: Set<String>, firstReading: Int) async {
        if trigger == .daily {
            // it reads nothing again, and has `libraryWrites`: it does not ask for the turn
            await downloadAhead(connections)
            return
        }
        let hasWork = connections.contains { connection in
            guard let state = state(of: connection.key) else { return false }
            return !state.pending.isEmpty || (trigger == .opening && !state.ahead.isEmpty)
        }
        guard hasWork else { return }
        try? await readingTurn.run { [self] in
            await readingStarted()
            await reread(connections, trigger: trigger, answered: answered, firstReading: firstReading)
            if trigger == .opening {
                await downloadAhead(connections)
            }
            await readingEnded()
        }
    }

    private func readingStarted() {
        readings += 1
        isReading = true
    }

    private func readingEnded() {
        isReading = false
    }

    private func begin(_ trigger: NewChaptersTrigger) async -> (goes: Bool, asks: Bool) {
        if trigger == .background, !environment.notifications.isEnabled() {
            return (false, false)
        }
        if trigger == .opening {
            // it will be done when the library appears
            if await environment.isReaderOpen() { return (false, false) }
            let elapsed = lastStart.map { environment.now().timeIntervalSince($0) }
            // only the request waits: what is pending is read again anyway
            if let elapsed, (0..<Self.openingInterval).contains(elapsed) { return (true, false) }
        }
        lastStart = environment.now()
        return (true, true)
    }

    private struct Found {
        var summaries: [NotificationManager.NewChaptersSummary] = []
        var covered: Set<MangaIdentifier> = []
    }

    /// nil: no answer, and nothing changes.
    private func check(_ connection: Connection) async -> Found? {
        let before = state(of: connection.key)
        let helper = environment.helper(connection.key)
        guard let address = try? helper.getConfiguredServer().absoluteString else { return nil }
        let known = before?.address == address ? before : nil

        var answer: SuwayomiNewChapters
        let seeds: Bool
        do {
            // nothing known: only the newest is wanted, to ask then from there
            answer = try await ask(helper, since: known.map { $0.mark - NewChaptersState.margin } ?? .max)
            seeds = known.map { answer.newest < $0.mark } ?? true
            if seeds {
                answer = try await ask(helper, since: answer.newest - NewChaptersState.margin)
            }
        } catch {
            LogManager.logger.info("New chapters: \(connection.key) did not answer: \(error)")
            return nil
        }

        let library = await library(of: connection)
        let series = await series(library, answer: answer, all: seeds)
        guard !Task.isCancelled else { return nil }

        // from here on without suspending: two checks at once never decide on the same chapter
        let current = state(of: connection.key)
        let outcome: NewChaptersRule.Outcome
        if seeds {
            guard current == before else { return .init() } // another check has done it in the meantime
            outcome = NewChaptersRule.seed(answer, address: address, previous: before, series: series)
        } else {
            guard let current, current.address == address else { return .init() }
            outcome = NewChaptersRule.apply(answer, to: current, series: series)
        }
        states[connection.key] = outcome.state

        let summaries = outcome.alerts.compactMap { id, chapters -> NotificationManager.NewChaptersSummary? in
            guard
                let entry = library[id]?.first,
                let last = chapters.max(by: { ($0.fetchedAt, $0.chapterNumber ?? -1, $0.id) < ($1.fetchedAt, $1.chapterNumber ?? -1, $1.id) })
            else { return nil }
            return .init(
                mangaIdentifier: .init(sourceKey: entry.sourceId, mangaKey: entry.id),
                mangaTitle: entry.title.flatMap { $0.isEmpty ? nil : $0 } ?? last.mangaTitle,
                chapterCount: chapters.count,
                lastChapter: String(last.id),
                fetchedAt: last.fetchedAt
            )
        }
        return .init(
            summaries: summaries.sorted { ($0.fetchedAt ?? 0, $1.mangaTitle) > ($1.fetchedAt ?? 0, $0.mangaTitle) },
            covered: Set(outcome.covered.flatMap { library[$0] ?? [] }.map { .init(sourceKey: $0.sourceId, mangaKey: $0.id) })
        )
    }

    private func ask(_ helper: SuwayomiHelper, since: Int) async throws -> SuwayomiNewChapters {
        let answer: SuwayomiNewChapters = try await helper.request(
            body: SuwayomiNewChaptersPayload(since: max(since, 0)),
            timeout: Self.requestTimeout
        )
        try Task.checkCancellation()
        return answer
    }

    /// The app's library of a connection, by the id of the manga on the server (the same one can be there from two of
    /// its sources).
    private func library(of connection: Connection) async -> [Int: [LibraryRefreshEntry]] {
        let entries = await environment.repositories().library.refreshEntries(category: nil).filter { connection.owns($0.sourceId) }
        return entries.reduce(into: [:]) { library, entry in
            guard let id = Int(entry.id) else { return }
            library[id, default: []].append(entry)
        }
    }

    /// What the rule needs of each series; of the ones without chapters in the answer, only that they are there (unless
    /// `all`).
    private func series(
        _ library: [Int: [LibraryRefreshEntry]],
        answer: SuwayomiNewChapters,
        all: Bool
    ) async -> [Int: NewChaptersRule.Series] {
        let repositories = environment.repositories()
        let options = environment.skipOptions()
        let excluded = environment.excludedCategories()
        let chapters = Dictionary(grouping: answer.chapters, by: \.mangaId)
        var series: [Int: NewChaptersRule.Series] = [:]
        for (id, entries) in library {
            series[id] = .init()
            guard let entry = entries.first, all || chapters[id] != nil else { continue }
            let manga = entry.toManga()
            series[id]?.skipped = await MangaManager.isSkippedBySettings(
                manga, options: options, excludedCategories: excluded, repositories: repositories
            )
            series[id]?.scanlators = entry.scanlatorFilter ?? []
            for entry in entries {
                let read = await repositories.history.migrationEntries(of: .init(sourceKey: entry.sourceId, mangaKey: entry.id))
                series[id]?.readNumbers.formUnion(read.filter(\.completed).compactMap(\.chapter))
                for chapter in chapters[id] ?? [] {
                    let identifier = ChapterIdentifier(sourceKey: entry.sourceId, mangaKey: entry.id, chapterKey: String(chapter.id))
                    if await repositories.history.progress(of: identifier).completed {
                        series[id]?.readChapters.insert(chapter.id)
                    }
                }
            }
        }
        return series
    }

    // MARK: Reading again

    private enum Reread {
        case written(newChapters: Bool)
        case waiting
        /// The connection does not answer, or there is no more time.
        case stopped
    }

    /// Reads again the series that wait for it, one by one. `answered`: the connections that answered in this run.
    /// `firstReading`: what could not be read in this reading or a later one is left for another run.
    private func reread(_ connections: [Connection], trigger: NewChaptersTrigger, answered: Set<String>, firstReading: Int) async {
        let onlyOnWifi = environment.onlyOnWifi()
        let network = environment.network()
        func ready(_ connection: Connection) -> [Int] {
            (state(of: connection.key)?.pending ?? [:])
                .filter {
                    NewChaptersRule.mayReread(
                        $0.value.reason, trigger: trigger, network: network, onlyOnWifi: onlyOnWifi, cellular: environment.cellular
                    )
                }
                .filter { id, pending in
                    guard let last = tried[connection.key]?[id], last.stamp == pending.stamp else { return true }
                    return last.reading < firstReading
                }
                .sorted { ($0.value.reason == .news ? 0 : 1, $0.key) < ($1.value.reason == .news ? 0 : 1, $1.key) }
                .map(\.key)
        }
        guard !Task.isCancelled, connections.contains(where: { !ready($0).isEmpty }) else { return }
        await environment.waitForSources()

        var changed = false
        for connection in connections {
            let library = await library(of: connection)
            for id in ready(connection) {
                guard !Task.isCancelled else { break }
                let result = await reread(id, library[id] ?? [], connection: connection.key, trigger: trigger, answers: answered.contains(connection.key))
                if case .written(true) = result { changed = true }
                if case .stopped = result { break }
            }
        }
        if changed {
            environment.libraryChanged()
        }
    }

    private func reread(
        _ id: Int,
        _ entries: [LibraryRefreshEntry],
        connection: String,
        trigger: NewChaptersTrigger,
        answers: Bool
    ) async -> Reread {
        guard !entries.isEmpty else {
            finish(id, connection: connection, stamp: nil) // no longer in the library
            return .waiting
        }
        guard let stamp = state(of: connection)?.pending[id]?.stamp else { return .waiting }
        var newChapters = false
        for entry in entries {
            let manga = entry.toManga().toNew()
            // not loaded: it goes on waiting
            guard let source = await environment.source(entry.sourceId) else { return .waiting }
            let repositories = environment.repositories()
            do {
                let outcome: RefreshOutcome? = try await environment.writes.run { [self] in
                    // done by another run while this one waited for its turn
                    guard await isPending(id, connection: connection) else { return .init(newChapterCount: 0, notifiableCount: 0, title: "") }
                    let updated = try await SuwayomiServerSources.$onlyStored.withValue(true) {
                        try await source.getMangaUpdate(manga: manga, needsDetails: false, needsChapters: true)
                    }
                    try Task.checkCancellation()
                    return await repositories.library.refresh(manga.identifier, with: updated, updateMetadata: false)
                }
                guard let outcome else { throw SourceError.message("NO_CHAPTERS") } // an empty list writes nothing
                if outcome.newChapterCount > 0 {
                    newChapters = true
                    // kept until it is asked for, which in the background is never now
                    states[connection]?.ahead.insert(id)
                    persist(connection)
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return .stopped }
                tried[connection, default: [:]][id] = (stamp, readings)
                if !answers, case .networkError = error as? SourceError { return .stopped } // no connection: not its fault
                LogManager.logger.info("New chapters: \(manga.identifier) could not be read again: \(error)")
                fail(id, connection: connection)
                return .waiting
            }
        }
        finish(id, connection: connection, stamp: stamp)
        if trigger == .opening, newChapters {
            await downloadAhead(id, entries, connection: connection)
        }
        return .written(newChapters: newChapters)
    }

    /// The series written in the background that are still in the library.
    private func downloadAhead(_ connections: [Connection]) async {
        let waiting = connections.filter { state(of: $0.key)?.ahead.isEmpty == false }
        guard !Task.isCancelled, !waiting.isEmpty else { return }
        await environment.waitForSources()
        for connection in waiting {
            let library = await library(of: connection)
            for id in (state(of: connection.key)?.ahead ?? []).sorted() {
                await downloadAhead(id, library[id] ?? [], connection: connection.key)
            }
        }
    }

    /// Forgotten only once it was asked for: cut before, or with a network that doesn't let it be queued, the next run
    /// does it. One out of the library is just forgotten.
    private func downloadAhead(_ id: Int, _ entries: [LibraryRefreshEntry], connection: String) async {
        guard entries.isEmpty || environment.canDownload() else { return }
        for entry in entries {
            guard !Task.isCancelled else { return }
            await environment.ensureAhead(entry.toManga().toNew())
        }
        guard !Task.isCancelled, entries.isEmpty || environment.canDownload() else { return }
        states[connection]?.ahead.remove(id)
        persist(connection)
    }

    private func isPending(_ id: Int, connection: String) -> Bool {
        state(of: connection)?.pending[id] != nil
    }

    /// `stamp`: the one it was read with; with another one there is something newer to read.
    private func finish(_ id: Int, connection: String, stamp: Int?) {
        guard let pending = states[connection]?.pending[id], stamp == nil || pending.stamp == stamp else { return }
        states[connection]?.pending[id] = nil
        persist(connection)
    }

    private func fail(_ id: Int, connection: String) {
        guard var pending = states[connection]?.pending[id] else { return }
        pending.failures += 1
        if pending.failures >= NewChaptersState.maxFailures {
            LogManager.logger.error("New chapters: \(connection) \(id) failed \(pending.failures) times, it is no longer tried")
            states[connection]?.pending[id] = nil
        } else {
            states[connection]?.pending[id] = pending
        }
        persist(connection)
    }

    // MARK: The state

    func state(of connection: String) -> NewChaptersState? {
        if let state = states[connection] { return state }
        let stored = environment.load(Self.stateKey(connection)).flatMap { try? JSONDecoder().decode(NewChaptersState.self, from: $0) }
        states[connection] = stored
        return stored
    }

    private func persist(_ connection: String) {
        guard let state = states[connection], let data = try? JSONEncoder().encode(state) else { return }
        environment.save(Self.stateKey(connection), data)
    }
}

// MARK: - The background task
extension NewChaptersCheck {
    nonisolated func register() {
#if !targetEnvironment(simulator)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { @Sendable [weak self] task in
            guard let self, let task = task as? BGAppRefreshTask else { return }
            self.handle(task)
        }
#endif
    }

    /// Asks the system for the next check, only with the notifications on.
    nonisolated func schedule() {
        if environment.notifications.isEnabled() {
            environment.scheduler.submit(environment.now().addingTimeInterval(Self.interval))
        } else {
            environment.scheduler.cancel()
        }
    }

    /// Runs a background task: at most `taskLimit`, and completed once, whatever comes first.
    @discardableResult
    nonisolated func handle<T: NewChaptersBackgroundTask>(_ task: T) -> Task<Void, Never> {
        let completion = BackgroundTaskCompletion { [weak task] success in
            if success {
                task?.expirationHandler = nil
            }
            task?.setTaskCompleted(success: success)
        }
        schedule()
        let work = Task {
            _ = await self.run(.background)
        }
        let limit = Task {
            await environment.sleep(Self.taskLimit)
            guard !Task.isCancelled else { return }
            work.cancel()
            completion.complete(success: false)
        }
        task.expirationHandler = {
            work.cancel()
            limit.cancel()
            completion.complete(success: false)
        }
        return Task {
            await work.value
            limit.cancel()
            completion.complete(success: !work.isCancelled)
            withExtendedLifetime(task) {}
        }
    }
}

extension NewChaptersCheck.Scheduler {
#if targetEnvironment(simulator)
    static let live = Self(submit: { _ in }, cancel: {})
#else
    static let live = Self(
        submit: { date in
            let request = BGAppRefreshTaskRequest(identifier: NewChaptersCheck.taskIdentifier)
            request.earliestBeginDate = date
            Task {
                do {
                    try await BGTaskScheduler.shared.submit(request: request)
                } catch {
                    LogManager.logger.error("Could not schedule the check of new chapters: \(error)")
                }
            }
        },
        cancel: { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: NewChaptersCheck.taskIdentifier) }
    )
#endif
}
