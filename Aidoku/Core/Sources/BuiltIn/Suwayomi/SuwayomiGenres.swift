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
    static let synonyms: [String: String] = [
        "accion": "action",
        "aventura": "adventure",
        "aventuras": "adventure",
        "artes marciales": "martial arts",
        "ciencia ficcion": "science fiction",
        "sci fi": "science fiction",
        "scifi": "science fiction",
        "fantasia": "fantasy",
        "comedia": "comedy",
        "drama": "drama",
        "dramatico": "drama",
        "romance": "romance",
        "romantico": "romance",
        "misterio": "mystery",
        "suspenso": "thriller",
        "suspense": "thriller",
        "thriller": "thriller",
        "terror": "horror",
        "horror": "horror",
        "sobrenatural": "supernatural",
        "supernatural": "supernatural",
        "psicologico": "psychological",
        "historico": "historical",
        "deportes": "sports",
        "deporte": "sports",
        "vida escolar": "school life",
        "escolar": "school life",
        "recuentos de la vida": "slice of life",
        "recuento de la vida": "slice of life",
        "slice of life": "slice of life",
        "superpoderes": "superpowers",
        "super poderes": "superpowers",
        "reencarnacion": "reincarnation",
        "regresion": "regression",
        "transmigracion": "transmigration",
        "cultivacion": "cultivation",
        "apocaliptico": "apocalyptic",
        "post apocaliptico": "apocalyptic",
        "supervivencia": "survival",
        "tragedia": "tragedy",
        "crimen": "crime",
        "guerra": "war",
        "magia": "magic",
        "juego": "game",
        "juegos": "game",
        "realidad virtual": "virtual reality",
        "monstruos": "monsters",
        "demonios": "demons",
        "bestias": "beasts",
        "venganza": "revenge",
        "villano": "villain",
        "medico": "medical",
        "militar": "military",
        "familia": "family",
        "girls love": "yuri",
        "boys love": "yaoi",
        "harem": "harem",
        "ecchi": "ecchi",
        "isekai": "isekai",
        "murim": "murim",
        "mecha": "mecha",
        "gore": "gore",
        "adulto": "adult",
        "adult": "adult",
        "adultos": "adult",
        "erotico": "smut",
        "sistemas": "sistema",
        "cultivo": "cultivation",
        "shonen": "shounen",
        "acccion": "action",
        "apocalipsis": "apocalyptic",
        "fantansia": "fantasy"
    ]

    /// Lowercase, without accents, signs or repeated spaces.
    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "es"))
        let letters = folded.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(letters).split(separator: " ").joined(separator: " ")
    }

    /// The canonical genre of a name (its normalized form if the table doesn't know it).
    static func canonical(_ text: String) -> String {
        let normalized = normalize(text)
        return synonyms[normalized] ?? normalized
    }

    static func same(_ lhs: String, _ rhs: String) -> Bool {
        let left = canonical(lhs)
        return !left.isEmpty && left == canonical(rhs)
    }

    /// Every spelling the table knows for the genre of `tag`, normalized and without repeats (for the database).
    static func spellings(of tag: String) -> [String] {
        let genre = canonical(tag)
        guard !genre.isEmpty else { return [] }
        var names = [normalize(tag), genre]
        names += synonyms.filter { $0.value == genre }.keys.sorted()
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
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

    private enum CodingKeys: String, CodingKey {
        case typename = "__typename"
        case name, values, filters
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let typename = try? container.decodeIfPresent(String.self, forKey: .typename)
        self.init(
            kind: typename.flatMap(Kind.init(rawValue:)) ?? .other,
            name: try? container.decodeIfPresent(String.self, forKey: .name),
            values: (try? container.decodeIfPresent([String].self, forKey: .values)) ?? [],
            children: (try? container.decodeIfPresent([SuwayomiSourceFilter].self, forKey: .filters)) ?? []
        )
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

    /// The name the sources give the filter that holds the genres.
    private static func isGenreFilter(_ filter: SuwayomiSourceFilter) -> Bool {
        let name = SuwayomiGenres.normalize(filter.name ?? "")
        return ["genero", "generos", "genre", "genres"].contains(name)
    }

    /// «Todos» / «All»: the value that means no genre.
    private static func isAny(_ value: String) -> Bool {
        ["todos", "todas", "all", "any", "cualquiera"].contains(SuwayomiGenres.normalize(value))
    }

    /// The index of the value that stands for `tag` among `names`: the one equal to the tag (without accents nor
    /// case) if there is one, else the first one of the same canonical genre (R8).
    private static func bestMatch(tag: String, names: [String]) -> Int? {
        let wanted = SuwayomiGenres.normalize(tag)
        var first: Int?
        for (index, name) in names.enumerated() where !isAny(name) && SuwayomiGenres.same(name, tag) {
            if SuwayomiGenres.normalize(name) == wanted { return index }
            first = first ?? index
        }
        return first
    }

    /// What to ask a source for `tag` (D4). Values of the genre filter, read from the source when the screen
    /// opens (R4), decide: position and value always come from `filters`.
    static func make(tag: String, filters: [SuwayomiSourceFilter]) -> SuwayomiTagPlan {
        var hasGenreFilter = false
        for (position, filter) in filters.enumerated() where isGenreFilter(filter) {
            switch filter.kind {
                case .select:
                    let useful = filter.values.filter { !isAny($0) }
                    if let index = bestMatch(tag: tag, names: filter.values) {
                        return .filter(.init(position: position, selectState: index))
                    }
                    hasGenreFilter = hasGenreFilter || useful.count > 1
                case .group:
                    let names = filter.children.map { $0.name ?? "" }
                    let usable = filter.children.enumerated().filter { [.checkBox, .triState].contains($0.element.kind) }
                    if let index = bestMatch(tag: tag, names: names), [.checkBox, .triState].contains(filter.children[index].kind) {
                        let group: SuwayomiFilterChange.Group = filter.children[index].kind == .triState
                            ? .init(position: index, triState: "INCLUDE")
                            : .init(position: index, checkBoxState: true)
                        return .filter(.init(position: position, groupChange: group))
                    }
                    hasGenreFilter = hasGenreFilter || usable.count > 1
                default:
                    break
            }
        }
        return .unmatched(hasGenreFilter: hasGenreFilter)
    }
}
