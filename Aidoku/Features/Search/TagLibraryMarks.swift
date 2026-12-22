//
//  TagLibraryMarks.swift
//  Aidoku
//
//  SUWA-46 A6: the library mark of the tag search comes from the app's library (as in `HomeScrollerView`) and
//  follows additions and removals; what the server says (`inLibrary`) says nothing about this app.
//

import Combine
import Foundation

@MainActor
final class TagLibraryMarks: ObservableObject {
    @Published private(set) var inLibrary: Set<MangaIdentifier> = []

    private let contained: ([MangaIdentifier]) async -> Set<MangaIdentifier>
    private var asked: Set<MangaIdentifier> = []
    private var subscriptions: [AnyCancellable] = []

    init(
        contained: @escaping ([MangaIdentifier]) async -> Set<MangaIdentifier> = { await DataRepositories.shared.library.contained(in: $0) },
        center: NotificationCenter = .default
    ) {
        self.contained = contained
        subscriptions = [
            center.publisher(for: .addToLibrary)
                .compactMap { $0.object as? MangaIdentifier }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] id in self?.inLibrary.insert(id) },
            center.publisher(for: .removeFromLibrary)
                .compactMap { $0.object as? MangaIdentifier }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] id in self?.inLibrary.remove(id) }
        ]
    }

    private func identifier(_ entry: TagSearchEntry) -> MangaIdentifier {
        .init(sourceKey: entry.sourceKey, mangaKey: entry.key)
    }

    /// Asks the app's library about these entries (those already known aren't asked again).
    func track(_ entries: [TagSearchEntry]) async {
        var seen = Set<MangaIdentifier>()
        let new = entries.map(identifier).filter { !asked.contains($0) && seen.insert($0).inserted }
        guard !new.isEmpty else { return }
        asked.formUnion(new)
        let found = await contained(new)
        inLibrary.formUnion(found)
    }

    func isInLibrary(_ entry: TagSearchEntry) -> Bool {
        inLibrary.contains(identifier(entry))
    }
}

/// The «···» of a card: its spoken label and the size of its touch zone (A8).
enum DiscardMenuAppearance {
    /// 44 pt is the least a finger can hit without opening the manga under it by mistake.
    static let tapSize: CGFloat = 44

    static func optionsLabel(title: String) -> String {
        String(format: NSLocalizedString("FOR_YOU_OPTIONS_OF"), title)
    }
}
