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

@MainActor
final class TagSearchModel: ObservableObject {
    @Published private(set) var rows: [TagSearchRow] = []
    /// Every row ended and none has a manga (D10).
    @Published private(set) var nothingFound = false

    static let libraryRowId = "library"

    init(
        tag: String,
        originSourceKey: String?,
        sources: @escaping () async -> [TagSearchSource],
        library: @escaping () async -> [AidokuRunner.Manga],
        api: @escaping (String) -> SuwayomiTagSearchApi,
        previewCount: Int = 12
    ) {}

    /// Starts the search once (R7): a second call, or coming back from a manga page, does nothing.
    func start() {}

    /// Cancels what is pending, without painting any failure.
    func cancel() {}
}

/// R11: the tag is a button for a manga of a server source, if it isn't empty.
enum SuwayomiTagButton {
    static func isButton(
        tag: String,
        sourceKey: String,
        child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) }
    ) -> Bool {
        false
    }
}
