//
//  MangaDiscardViews.swift
//  Aidoku
//
//  SUWA-45: «No me interesa» on the manga page (D18) and in «Relacionados» (D17).
//

import AidokuRunner
import SwiftUI

/// The notice of the manga page and of «Relacionados»: «Descartado · Deshacer» for 5 s, or «No se ha podido guardar».
@MainActor
final class DiscardNoticeModel: ObservableObject {
    @Published private(set) var notice: ForYouNotice?

    private let duration: TimeInterval
    private var timer: Task<Void, Never>?
    /// Counts the user's actions: a failure is only shown if no later action exists (A4).
    private var intent = 0

    private let sleep: NoticeSleep

    init(duration: TimeInterval = 5, sleep: @escaping NoticeSleep = NoticeTimer.real) {
        self.duration = duration
        self.sleep = sleep
    }

    func discard(store: SuwayomiDiscardStore, mangaId: Int, title: String, serverSourceId: String) async {
        intent += 1
        let mine = intent
        let mark = ForYouNotice.discarded(mangaId: mangaId, title: title)
        show(mark)
        if await store.discard(mangaId: mangaId, title: title, serverSourceId: serverSourceId) == false, intent == mine, notice == mark || notice == nil {
            show(.saveFailed)
        }
    }

    func undo(store: SuwayomiDiscardStore) async {
        guard case let .discarded(mangaId, _) = notice else { return }
        intent += 1
        let mine = intent
        show(nil)
        if await store.restore(mangaId: mangaId) == false, intent == mine, notice == nil {
            show(.saveFailed)
        }
    }

    func showFailure() {
        show(.saveFailed)
    }

    private func show(_ notice: ForYouNotice?) {
        timer?.cancel()
        self.notice = notice
        guard notice != nil else { return }
        let seconds = duration
        let sleep = sleep
        timer = Task { [weak self] in
            await sleep(seconds)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}

/// «Descartado · Deshacer» / «No se ha podido guardar» as a capsule.
struct DiscardNoticeBar: View {
    let notice: ForYouNotice
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            switch notice {
                case .discarded:
                    Text(NSLocalizedString("FOR_YOU_DISCARDED"))
                    Text("·").foregroundStyle(.secondary)
                    Button(NSLocalizedString("FOR_YOU_UNDO"), action: undo)
                        .fontWeight(.semibold)
                case .saveFailed:
                    Image(systemName: "exclamationmark.triangle")
                    Text(NSLocalizedString("FOR_YOU_SAVE_FAILED"))
            }
        }
        .font(.subheadline)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
    }
}

/// D18: on the page of a server manga outside the library, «No me interesa» / «Volver a recomendar».
struct MangaDiscardRow: View {
    @ObservedObject var store: SuwayomiDiscardStore
    @ObservedObject var notice: DiscardNoticeModel
    let mangaId: Int
    let title: String
    let serverSourceId: String

    private var discarded: Bool {
        store.discards[mangaId] != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Task {
                    if discarded {
                        await notice.undo(store: store, mangaId: mangaId)
                    } else {
                        await notice.discard(store: store, mangaId: mangaId, title: title, serverSourceId: serverSourceId)
                    }
                }
            } label: {
                Label(
                    NSLocalizedString(discarded ? "MANGA_DISCARD_UNDO" : "FOR_YOU_NOT_INTERESTED"),
                    systemImage: discarded ? "hand.thumbsdown.fill" : "hand.thumbsdown"
                )
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(height: 32)
                .foregroundStyle(discarded ? Color.white : Color.accentColor)
                .background(discarded ? Color.accentColor : Color(UIColor.secondarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            // under the button, so neither of them is squeezed
            if let current = notice.notice {
                DiscardNoticeBar(notice: current) {
                    Task { await notice.undo(store: store) }
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: notice.notice)
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }
}

extension DiscardNoticeModel {
    /// The «Volver a recomendar» of the page: restores that manga, with a failure notice if it can't.
    /// It counts as an action after the discard (B3): the notice goes and an earlier failure says nothing.
    func undo(store: SuwayomiDiscardStore, mangaId: Int) async {
        intent += 1
        let mine = intent
        show(nil)
        if await store.restore(mangaId: mangaId) == false, intent == mine, notice == nil {
            show(.saveFailed)
        }
    }
}

/// «Relacionados» of the manga page (15 stored, 10 shown, without what is discarded; D17, D23).
struct RelatedSectionView: View {
    @ObservedObject var store: SuwayomiDiscardStore
    @ObservedObject var notice: DiscardNoticeModel
    let entries: [SuwayomiRecs.Entry]
    let path: NavigationCoordinator

    private var visible: [SuwayomiRecs.Entry] {
        SuwayomiRecs.relatedVisible(entries) { entry in
            store.isDiscarded(mangaId: entry.mangaId, title: entry.title, serverSourceId: entry.serverSourceId)
        }
    }

    var body: some View {
        if SuwayomiRecs.showsRelatedSection(visible: visible, notice: notice.notice) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(NSLocalizedString("MANGA_RELATED"))
                        .font(.headline)
                    Spacer()
                    if let current = notice.notice {
                        DiscardNoticeBar(notice: current) {
                            Task { await notice.undo(store: store) }
                        }
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, 20)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(visible) { entry in
                            card(entry)
                                .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: visible.map(\.mangaId))
            .animation(.easeInOut(duration: 0.2), value: notice.notice)
            .padding(.bottom, 20)
        }
    }

    private func discardButton(_ entry: SuwayomiRecs.Entry) -> some View {
        Button(role: .destructive) {
            Task {
                await notice.discard(
                    store: store, mangaId: entry.mangaId, title: entry.title, serverSourceId: entry.serverSourceId
                )
            }
        } label: {
            Label(NSLocalizedString("FOR_YOU_NOT_INTERESTED"), systemImage: "hand.thumbsdown")
        }
    }

    private func card(_ entry: SuwayomiRecs.Entry) -> some View {
        let source = SourceManager.shared.store.source(for: entry.sourceKey)
        return Button {
            path.push(MangaViewController(source: source, manga: entry.manga, parent: path.rootViewController))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                MangaCoverView(
                    source: source,
                    coverImage: entry.cover ?? "",
                    width: 100,
                    height: 150,
                    downsampleWidth: 200
                )
                Text(entry.title)
                    .font(.footnote)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                Text(entry.reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 100, alignment: .leading)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            Menu {
                discardButton(entry)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(.black.opacity(0.55), in: Circle())
                    // the touch zone is 44 pt, bigger than what is drawn (A8)
                    .frame(width: DiscardMenuAppearance.tapSize, height: DiscardMenuAppearance.tapSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(DiscardMenuAppearance.optionsLabel(title: entry.title))
        }
        .contextMenu {
            discardButton(entry)
        }
    }
}
