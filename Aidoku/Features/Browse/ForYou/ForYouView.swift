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

/// How a notice waits its time: injectable so the 5 s are tested with a clock and not by waiting (A10).
typealias NoticeSleep = @Sendable (TimeInterval) async -> Void

enum NoticeTimer {
    static let real: NoticeSleep = { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
}

/// What makes «Para ti» look again at the server (R8, A11): the app coming back to the foreground and Explorar showing
/// the tab. The view appearing again (a manga page closed) is `refreshIfNeeded` called by the view itself.
enum ForYouRefreshTriggers {
    static let names: [Notification.Name] = [UIApplication.didBecomeActiveNotification, .forYouTabShown]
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
    /// The store of the connection (nil without a server) and how many are discarded: «Descartados (N)».
    @Published private(set) var discardStore: SuwayomiDiscardStore?
    @Published private(set) var discardedCount = 0
    /// «Buscando más: vuelve en un rato» (D22, R16).
    @Published private(set) var searchingMore = false

    private let connection: () async -> String?
    private let cache: SuwayomiRecsCache
    private let transport: SuwayomiHelper.Transport?
    private let clock: () -> Date
    private let noticeDuration: TimeInterval
    private let sleep: NoticeSleep
    private let storeFor: (String) -> SuwayomiDiscardStore
    private var noticeTask: Task<Void, Never>?
    /// What the service wrote, as it came: the discards are applied when drawing (R11).
    private var shown: SuwayomiRecs.ForYouResult?
    private var store: SuwayomiDiscardStore?
    private var subscription: AnyCancellable?
    private var triggers: [AnyCancellable] = []
    /// How many times a notification of `ForYouRefreshTriggers` has been dealt with (tests wait for it).
    private(set) var triggersHandled = 0
    /// The last read failed (kept for the renders that come from the discards, A4).
    private var lastReadFailed = false
    /// Counts the user's actions: a failure is only shown if no later action exists (A4).
    private var intent = 0
    private var loaded = false
    private var reading = false
    private var lastRead: Date?
    private var currentConnection: String?
    /// Raised when the server changes: a read that began before it shows nothing (B4).
    private var connectionEpoch = 0
    private var reloadAfter = false
    private var connectionObserver: AnyCancellable?

    init(
        connection: @escaping () async -> String? = { await ForYouViewModel.firstConnection() },
        cache: SuwayomiRecsCache = .shared,
        transport: SuwayomiHelper.Transport? = nil,
        clock: @escaping () -> Date = Date.init,
        noticeDuration: TimeInterval = 5,
        center: NotificationCenter = .default,
        sleep: @escaping NoticeSleep = NoticeTimer.real,
        storeFor: @escaping (String) -> SuwayomiDiscardStore = { SuwayomiDiscardStore.shared(for: $0) }
    ) {
        self.connection = connection
        self.cache = cache
        self.transport = transport
        self.clock = clock
        self.noticeDuration = noticeDuration
        self.sleep = sleep
        self.storeFor = storeFor
        connectionObserver = center.publisher(for: .suwayomiConnectionChanged).sink { [weak self] note in
            guard let key = note.object as? String else { return }
            Task { @MainActor [weak self] in await self?.serverChanged(key) }
        }
    }

    /// The server of the connection changed (B4): the list and the time of the last read belonged to the old one.
    private func serverChanged(_ key: String) async {
        guard key == currentConnection else { return }
        connectionEpoch += 1
        shown = nil
        lastRead = nil
        lastReadFailed = false
        await cache.remove("\(key)|for-you")
        render(failed: false)
        if reading {
            reloadAfter = true
        } else {
            await load(force: true)
        }
    }

    /// The first Suwayomi connection with a server configured.
    static func firstConnection() async -> String? {
        await SuwayomiStartup.connectionKeys().sorted().first {
            UserDefaults.standard.string(forKey: "\($0).server") != nil
        }
    }

    /// «No me interesa» (D17): the card goes at once (the store hides it before writing), the notice is up for
    /// 5 s and, if the server doesn't keep it, the card comes back saying so (D20). No hidden queue.
    func discard(_ entry: SuwayomiRecs.Entry) async {
        guard let store else { return }
        intent += 1
        let mine = intent
        let mark = ForYouNotice.discarded(mangaId: entry.mangaId, title: entry.title)
        show(mark)
        if await store.discard(mangaId: entry.mangaId, title: entry.title, serverSourceId: entry.serverSourceId) == false,
           intent == mine, notice == mark || notice == nil {
            show(.saveFailed)
        }
    }

    /// «Deshacer» inside the 5 s: the card goes back to its place (R15).
    func undo() async {
        guard let store, case let .discarded(mangaId, _) = notice else { return }
        intent += 1
        let mine = intent
        show(nil)
        if await store.restore(mangaId: mangaId) == false, intent == mine, notice == nil {
            show(.saveFailed)
        }
    }

    private func show(_ notice: ForYouNotice?) {
        noticeTask?.cancel()
        self.notice = notice
        guard notice != nil else { return }
        let seconds = noticeDuration
        let sleep = sleep
        noticeTask = Task { [weak self] in
            await sleep(seconds)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// Listens to `ForYouRefreshTriggers` (once).
    func startObserving(center: NotificationCenter = .default) {
        guard triggers.isEmpty else { return }
        triggers = ForYouRefreshTriggers.names.map { name in
            center.publisher(for: name).sink { [weak self] _ in
                Task { @MainActor [weak self] in
                await self?.refreshIfNeeded()
                self?.triggersHandled += 1
            }
            }
        }
    }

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
        await loadOnce(force: force)
        reading = false
        if reloadAfter {
            reloadAfter = false
            await load(force: true)
        }
    }

    private func loadOnce(force: Bool) async {
        loaded = true
        guard let parentKey = await connection() else {
            shown = nil
            state = ForYouState.make(hasConnection: false, result: nil, failed: false, shown: nil)
            searchingMore = false
            return
        }
        currentConnection = parentKey
        let store = attach(parentKey)
        let key = "\(parentKey)|for-you"
        let epoch = connectionEpoch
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
            // the server changed while it was being read: this is the old one's list (B4)
            guard epoch == connectionEpoch else { return }
            await cache.set(read.result, for: key)
            shown = read.result
            lastRead = clock()
            lastReadFailed = false
            render(failed: false)
            // nil: the discards couldn't be read, the last known ones stay (R10)
            if let discards = read.discards {
                await store.apply(serverDiscards: discards, readToken: token)
            }
        } catch {
            guard epoch == connectionEpoch else { return }
            LogManager.logger.warn("Para ti no leído: \(error)")
            lastReadFailed = true
            render(failed: true)
        }
    }

    /// The store of the connection, and a new render each time its discards change.
    private func attach(_ parentKey: String) -> SuwayomiDiscardStore {
        let store = storeFor(parentKey)
        if self.store !== store {
            self.store = store
            discardStore = store
            subscription = store.didChange.sink { [weak self] in self?.render(failed: self?.lastReadFailed ?? false) }
        }
        return store
    }

    /// Draws `shown` without what is discarded (R11).
    private func render(failed: Bool) {
        discardedCount = store?.count ?? 0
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
        // first time, tab shown again, app back in the foreground and a manga page closed all end in the same call:
        // it reads again only if more than 60 s have passed (A11)
        .onAppear {
            viewModel.startObserving()
            Task { await viewModel.refreshIfNeeded() }
        }
        .overlay(alignment: .bottom) {
            noticeBar
        }
        .animation(.easeInOut(duration: 0.25), value: viewModel.notice)
    }

    /// «Descartado · Deshacer» (5 s) or «No se ha podido guardar».
    @ViewBuilder
    private var noticeBar: some View {
        if let notice = viewModel.notice {
            HStack(spacing: 6) {
                switch notice {
                    case .discarded:
                        Text(NSLocalizedString("FOR_YOU_DISCARDED"))
                        Text("·").foregroundStyle(.secondary)
                        Button(NSLocalizedString("FOR_YOU_UNDO")) {
                            Task { await viewModel.undo() }
                        }
                        .fontWeight(.semibold)
                    case .saveFailed:
                        Image(systemName: "exclamationmark.triangle")
                        Text(NSLocalizedString("FOR_YOU_SAVE_FAILED"))
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 4, y: 2)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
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
            case .allDiscarded:
                VStack(spacing: 0) {
                    headerRow(updated: nil)
                    message(viewModel.state)
                }
            case .noServer, .empty, .error:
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
            headerRow(updated: updated)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(entries) { entry in
                    card(entry)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: entries.map(\.mangaId))
            if viewModel.searchingMore {
                Text(NSLocalizedString("FOR_YOU_SEARCHING_MORE"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
        }
    }

    /// «Actualizado: …» and, on the same line, the menu with «Descartados (N)» (R8: inside the view, not in the bar).
    @ViewBuilder
    private func headerRow(updated: String?) -> some View {
        HStack {
            if let updated {
                Text(updated)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let store = viewModel.discardStore {
                Menu {
                    Button {
                        path.push(DiscardedView(store: store), title: NSLocalizedString("FOR_YOU_DISCARDED_TITLE"))
                    } label: {
                        Label(DiscardedRows.menuTitle(count: viewModel.discardedCount), systemImage: "hand.thumbsdown")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: 36, height: 30)
                        .contentShape(Rectangle())
                }
            }
        }
    }

    /// The same option as the «···» button, on long press (D17).
    private func discardButton(_ entry: SuwayomiRecs.Entry) -> some View {
        Button(role: .destructive) {
            Task { await viewModel.discard(entry) }
        } label: {
            Label(NSLocalizedString("FOR_YOU_NOT_INTERESTED"), systemImage: "hand.thumbsdown")
        }
    }

    private func menuButton(_ entry: SuwayomiRecs.Entry) -> some View {
        Menu {
            discardButton(entry)
        } label: {
            Image(systemName: "ellipsis")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.55), in: Circle())
                // the touch zone is 44 pt, bigger than what is drawn (A8)
                .frame(width: DiscardMenuAppearance.tapSize, height: DiscardMenuAppearance.tapSize)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(DiscardMenuAppearance.optionsLabel(title: entry.title))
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
        .overlay(alignment: .topTrailing) {
            menuButton(entry)
        }
        .contextMenu {
            discardButton(entry)
        }
    }
}
