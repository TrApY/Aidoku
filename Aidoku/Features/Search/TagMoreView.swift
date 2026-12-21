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

    init(kind: TagMoreKind, firstEntries: [TagSearchEntry], hasMore: Bool, pageSize: Int = 30) {}

    /// The next page (does nothing if one is loading or there is no more).
    func loadMore() async {}

    func cancel() {}
}

extension TagSearchModel {
    /// The grid of «Ver más» of a row (nil if the row has no more).
    func moreModel(for rowId: String, pageSize: Int = 30) -> TagMoreModel? {
        nil
    }
}
