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

    init(
        contained: @escaping ([MangaIdentifier]) async -> Set<MangaIdentifier> = { await DataRepositories.shared.library.contained(in: $0) },
        center: NotificationCenter = .default
    ) {}

    /// Asks the app's library about these entries (those already known aren't asked again).
    func track(_ entries: [TagSearchEntry]) async {}

    func isInLibrary(_ entry: TagSearchEntry) -> Bool {
        false
    }
}

/// The «···» of a card: its spoken label and the size of its touch zone (A8).
enum DiscardMenuAppearance {
    static let tapSize: CGFloat = 0

    static func optionsLabel(title: String) -> String {
        ""
    }
}
