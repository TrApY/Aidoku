//
//  DiscardedView.swift
//  Aidoku
//
//  SUWA-45: «Para ti» › «Descartados (N)»: what was marked «No me interesa», with its date and a button to
//  let it come back (D19, R4, R15).
//

import SwiftUI

/// One row of «Descartados».
struct DiscardedRow: Equatable, Identifiable {
    let mangaId: Int
    let title: String
    /// «21 dic 2026» (nil if the discard has no readable date).
    let date: String?

    var id: Int { mangaId }
}

enum DiscardedRows {
    /// The rows, the latest first. Without a title (a broken value) the row says «Manga <id>» (R4).
    static func make(
        _ discards: [SuwayomiDiscard],
        untitled: String = NSLocalizedString("FOR_YOU_DISCARDED_UNTITLED"),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> [DiscardedRow] {
        []
    }

    /// «Descartados (N)».
    static func menuTitle(count: Int, format: String = NSLocalizedString("FOR_YOU_MENU_DISCARDED")) -> String {
        ""
    }
}
