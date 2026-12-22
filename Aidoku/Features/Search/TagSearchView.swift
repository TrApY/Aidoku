//
//  TagSearchView.swift
//  Aidoku
//
//  SUWA-46: press a tag on the manga page and see other manga with it: «En tu biblioteca», the source you come
//  from and the rest of the server's sources, one row each (D3).
//

import AidokuRunner
import Foundation
import SwiftUI

/// A source of the server the tag is looked up in.
struct TagSearchSource: Equatable, Sendable {
    let key: String
    let name: String
    let parentKey: String
    let serverSourceId: String
    var imageUrl: URL?
}

/// A manga of a row.
struct TagSearchEntry: Equatable, Identifiable, Sendable {
    let sourceKey: String
    let key: String
    let title: String
    let cover: String?
    let inLibrary: Bool

    var id: String { "\(sourceKey)|\(key)" }

    var manga: AidokuRunner.Manga {
        .init(sourceKey: sourceKey, key: key, title: title, cover: cover)
    }
}

/// What a row shows (R3).
enum TagSearchRowState: Equatable, Sendable {
    case loading
    /// «En tu biblioteca».
    case library([TagSearchEntry], hasMore: Bool)
    /// With the source's genre filter.
    case byFilter([TagSearchEntry], hasMore: Bool)
    /// «Solo los que el servidor ya conoce».
    case known([TagSearchEntry], hasMore: Bool)
    /// «Sin resultados».
    case noResults
    /// «Esta fuente no deja buscar por etiqueta».
    case unsupported
    /// «No tiene esta etiqueta».
    case noTag
    /// «No respondió».
    case failed
}

/// A row with all its state: two rows are equal only if everything is, so a row that goes from loading to
/// results is redrawn (R3).
struct TagSearchRow: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let source: TagSearchSource?
    var state: TagSearchRowState
}

/// The tasks of a screen: they are cancelled when the screen is gone (the owner is released), not when it is
/// only covered by another one (R7).
final class TagSearchTasks {
    private var tasks: [Task<Void, Never>] = []

    func add(_ task: Task<Void, Never>) {
        tasks.append(task)
    }

    func cancelAll() {
        tasks.forEach { $0.cancel() }
    }

    deinit {
        tasks.forEach { $0.cancel() }
    }
}

/// The filter reads of a screen, by connection, that can all be cancelled from the handler of the task that waits
/// for them (A5).
private final class FilterReads: @unchecked Sendable {
    typealias Read = Task<Result<[String: [SuwayomiSourceFilter]], Error>, Never>
    private let lock = NSLock()
    private var reads: [String: Read] = [:]

    func read(for parentKey: String, make: () -> Read) -> Read {
        lock.withLock {
            if let read = reads[parentKey] { return read }
            let read = make()
            reads[parentKey] = read
            return read
        }
    }

    func cancelAll() {
        lock.withLock { reads.values.forEach { $0.cancel() } }
    }
}

extension TagSearchEntry {
    /// The same manga twice in a page would repeat an id in a `ForEach`: the first one stays (A12).
    static func unique(_ entries: [TagSearchEntry]) -> [TagSearchEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
    }
}

@MainActor
final class TagSearchModel: ObservableObject {
    @Published private(set) var rows: [TagSearchRow] = []
    /// Every row ended and none has a manga (D10).
    @Published private(set) var nothingFound = false

    static let libraryRowId = "library"

    private let tag: String
    private let originSourceKey: String?
    private let sourcesLoader: () async -> [TagSearchSource]
    private let libraryLoader: () async -> [AidokuRunner.Manga]
    private let apiFor: (String) -> SuwayomiTagSearchApi
    private let previewCount: Int
    private let tasks = TagSearchTasks()
    private var started = false
    /// Where the rest of each row comes from, for «Ver más» (D7).
    var moreKinds: [String: TagMoreKind] = [:]

    init(
        tag: String,
        originSourceKey: String?,
        sources: @escaping () async -> [TagSearchSource],
        library: @escaping () async -> [AidokuRunner.Manga],
        api: @escaping (String) -> SuwayomiTagSearchApi,
        previewCount: Int = 12
    ) {
        self.tag = tag
        self.originSourceKey = originSourceKey
        self.sourcesLoader = sources
        self.libraryLoader = library
        self.apiFor = api
        self.previewCount = previewCount
    }

    /// Starts the search once (R7): a second call, or coming back from a manga page, does nothing.
    func start() {
        guard !started else { return }
        started = true
        let tag = tag
        let origin = originSourceKey
        let loadSources = sourcesLoader
        let loadLibrary = libraryLoader
        let apiFor = apiFor
        let preview = previewCount
        // nothing in this task holds the model: only `weak self` at each update, so releasing the model cancels it
        tasks.add(Task { [weak self] in
            let list = await loadSources()
            if Task.isCancelled { return }
            let ordered = Self.order(list, origin: origin)
            await self?.begin(ordered)
            let manga = await loadLibrary()
            if Task.isCancelled { return }
            let library = Self.libraryState(tag: tag, manga: manga, preview: preview)
            await self?.update(Self.libraryRowId, library.state, more: library.all.map { .local($0) })
            // one read of the filters per connection, valid while the screen lives (R4); a cancellation of this task
            // reaches them (A5)
            let reads = FilterReads()
            await withTaskCancellationHandler {
                await withTaskGroup(of: Void.self) { group in
                    for source in ordered {
                        let api = apiFor(source.parentKey)
                        let read = reads.read(for: source.parentKey) {
                            Task { await Result { try await api.loadFilters() } }
                        }
                        group.addTask { [weak self] in
                            if let outcome = await Self.search(tag: tag, source: source, filters: read, api: api, preview: preview) {
                                await self?.update(source.key, outcome.state, more: outcome.more)
                            }
                        }
                    }
                }
            } onCancel: {
                reads.cancelAll()
            }
        })
    }

    /// Cancels what is pending, without painting any failure.
    func cancel() {
        tasks.cancelAll()
    }

    // MARK: Rows

    /// The library row, then the source the user comes from, then the rest as they come.
    private nonisolated static func order(_ sources: [TagSearchSource], origin: String?) -> [TagSearchSource] {
        guard let origin, let index = sources.firstIndex(where: { $0.key == origin }) else { return sources }
        var all = sources
        all.insert(all.remove(at: index), at: 0)
        return all
    }

    private func begin(_ sources: [TagSearchSource]) {
        rows = [.init(id: Self.libraryRowId, title: NSLocalizedString("TAG_SEARCH_LIBRARY"), source: nil, state: .loading)]
            + sources.map { .init(id: $0.key, title: $0.name, source: $0, state: .loading) }
        refreshNothingFound()
    }

    private func update(_ id: String, _ state: TagSearchRowState, more: TagMoreKind? = nil) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        moreKinds[id] = more
        rows[index].state = state
        refreshNothingFound()
    }

    private func refreshNothingFound() {
        let ended = !rows.isEmpty && !rows.contains { $0.state == .loading }
        // a row that didn't answer means «we don't know», not «there is nothing» (H7)
        nothingFound = ended && !rows.contains { !$0.state.entries.isEmpty || $0.state == .failed }
    }

    /// «En tu biblioteca»: by canonical genre, from what the app already has (R11).
    private nonisolated static func libraryState(
        tag: String, manga: [AidokuRunner.Manga], preview: Int
    ) -> (state: TagSearchRowState, all: [TagSearchEntry]?) {
        let entries = TagSearchEntry.unique(manga
            .filter { ($0.tags ?? []).contains { SuwayomiGenres.same($0, tag) } }
            .map { TagSearchEntry(sourceKey: $0.sourceKey, key: $0.key, title: $0.title, cover: $0.cover, inLibrary: true) })
        guard !entries.isEmpty else { return (.noResults, nil) }
        return (.library(Array(entries.prefix(preview)), hasMore: entries.count > preview), entries)
    }

    private struct Outcome {
        let state: TagSearchRowState
        var more: TagMoreKind?
    }

    /// One server source (D4): its filter, else what the server knows, else the message. nil: cancelled.
    private nonisolated static func search(
        tag: String,
        source: TagSearchSource,
        filters: Task<Result<[String: [SuwayomiSourceFilter]], Error>, Never>,
        api: SuwayomiTagSearchApi,
        preview: Int
    ) async -> Outcome? {
        let all: [String: [SuwayomiSourceFilter]]
        switch await filters.value {
            case let .success(value): all = value
            case .failure: return Task.isCancelled ? nil : Outcome(state: .failed)
        }
        do {
            switch SuwayomiTagPlan.make(tag: tag, filters: all[source.serverSourceId] ?? []) {
                case let .filter(change):
                    let page = try await api.fetch(serverSourceId: source.serverSourceId, change: change, page: 1)
                    let entries = TagSearchEntry.unique(page.entries.map(TagSearchEntry.init))
                    if entries.isEmpty { return Outcome(state: .noResults) }
                    return Outcome(
                        state: .byFilter(entries, hasMore: page.hasNextPage),
                        more: .filter(serverSourceId: source.serverSourceId, change: change, api: api)
                    )
                case let .unmatched(hasGenreFilter):
                    let known = try await api.known(serverSourceId: source.serverSourceId, tag: tag)
                    if known.isEmpty { return Outcome(state: hasGenreFilter ? .noTag : .unsupported) }
                    let all = TagSearchEntry.unique(known.map(TagSearchEntry.init))
                    return Outcome(state: .known(Array(all.prefix(preview)), hasMore: all.count > preview), more: .local(all))
            }
        } catch {
            // a cancellation is never «No respondió» (R7)
            return Task.isCancelled || error is CancellationError ? nil : Outcome(state: .failed)
        }
    }
}

extension TagSearchEntry {
    init(_ entry: SuwayomiTagEntry) {
        self.init(sourceKey: entry.sourceKey, key: "\(entry.mangaId)", title: entry.title, cover: entry.cover, inLibrary: entry.inLibrary)
    }
}

extension TagSearchRowState {
    var entries: [TagSearchEntry] {
        switch self {
            case let .library(entries, _), let .byFilter(entries, _), let .known(entries, _): entries
            default: []
        }
    }
}

extension Result where Failure == Error {
    /// `Result { try await … }`.
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

/// R11: the tag is a button for a manga of a server source, if it isn't empty.
enum SuwayomiTagButton {
    static func isButton(
        tag: String,
        sourceKey: String,
        child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) }
    ) -> Bool {
        !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && child(sourceKey) != nil
    }
}

// MARK: View

struct TagSearchView: View {
    @StateObject private var model: TagSearchModel
    @StateObject private var marks = TagLibraryMarks()
    @EnvironmentObject private var path: NavigationCoordinator

    init(tag: String, originSourceKey: String?) {
        self._model = StateObject(wrappedValue: TagSearchModel.live(tag: tag, originSourceKey: originSourceKey))
    }

    init(model: @autoclosure @escaping () -> TagSearchModel) {
        self._model = StateObject(wrappedValue: model())
    }

    var body: some View {
        List {
            ForEach(model.rows) { row in
                Section {
                    rowContent(row)
                } header: {
                    header(row)
                }
            }
            if model.nothingFound {
                Text(NSLocalizedString("TAG_SEARCH_NOTHING"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        // `start` only starts once: covering the screen with a manga page and coming back doesn't restart it (R7)
        .onAppear { model.start() }
    }

    private func header(_ row: TagSearchRow) -> some View {
        HStack {
            if let source = row.source {
                SourceIconView(sourceId: source.key, imageUrl: source.imageUrl, iconSize: 29)
                    .scaleEffect(0.75)
            } else {
                Image(systemName: "books.vertical")
            }
            Text(row.title)
            Spacer()
            if let more = model.moreButton(for: row.id) {
                Button(NSLocalizedString("VIEW_MORE")) {
                    path.push(TagMoreView(model: more.open() ?? TagMoreModel(kind: .local([]), firstEntries: [], hasMore: false)), title: row.title)
                }
                .font(.body)
            }
        }
        .textCase(nil)
        .font(.headline)
        .foregroundStyle(.primary)
    }

    @ViewBuilder
    private func rowContent(_ row: TagSearchRow) -> some View {
        switch row.state {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowSeparator(.hidden)
            case let .library(entries, _), let .byFilter(entries, _):
                carousel(entries)
            case let .known(entries, _):
                VStack(alignment: .leading, spacing: 6) {
                    Text(NSLocalizedString("TAG_SEARCH_KNOWN"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    carousel(entries)
                }
                .listRowSeparator(.hidden)
            case .noResults:
                GlobalSearchEmptyRow(status: .noResults)
            case .failed:
                GlobalSearchEmptyRow(status: .failed)
            case .unsupported:
                note("TAG_SEARCH_UNSUPPORTED")
            case .noTag:
                note("TAG_SEARCH_NO_TAG")
        }
    }

    private func note(_ key: String) -> some View {
        Text(NSLocalizedString(key))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowSeparator(.hidden)
    }

    private func carousel(_ entries: [TagSearchEntry]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(entries) { entry in
                    card(entry)
                }
            }
        }
        .task(id: entries.map(\.id)) { await marks.track(entries) }
        .listRowInsets(.init(top: 4, leading: 16, bottom: 12, trailing: 0))
        .listRowSeparator(.hidden)
    }

    /// Each manga opens its own page with its own source (the library row mixes sources).
    private func card(_ entry: TagSearchEntry) -> some View {
        let source = SourceManager.shared.store.source(for: entry.sourceKey)
        return Button {
            path.push(MangaViewController(source: source, manga: entry.manga, parent: path.rootViewController))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                // the cover already carries the title: it is drawn once (A6)
                MangaGridItem(source: source, title: entry.title, coverImage: entry.cover ?? "", bookmarked: marks.isInLibrary(entry))
                    .frame(width: 110)
            }
        }
        .buttonStyle(.plain)
    }
}

extension TagSearchModel {
    /// The screen with the real sources, library and server.
    static func live(tag: String, originSourceKey: String?) -> TagSearchModel {
        TagSearchModel(
            tag: tag,
            originSourceKey: originSourceKey,
            sources: {
                SearchSources.serverSources(await SearchSources.load()).compactMap { source in
                    SuwayomiConnections.shared.child(source.key).map {
                        TagSearchSource(key: source.key, name: source.name, parentKey: $0.parentKey, serverSourceId: $0.serverSourceId, imageUrl: source.imageUrl)
                    }
                }
            },
            library: { await DataRepositories.shared.library.entries(category: nil) },
            api: { SuwayomiTagSearchApi(parentKey: $0) }
        )
    }
}
