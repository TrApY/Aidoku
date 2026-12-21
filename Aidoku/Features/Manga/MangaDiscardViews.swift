//
//  MangaDiscardViews.swift
//  Aidoku
//
//  SUWA-45: «No me interesa» on the manga page (D18) and in «Relacionados» (D17).
//

import Foundation

/// The notice of the manga page and of «Relacionados»: «Descartado · Deshacer» for 5 s, or «No se ha podido guardar».
@MainActor
final class DiscardNoticeModel: ObservableObject {
    @Published private(set) var notice: ForYouNotice?

    init(duration: TimeInterval = 5) {}

    func discard(store: SuwayomiDiscardStore, mangaId: Int, title: String, serverSourceId: String) async {}

    func undo(store: SuwayomiDiscardStore) async {}
}
