//
//  SuwayomiGenresTests.swift
//  AidokuTests
//
//  SUWA-46 point 6 (D2, D4, R1, R4, R5, R8, R9): synonyms shared with the recommender and the plan for each
//  source, with the real filters of the 9 sources (21-dic) as data.
//

import Foundation
import Testing

@testable import Aidoku

private final class FixtureToken {}

enum TagFixture {
    static func data(_ name: String, _ ext: String, file: String = #filePath) throws -> Data {
        if let url = Bundle(for: FixtureToken.self).url(forResource: name, withExtension: ext) {
            return try Data(contentsOf: url)
        }
        let url = URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent("Fixtures/Suwayomi/\(name).\(ext)")
        return try Data(contentsOf: url)
    }

    static let olympus = "1596411039134168890"
    static let cerberus = "1814471239661920836"
    static let nexus = "4086183896761281232"
    static let emperor = "4562754350961964148"
    static let insanos = "4982291187322723927"
    static let taurus = "5157867187592331768"
    static let crab = "6167683270485370369"
    static let inmortal = "8879875375160764811"
    static let mhscans = "9008444898589746680"

    /// `sources{nodes{id displayName filters}}` of 21-dic, by source id.
    static func filters() throws -> [String: [SuwayomiSourceFilter]] {
        struct Answer: Decodable {
            let data: Data
            struct Data: Decodable { let sources: Sources }
            struct Sources: Decodable { let nodes: [Node] }
            struct Node: Decodable {
                let id: String
                let filters: [SuwayomiSourceFilter]
            }
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data("suwayomi-source-filters", "json"))
        return Dictionary(answer.data.sources.nodes.map { ($0.id, $0.filters) }, uniquingKeysWith: { first, _ in first })
    }
}

@Suite(.serialized) struct SuwayomiGenresTests {
    // MARK: Synonyms (D2, R1)

    @Test func theSameGenreWithDifferentNamesIsOne() {
        #expect(SuwayomiGenres.same("Aventura", "aventuras"))
        #expect(SuwayomiGenres.same("Aventura", "Adventure"))
        #expect(SuwayomiGenres.same("Acción", "accion"))
        #expect(SuwayomiGenres.same("Acción", "Action"))
        #expect(SuwayomiGenres.same("Fantasía", "FantasÍa"))
        #expect(SuwayomiGenres.same("Fantasía", "Fantasy"))
        #expect(SuwayomiGenres.same("Terror", "Horror"))
        #expect(SuwayomiGenres.same("Vida escolar", "Escolar"))
    }

    @Test func theSixSpellingsOfTheRecommenderAreJoined() {
        #expect(SuwayomiGenres.same("Acccion", "Acción"))
        #expect(SuwayomiGenres.same("Apocalipsis", "Apocalíptico"))
        #expect(SuwayomiGenres.same("Fantansia", "Fantasía"))
    }

    @Test func theThreePairsOfR1AreJoined() {
        #expect(SuwayomiGenres.same("Sistema", "Sistemas"))
        #expect(SuwayomiGenres.same("Cultivo", "Cultivation"))
        #expect(SuwayomiGenres.same("Cultivo", "Cultivación"))
        #expect(SuwayomiGenres.same("Shonen", "Shounen"))
    }

    @Test func differentGenresStayApart() {
        #expect(!SuwayomiGenres.same("Magia", "Magia negra"))
        #expect(!SuwayomiGenres.same("Acción", "Aventura"))
        #expect(!SuwayomiGenres.same("Sistema", "Pantallas de sistemas"))
        #expect(!SuwayomiGenres.same("", "Acción"))
    }

    @Test func normalizingDropsAccentsCaseSignsAndSpaces() {
        #expect(SuwayomiGenres.normalize("  Acción ") == "accion")
        #expect(SuwayomiGenres.normalize("Artes  Marciales") == "artes marciales")
        #expect(SuwayomiGenres.normalize("Anti-heroe") == "anti heroe")
        #expect(SuwayomiGenres.normalize("FantasÍa") == "fantasia")
        #expect(SuwayomiGenres.canonical("Aventuras") == "adventure")
        #expect(SuwayomiGenres.canonical("Puto-Amo") == "puto amo")
    }

    /// The table the recommender uses (copy of `generos.yaml` plus R1): every line must give the same canonical
    /// genre here, so the two can't drift apart.
    @Test func everyLineOfTheRecommendersTableGivesTheSameGenre() throws {
        let text = try #require(String(data: TagFixture.data("suwayomi-generos", "yaml"), encoding: .utf8))
        var inTable = false
        var lines = 0
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("sinonimos:") { inTable = true; continue }
            if !line.hasPrefix("  ") { if !line.hasPrefix("#") && !line.isEmpty { inTable = false }; continue }
            guard inTable, !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") else { continue }
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            #expect(SuwayomiGenres.canonical(parts[0]) == parts[1], "\(parts[0])")
            lines += 1
        }
        #expect(lines == 72) // generos.yaml of the recommender (A9)
        // and the other way round: the app doesn't have a line the recommender lacks
        #expect(SuwayomiGenres.synonyms.count == lines)
    }

    @Test func spellingsListEveryNameOfAGenre() {
        let adventure = SuwayomiGenres.spellings(of: "Aventura")
        #expect(Set(adventure) == ["aventura", "aventuras", "adventure"])
        #expect(Set(SuwayomiGenres.spellings(of: "Puto-Amo")) == ["puto amo"])
        let system = Set(SuwayomiGenres.spellings(of: "Sistemas"))
        #expect(system.isSuperset(of: ["sistema", "sistemas"]))
    }

    // MARK: Plan (D4, R8, R9) with the real filters

    private func plan(_ tag: String, _ source: String) throws -> SuwayomiTagPlan {
        SuwayomiTagPlan.make(tag: tag, filters: try #require(TagFixture.filters()[source]))
    }

    @Test func aDropdownGivesItsPositionAndTheIndexOfTheValue() throws {
        #expect(try plan("Aventura", TagFixture.olympus) == .filter(.init(position: 1, selectState: 4)))
        #expect(try plan("Magia", TagFixture.olympus) == .filter(.init(position: 1, selectState: 17)))
        #expect(try plan("Aventura", TagFixture.nexus) == .filter(.init(position: 3, selectState: 5)))
        #expect(try plan("Aventura", TagFixture.emperor) == .filter(.init(position: 1, selectState: 9)))
    }

    @Test func theValuesNameIsComparedWithoutTrailingSpacesOrAccents() throws {
        // Olympus writes «Acción » and «Shonen » with a trailing space
        #expect(try plan("Acción", TagFixture.olympus) == .filter(.init(position: 1, selectState: 1)))
        #expect(try plan("Shounen", TagFixture.olympus) == .filter(.init(position: 1, selectState: 26)))
        #expect(try plan("Sistemas", TagFixture.nexus) == .filter(.init(position: 3, selectState: 58)))
        #expect(try plan("Sistema", TagFixture.nexus) == .filter(.init(position: 3, selectState: 58)))
        #expect(try plan("Cultivation", TagFixture.emperor) == .filter(.init(position: 1, selectState: 45)))
    }

    @Test func whenSeveralValuesMatchTheOneEqualToTheTagWins() throws {
        // Olympus: «Terror» (34) and «Horror» (51); Nexus: «Escolar» (20) and «Vida Escolar» (69)
        #expect(try plan("Terror", TagFixture.olympus) == .filter(.init(position: 1, selectState: 34)))
        #expect(try plan("Horror", TagFixture.olympus) == .filter(.init(position: 1, selectState: 51)))
        #expect(try plan("Escolar", TagFixture.nexus) == .filter(.init(position: 3, selectState: 20)))
        #expect(try plan("Vida escolar", TagFixture.nexus) == .filter(.init(position: 3, selectState: 69)))
        // none is equal: the first one
        #expect(try plan("Vida escolar", TagFixture.olympus) == .filter(.init(position: 1, selectState: 36)))
    }

    /// Cerberus has three states (`triState: INCLUDE`), inside the group of position 7.
    @Test func aTriStateGroupGivesTheGroupAndTheChild() throws {
        #expect(try plan("Aventura", TagFixture.cerberus) == .filter(.init(position: 7, groupChange: .init(position: 4, triState: "INCLUDE"))))
        #expect(try plan("Acción", TagFixture.cerberus) == .filter(.init(position: 7, groupChange: .init(position: 0, triState: "INCLUDE"))))
        #expect(try plan("Adventure", TagFixture.cerberus) == .filter(.init(position: 7, groupChange: .init(position: 3, triState: "INCLUDE"))))
        #expect(try plan("Fantasía", TagFixture.cerberus) == .filter(.init(position: 7, groupChange: .init(position: 10, triState: "INCLUDE"))))
    }

    /// Taurus has check boxes (`checkBoxState: true`), and only «Acción».
    @Test func aCheckBoxGroupGivesTheGroupAndTheChild() throws {
        #expect(try plan("Acción", TagFixture.taurus) == .filter(.init(position: 9, groupChange: .init(position: 0, checkBoxState: true))))
    }

    @Test func aFilterWithOneUsefulValueThatDoesNotMatchCountsAsNone() throws {
        #expect(try plan("Aventura", TagFixture.taurus) == .unmatched(hasGenreFilter: false))
        // MHScans today: a dropdown with only «Todos»
        #expect(try plan("Acción", TagFixture.mhscans) == .unmatched(hasGenreFilter: false))
    }

    @Test func sourcesWithoutAGenreFilterHaveNoPlan() throws {
        #expect(try plan("Acción", TagFixture.insanos) == .unmatched(hasGenreFilter: false))
        #expect(try plan("Acción", TagFixture.inmortal) == .unmatched(hasGenreFilter: false))
        // Manga Crab: «Pulse 'Restablecer' para cargar los filtros»
        #expect(try plan("Acción", TagFixture.crab) == .unmatched(hasGenreFilter: false))
    }

    @Test func aSourceThatFiltersByGenreButHasNotThisTagSaysSo() throws {
        #expect(try plan("Puto-Amo", TagFixture.olympus) == .unmatched(hasGenreFilter: true))
        #expect(try plan("Torres", TagFixture.cerberus) == .unmatched(hasGenreFilter: true))
        #expect(try plan("Manhwa", TagFixture.emperor) == .unmatched(hasGenreFilter: true))
    }

    @Test func theChangeIsEncodedAsFilterChangeInputWithoutEmptyFields() throws {
        func json(_ change: SuwayomiFilterChange) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(change)) as? [String: Any])
        }
        #expect(NSDictionary(dictionary: try json(.init(position: 1, selectState: 4))) == ["position": 1, "selectState": 4])
        let group = try json(.init(position: 7, groupChange: .init(position: 4, triState: "INCLUDE")))
        #expect(NSDictionary(dictionary: group) == ["position": 7, "groupChange": ["position": 4, "triState": "INCLUDE"]])
        let box = try json(.init(position: 9, groupChange: .init(position: 0, checkBoxState: true)))
        #expect(NSDictionary(dictionary: box) == ["position": 9, "groupChange": ["position": 0, "checkBoxState": true]])
    }

    @Test func theFiltersOfTheNineSourcesAreRead() throws {
        let all = try TagFixture.filters()
        #expect(all.count == 10) // the 9 sources and the local one
        #expect(all[TagFixture.insanos]?.isEmpty == true)
        let olympus = try #require(all[TagFixture.olympus])
        #expect(olympus.count == 2)
        #expect(olympus[1].kind == .select && olympus[1].values.count == 70)
        let cerberus = try #require(all[TagFixture.cerberus])
        #expect(cerberus[7].kind == .group && cerberus[7].children.count == 35 && cerberus[7].children.allSatisfy { $0.kind == .triState })
        let taurus = try #require(all[TagFixture.taurus])
        #expect(taurus[9].kind == .group && taurus[9].children.first?.kind == .checkBox)
    }
}
