//
//  SuwayomiGenres.swift
//  Aidoku
//
//  SUWA-46: the same genre has several names («Aventura», «aventura», «Adventure»). This normalizes them with
//  the table of the suwa-recs service (`generos.yaml`, plus the three pairs of R1) and decides, for a source,
//  which of its filter values stands for a tag (D4, R8, R9).
//

import Foundation

enum SuwayomiGenres {
    /// The table of `generos.yaml` (normalized synonym → canonical genre) plus «sistemas», «cultivo», «shonen».
    static let synonyms: [String: String] = [:]

    /// Lowercase, without accents, signs or repeated spaces.
    static func normalize(_ text: String) -> String {
        ""
    }

    /// The canonical genre of a name (its normalized form if the table doesn't know it).
    static func canonical(_ text: String) -> String {
        ""
    }

    static func same(_ lhs: String, _ rhs: String) -> Bool {
        false
    }

    /// Every spelling the table knows for the genre of `tag`, normalized and without repeats (for the database).
    static func spellings(of tag: String) -> [String] {
        []
    }
}

/// A filter of a server source, as `source(id:){filters}` gives it.
struct SuwayomiSourceFilter: Decodable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case select = "SelectFilter"
        case group = "GroupFilter"
        case checkBox = "CheckBoxFilter"
        case triState = "TriStateFilter"
        case other
    }

    let kind: Kind
    let name: String?
    let values: [String]
    let children: [SuwayomiSourceFilter]

    init(kind: Kind, name: String?, values: [String] = [], children: [SuwayomiSourceFilter] = []) {
        self.kind = kind
        self.name = name
        self.values = values
        self.children = children
    }

    init(from decoder: Decoder) throws {
        self.init(kind: .other, name: nil)
    }
}

/// One entry of `FetchSourceMangaInput.filters`: a position and one new state (inside a group: `groupChange`).
struct SuwayomiFilterChange: Encodable, Equatable, Sendable {
    struct Group: Encodable, Equatable, Sendable {
        let position: Int
        var selectState: Int?
        var checkBoxState: Bool?
        var triState: String?
    }

    let position: Int
    var selectState: Int?
    var checkBoxState: Bool?
    var triState: String?
    var groupChange: Group?
}

enum SuwayomiTagPlan: Equatable, Sendable {
    /// A value of the source's genre filter stands for the tag.
    case filter(SuwayomiFilterChange)
    /// None does. `hasGenreFilter`: the source does filter by genre (it just hasn't this one).
    case unmatched(hasGenreFilter: Bool)

    static func make(tag: String, filters: [SuwayomiSourceFilter]) -> SuwayomiTagPlan {
        .unmatched(hasGenreFilter: false)
    }
}
