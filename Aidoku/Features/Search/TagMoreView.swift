//
//  TagMoreView.swift
//  Aidoku
//
//  SUWA-46 D7: «Ver más» of a row of the tag search: a SwiftUI grid that loads by pages with the same filter.
//  It doesn't use `MangaListViewController` (UIKit, F8 of SUWA-13).
//

import AidokuRunner
import SwiftUI

/// Where the rest of a row comes from.
enum TagMoreKind: Sendable {
    /// The source's genre filter, next page with the same `SuwayomiFilterChange` (R2).
    case filter(serverSourceId: String, change: SuwayomiFilterChange, api: SuwayomiTagSearchApi)
    /// What the server knows, or the library: the whole list is already here and is cut in local pages (R11).
    case local([TagSearchEntry])
}

@MainActor
final class TagMoreModel: ObservableObject {
    @Published private(set) var entries: [TagSearchEntry] = []
    @Published private(set) var hasMore = false
    @Published private(set) var isLoading = false
    /// The last page couldn't be read: the entries stay and it can be tried again.
    @Published private(set) var loadFailed = false

    private let kind: TagMoreKind
    private let pageSize: Int
    /// Filter: the next page to ask. Local: how many of the list are shown.
    private var nextPage = 2
    private var shown = 0
    private var all: [TagSearchEntry] = []
    /// The page's request lives here and holds nothing of the model, so releasing it cancels the request (A5).
    private let tasks = TagSearchTasks()
    private var current: Task<Void, Never>?

    init(kind: TagMoreKind, firstEntries: [TagSearchEntry], hasMore: Bool, pageSize: Int = 30) {
        self.kind = kind
        self.pageSize = pageSize
        switch kind {
            case .filter:
                entries = TagSearchEntry.unique(firstEntries)
                self.hasMore = hasMore
            case let .local(list):
                all = TagSearchEntry.unique(list)
                shown = min(pageSize, all.count)
                entries = Array(all.prefix(shown))
                self.hasMore = shown < all.count
        }
    }

    /// Starts the next page and returns: the request belongs to the model's tasks, so closing the screen cancels it
    /// (A5). The view uses this one.
    func startLoadMore() {
        guard hasMore, !isLoading else { return }
        switch kind {
            case .local:
                shown = min(shown + pageSize, all.count)
                entries = Array(all.prefix(shown))
                hasMore = shown < all.count
            case let .filter(serverSourceId, change, api):
                isLoading = true
                loadFailed = false
                let page = nextPage
                let loading = Task { [weak self] in
                    do {
                        let result = try await api.fetch(serverSourceId: serverSourceId, change: change, page: page)
                        guard !Task.isCancelled else { return }
                        self?.append(result)
                    } catch {
                        // closing the screen cancels this: nothing to paint then
                        guard !Task.isCancelled, !(error is CancellationError) else { return }
                        self?.fail()
                    }
                }
                tasks.add(loading)
                current = loading
        }
    }

    /// The next page, waiting for it (tests).
    func loadMore() async {
        startLoadMore()
        await current?.value
    }

    private func append(_ page: SuwayomiTagPage) {
        let known = Set(entries.map(\.id))
        entries += TagSearchEntry.unique(page.entries.map(TagSearchEntry.init)).filter { !known.contains($0.id) }
        hasMore = page.hasNextPage
        nextPage += 1
        isLoading = false
    }

    private func fail() {
        loadFailed = true
        isLoading = false
    }

    func cancel() {
        tasks.cancelAll()
        isLoading = false
    }
}

extension TagSearchModel {
    /// The grid of «Ver más» of a row (nil if the row has no more).
    func moreModel(for rowId: String, pageSize: Int = 30) -> TagMoreModel? {
        guard let row = rows.first(where: { $0.id == rowId }), let kind = moreKinds[rowId] else { return nil }
        let hasMore: Bool
        switch row.state {
            case let .library(_, more), let .byFilter(_, more), let .known(_, more): hasMore = more
            default: return nil
        }
        guard hasMore else { return nil }
        return TagMoreModel(kind: kind, firstEntries: row.state.entries, hasMore: hasMore, pageSize: pageSize)
    }
}

/// What the header of a row holds: that there is more, and how to make the grid's model when the button is pressed.
struct TagMoreButton {
    let open: () -> TagMoreModel?
}

extension TagSearchModel {
    /// The header only asks whether the row has more; the grid's model is made when the button is pressed, so
    /// closing the grid is what releases it (B2).
    func moreButton(for rowId: String) -> TagMoreButton? {
        guard hasMore(rowId) else { return nil }
        return TagMoreButton(open: { [weak self] in self?.moreModel(for: rowId) })
    }

    private func hasMore(_ rowId: String) -> Bool {
        guard let row = rows.first(where: { $0.id == rowId }), moreKinds[rowId] != nil else { return false }
        switch row.state {
            case let .library(_, more), let .byFilter(_, more), let .known(_, more): return more
            default: return false
        }
    }
}

/// «Ver más»: a grid with the manga of a row (D7).
struct TagMoreView: View {
    @StateObject private var model: TagMoreModel
    @StateObject private var marks = TagLibraryMarks()
    @EnvironmentObject private var path: NavigationCoordinator

    private let columns = [GridItem(.adaptive(minimum: 110), spacing: 12, alignment: .top)]

    init(model: @autoclosure @escaping () -> TagMoreModel) {
        self._model = StateObject(wrappedValue: model())
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(model.entries) { entry in
                    card(entry)
                        .onAppear {
                            if entry.id == model.entries.last?.id {
                                model.startLoadMore()
                            }
                        }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            if model.isLoading {
                ProgressView().padding()
            }
            if model.loadFailed {
                VStack(spacing: 8) {
                    Text(NSLocalizedString("SEARCH_SOURCE_NO_RESPONSE"))
                        .foregroundStyle(.secondary)
                    Button(NSLocalizedString("RETRY")) {
                        model.startLoadMore()
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
        }
        .task(id: model.entries.map(\.id)) { await marks.track(model.entries) }
    }

    private func card(_ entry: TagSearchEntry) -> some View {
        let source = SourceManager.shared.store.source(for: entry.sourceKey)
        return Button {
            path.push(MangaViewController(source: source, manga: entry.manga, parent: path.rootViewController))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                MangaGridItem(source: source, title: entry.title, coverImage: entry.cover ?? "", bookmarked: marks.isInLibrary(entry))
            }
        }
        .buttonStyle(.plain)
    }
}
