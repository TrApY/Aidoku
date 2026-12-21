//
//  SearchSources.swift
//  Aidoku
//
//  The sources the global search looks in (active languages, plus the ones with something in the library),
//  shared by the search screen and by SUWA-46's tag search (R10).
//

import AidokuRunner
import Foundation

enum SearchSources {
    /// Of `sources`, the ones shown for the active languages or with manga in the library.
    static func visible(_ sources: [AidokuRunner.Source], active: Set<String>, inLibrary: Set<String>) -> [AidokuRunner.Source] {
        sources.filter { BrowseLanguages.shows(languages: $0.languages, sourceKey: $0.key, active: active, inLibrary: inLibrary) }
    }

    /// The loaded sources the search covers, sorted.
    static func load() async -> [AidokuRunner.Source] {
        let active = BrowseLanguages.active()
        let inLibrary = await LibrarySourceKeys.load() // searched whatever their language (SUWA-12 D M2)
        let sources = await SourceManager.shared.getLoadedSources(sorted: true, listedOnly: true)
        return visible(sources, active: active, inLibrary: inLibrary)
    }

    /// Only those of a Suwayomi server (SUWA-46 R10).
    static func serverSources(_ sources: [AidokuRunner.Source], child: (String) -> SuwayomiServerSourceConfig? = { SuwayomiConnections.shared.child($0) }) -> [AidokuRunner.Source] {
        sources.filter { child($0.key) != nil }
    }
}
