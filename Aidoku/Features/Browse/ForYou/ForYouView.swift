//
//  ForYouView.swift
//  Aidoku
//
//  SUWA-18: Explorar › «Para ti», the recommendations the suwa-recs service leaves on the Suwayomi
//  server (`suwa.recs.v1`). Read when the tab opens for the first time in the session and on pull to
//  refresh; nothing is computed in the app.
//

import AidokuRunner
import Combine
import SwiftUI

/// The tabs of Explorar, in their order in the segmented control.
enum BrowseTab: Int, CaseIterable {
    case sources
    case extensions
    case migrate
    case forYou

    /// The tabs shown, in order (their index is the segment index).
    static var shown: [BrowseTab] {
        allCases
    }

    var titleKey: String {
        switch self {
            case .sources: "EXPLORE_SOURCES"
            case .extensions: "EXPLORE_EXTENSIONS"
            case .migrate: "EXPLORE_MIGRATE"
            case .forYou: "EXPLORE_FOR_YOU"
        }
    }
}

/// What «Para ti» shows.
enum ForYouState: Equatable {
    case loading
    /// No Suwayomi connection: «Conecta el servidor Suwayomi en Ajustes».
    case noServer
    /// The server has no recommendations (or they aren't valid): «Aún no hay recomendaciones…».
    case empty
    /// The server couldn't be read and there is nothing to show: message and «Reintentar».
    case error
    /// SUWA-45 R16: there were recommendations and all of them are discarded.
    case allDiscarded
    case loaded(updated: String?, entries: [SuwayomiRecs.Entry])

    /// The state for a read: `result` = what the server answered now (nil while loading or after a
    /// failure), `failed` = the read failed, `shown` = what is on screen or in Caches/ (kept when a read
    /// fails). A last run with `ok:false` changes nothing: the list and its date stay as they are.
    static func make(
        hasConnection: Bool,
        result: SuwayomiRecs.ForYouResult?,
        failed: Bool,
        shown: SuwayomiRecs.ForYouResult?,
        allDiscarded: Bool = false,
        updatedText: (String?) -> String? = { SuwayomiRecs.updatedText(at: $0) }
    ) -> ForYouState {
        guard hasConnection else { return .noServer }
        if let result {
            if result.entries.isEmpty { return allDiscarded ? .allDiscarded : .empty }
            return .loaded(updated: updatedText(result.at), entries: result.entries)
        }
        if let shown, !shown.entries.isEmpty {
            return .loaded(updated: updatedText(shown.at), entries: shown.entries)
        }
        return failed ? .error : .loading
    }

    /// Localization key of the message of a state without a list.
    var messageKey: String? {
        switch self {
            case .noServer: "FOR_YOU_NO_SERVER"
            case .empty: "FOR_YOU_EMPTY"
            case .error: "FOR_YOU_ERROR"
            case .allDiscarded: "FOR_YOU_ALL_DISCARDED"
            case .loading, .loaded: nil
        }
    }
}

/// The banner under «Para ti» (D17, D20).
enum ForYouNotice: Equatable {
    /// «Descartado · Deshacer» (5 s).
    case discarded(mangaId: Int, title: String)
    /// «No se ha podido guardar»: the card is back.
    case saveFailed
}

@MainActor
final class ForYouViewModel: ObservableObject {
    @Published private(set) var state: ForYouState = .loading
    @Published private(set) var notice: ForYouNotice?
    /// «Buscando más: vuelve en un rato» (D22, R16).
    @Published private(set) var searchingMore = false

    private let connection: () async -> String?
    private let cache: SuwayomiRecsCache
    private let transport: SuwayomiHelper.Transport?
    private let clock: () -> Date
    private let storeFor: (String) -> SuwayomiDiscardStore
    /// What the service wrote, as it came: the discards are applied when drawing (R11).
    private var shown: SuwayomiRecs.ForYouResult?
    private var store: SuwayomiDiscardStore?
    private var subscription: AnyCancellable?
    private var loaded = false
    private var reading = false
    private var lastRead: Date?

    init(
        connection: @escaping () async -> String? = { await ForYouViewModel.firstConnection() },
        cache: SuwayomiRecsCache = .shared,
        transport: SuwayomiHelper.Transport? = nil,
        clock: @escaping () -> Date = Date.init,
        noticeDuration: TimeInterval = 5,
        storeFor: @escaping (String) -> SuwayomiDiscardStore = { SuwayomiDiscardStore.shared(for: $0) }
    ) {
        self.connection = connection
        self.cache = cache
        self.transport = transport
        self.clock = clock
        self.storeFor = storeFor
    }

    /// The first Suwayomi connection with a server configured.
    static func firstConnection() async -> String? {
        await SuwayomiStartup.connectionKeys().sorted().first {
            UserDefaults.standard.string(forKey: "\($0).server") != nil
        }
    }

    /// «No me interesa» (D17).
    func discard(_ entry: SuwayomiRecs.Entry) async {}

    /// «Deshacer» inside the 5 s (R15).
    func undo() async {}

    /// The tab was opened, came back, or the app became active (R7, R8): the first time it reads; after that,
    /// only if more than 60 s have passed since the last read (one query: list, reserve, state and discards).
    func refreshIfNeeded() async {
        guard loaded, let lastRead else {
            await load(force: false)
            return
        }
        if clock().timeIntervalSince(lastRead) > SuwayomiRecs.refreshInterval {
            await load(force: true)
        }
    }

    func loadIfNeeded() async {
        await refreshIfNeeded()
    }

    /// `force`: pull to refresh, reads the metas again.
    func load(force: Bool) async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        loaded = true
        guard let parentKey = await connection() else {
            shown = nil
            state = ForYouState.make(hasConnection: false, result: nil, failed: false, shown: nil)
            searchingMore = false
            return
        }
        let store = attach(parentKey)
        let key = "\(parentKey)|for-you"
        if !force, let cached: SuwayomiRecs.ForYouResult = await cache.memory(key) {
            shown = cached
            lastRead = lastRead ?? clock()
            render(failed: false)
            return
        }
        if shown == nil {
            shown = await cache.stored(key)
        }
        if case .loaded = state {} else {
            render(failed: false)
        }
        let token = store.beginRead()
        do {
            let read = try await SuwayomiRecsReader(parentKey: parentKey, transport: transport).forYouRead()
            await cache.set(read.result, for: key)
            shown = read.result
            lastRead = clock()
            render(failed: false)
            // nil: the discards couldn't be read, the last known ones stay (R10)
            if let discards = read.discards {
                await store.apply(serverDiscards: discards, readToken: token)
            }
        } catch {
            LogManager.logger.warn("Para ti no leído: \(error)")
            render(failed: true)
        }
    }

    /// The store of the connection, and a new render each time its discards change.
    private func attach(_ parentKey: String) -> SuwayomiDiscardStore {
        let store = storeFor(parentKey)
        if self.store !== store {
            self.store = store
            subscription = store.didChange.sink { [weak self] in self?.render(failed: false) }
        }
        return store
    }

    /// Draws `shown` without what is discarded (R11).
    private func render(failed: Bool) {
        guard let shown else {
            state = ForYouState.make(hasConnection: true, result: nil, failed: failed, shown: nil)
            searchingMore = false
            return
        }
        let isHidden: (SuwayomiRecs.Entry) -> Bool = { [store] entry in
            store?.isDiscarded(mangaId: entry.mangaId, title: entry.title, serverSourceId: entry.serverSourceId) ?? false
        }
        let visible = SuwayomiRecs.visible(shown, isHidden: isHidden)
        var seen = Set<Int>()
        let candidates = (shown.entries + shown.reserve).filter { seen.insert($0.mangaId).inserted }
        let hidden = candidates.filter(isHidden).count
        searchingMore = shown.reservePublished && visible.count < SuwayomiRecs.visibleLimit && hidden > 0
        let result = SuwayomiRecs.ForYouResult(at: shown.at, entries: visible, status: shown.status)
        if failed, candidates.isEmpty {
            state = ForYouState.make(hasConnection: true, result: nil, failed: true, shown: nil)
        } else {
            state = ForYouState.make(
                hasConnection: true, result: result, failed: false, shown: nil,
                allDiscarded: visible.isEmpty && !candidates.isEmpty
            )
        }
    }
}

extension Notification.Name {
    /// R8: Explorar shows the «Para ti» tab again (the hosted view isn't re-created, so `.task` doesn't run).
    static let forYouTabShown = Notification.Name("SuwayomiForYouTabShown")
}

struct ForYouView: View {
    @StateObject private var viewModel: ForYouViewModel
    @EnvironmentObject private var path: NavigationCoordinator
    @Environment(\.scenePhase) private var scenePhase

    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 12, alignment: .top)]

    init(viewModel: @autoclosure @escaping () -> ForYouViewModel = ForYouViewModel()) {
        self._viewModel = StateObject(wrappedValue: viewModel())
    }

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .refreshable {
            await viewModel.load(force: true)
        }
        .task {
            await viewModel.refreshIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await viewModel.refreshIfNeeded() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .forYouTabShown)) { _ in
            Task { await viewModel.refreshIfNeeded() }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
            case let .loaded(updated, entries):
                grid(updated: updated, entries: entries)
            case .noServer, .empty, .error, .allDiscarded:
                message(viewModel.state)
        }
    }

    private func message(_ state: ForYouState) -> some View {
        VStack(spacing: 12) {
            Image(systemName: state == .error ? "exclamationmark.triangle" : "sparkles")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(NSLocalizedString(state.messageKey ?? ""))
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if state == .error {
                Button(NSLocalizedString("RETRY")) {
                    Task { await viewModel.load(force: true) }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .padding(.horizontal, 24)
    }

    private func grid(updated: String?, entries: [SuwayomiRecs.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let updated {
                Text(updated)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(entries) { entry in
                    card(entry)
                }
            }
        }
    }

    private func card(_ entry: SuwayomiRecs.Entry) -> some View {
        let source = SourceManager.shared.store.source(for: entry.sourceKey)
        return Button {
            path.push(MangaViewController(source: source, manga: entry.manga, parent: path.rootViewController))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                MangaGridItem(source: source, title: entry.title, coverImage: entry.cover ?? "")
                if !entry.sourceName.isEmpty {
                    Text(entry.sourceName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !entry.reason.isEmpty {
                    Text(entry.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
