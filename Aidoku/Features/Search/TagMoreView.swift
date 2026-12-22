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
    private var task: Task<Void, Never>?

    init(kind: TagMoreKind, firstEntries: [TagSearchEntry], hasMore: Bool, pageSize: Int = 30) {
        self.kind = kind
        self.pageSize = pageSize
        switch kind {
            case .filter:
                entries = firstEntries
                self.hasMore = hasMore
            case let .local(all):
                shown = min(pageSize, all.count)
                entries = Array(all.prefix(shown))
                self.hasMore = shown < all.count
        }
    }

    deinit {
        task?.cancel()
    }

    /// Starts the next page and returns: the request belongs to the model's tasks, so closing the screen cancels it
    /// (A5). The view uses this one.
    func startLoadMore() {}

    /// The next page (does nothing if one is loading or there is no more).
    func loadMore() async {
        guard hasMore, !isLoading else { return }
        switch kind {
            case let .local(all):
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
                task = loading
                await loading.value
        }
    }

    private func append(_ page: SuwayomiTagPage) {
        let known = Set(entries.map(\.id))
        entries += page.entries.map(TagSearchEntry.init).filter { !known.contains($0.id) }
        hasMore = page.hasNextPage
        nextPage += 1
        isLoading = false
    }

    private func fail() {
        loadFailed = true
        isLoading = false
    }

    func cancel() {
        task?.cancel()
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

/// «Ver más»: a grid with the manga of a row (D7).
struct TagMoreView: View {
    @StateObject private var model: TagMoreModel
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
                                Task { await model.loadMore() }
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
                        Task { await model.loadMore() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
        }
        .onDisappear { /* a manga page covers this one: it keeps loading; it is cancelled when released */ }
    }

    private func card(_ entry: TagSearchEntry) -> some View {
        let source = SourceManager.shared.store.source(for: entry.sourceKey)
        return Button {
            path.push(MangaViewController(source: source, manga: entry.manga, parent: path.rootViewController))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                MangaGridItem(source: source, title: entry.title, coverImage: entry.cover ?? "", bookmarked: entry.inLibrary)
                Text(entry.title)
                    .font(.footnote)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
        }
        .buttonStyle(.plain)
    }
}
