//
//  ChapterListHeaderView.swift
//  Aidoku
//
//  Created by Skitty on 4/23/25.
//

import SwiftUI
import AidokuRunner

struct ChapterListHeaderView: View {
    private let chapterCount: Int?
    /// Of the whole series: no filter changes it (SUWA-51 D24).
    private let missingCount: Int

    @Binding var sortOption: ChapterSortOption
    @Binding var sortAscending: Bool

    @Binding var filters: [ChapterFilterOption]
    @Binding var langFilter: String?
    @Binding var scanlatorFilter: [String]

    @Binding var displayMode: ChapterTitleDisplayMode

    private var showMenu: Bool = false
    private var languages: [String] = []
    private var scanlators: [String] = []
    private var mangaId: MangaIdentifier
    /// «Descarga adelantada» of this manga (follows the setting as it changes).
    @AppStorage private var downloadAhead: Int
    /// Global «por tandas» mode, shown next to the number (follows Ajustes › Descargas as it changes).
    @AppStorage(AppSettings.downloads.downloadAheadBatches.key) private var downloadAheadBatches = false
    /// The setting is offered for this manga (library manga of a source that can download).
    private let downloadAheadAvailable: Bool

    init(
        allChapters: [AidokuRunner.Chapter]? = nil,
        filteredChapters: [AidokuRunner.Chapter]? = nil,
        missingCount: Int = 0,
        sortOption: Binding<ChapterSortOption>,
        sortAscending: Binding<Bool>,
        filters: Binding<[ChapterFilterOption]>,
        langFilter: Binding<String?>,
        scanlatorFilter: Binding<[String]>,
        displayMode: Binding<ChapterTitleDisplayMode>,
        mangaId: MangaIdentifier,
        downloadAheadAvailable: Bool = false
    ) {
        self.downloadAheadAvailable = downloadAheadAvailable
        self.chapterCount = filteredChapters?.count
        self.missingCount = missingCount
        self._sortOption = sortOption
        self._sortAscending = sortAscending
        self._filters = filters
        self._langFilter = langFilter
        self._scanlatorFilter = scanlatorFilter
        self._displayMode = displayMode
        self.mangaId = mangaId
        self._downloadAhead = AppStorage(wrappedValue: 0, DownloadAheadSetting.key(for: mangaId))

        if let allChapters, !allChapters.isEmpty {
            var languages: Set<String> = []
            var scanlators: Set<String> = []
            for chapter in allChapters {
                if let chapterScanlators = chapter.scanlators, !scanlators.isEmpty {
                    for scanlator in chapterScanlators {
                        scanlators.insert(scanlator)
                    }
                } else {
                    scanlators.insert("")
                }
                if let lang = chapter.language {
                    languages.insert(lang)
                }
            }
            self.languages = languages.sorted()
            self.scanlators = scanlators.sorted()
            self.showMenu = true
        }
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(chapterCount: chapterCount, missingCount: missingCount))
                    .font(.headline)
                    .transition(.scale) // for some reason this makes it animate correctly
                    .id("chapters")
                if let downloadAheadText = DownloadAheadSetting.indicatorText(
                    setting: downloadAhead,
                    available: downloadAheadAvailable,
                    batches: downloadAheadBatches
                ) {
                    Label(downloadAheadText, systemImage: "arrow.down.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if showMenu {
                menu
            }
        }
    }

    /// «379 capítulos · faltan 8»
    static func title(chapterCount: Int?, missingCount: Int) -> String {
        guard let chapterCount else { return NSLocalizedString("LOADING_ELLIPSIS") }
        let chapters = if chapterCount == 0 {
            NSLocalizedString("NO_CHAPTERS")
        } else if chapterCount == 1 {
            NSLocalizedString("1_CHAPTER").lowercased()
        } else {
            String(format: NSLocalizedString("%i_CHAPTERS"), chapterCount).lowercased()
        }
        guard missingCount > 0 else { return chapters }
        let missing = missingCount == 1 ? NSLocalizedString("MISSING_ONE") : String(format: NSLocalizedString("MISSING_%i"), missingCount)
        return "\(chapters) · \(missing.lowercased())"
    }

    var menu: some View {
        Menu {
            Section(NSLocalizedString("SORT_BY")) {
                ForEach(ChapterSortOption.allCases, id: \.self) { option in
                    Button {
                        if sortOption == option {
                            sortAscending.toggle()
                        } else {
                            sortOption = option
                            sortAscending = false
                        }
                    } label: {
                        Label {
                            Text(option.stringValue)
                        } icon: {
                            if sortOption == option {
                                Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                            }
                        }
                    }
                }
            }
            Section(NSLocalizedString("FILTER_BY")) {
                ForEach(ChapterFilterMethod.allCases, id: \.self) { option in
                    let filterIdx = filters.firstIndex(where: { $0.type == option })
                    Button {
                        if let filterIdx {
                            if filters[filterIdx].exclude {
                                filters.remove(at: filterIdx)
                            } else {
                                filters[filterIdx].exclude = true
                            }
                        } else {
                            filters.append(ChapterFilterOption(type: option, exclude: false))
                        }
                    } label: {
                        Label {
                            Text(option.stringValue)
                        } icon: {
                            if let filterIdx, filters[filterIdx].exclude {
                                Image(systemName: "xmark")
                            } else if filterIdx != nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                if languages.count > 1 {
                    Menu(NSLocalizedString("LANGUAGE")) {
                        ForEach(languages, id: \.self) { lang in
                            Button {
                                let langValue = langFilter == lang ? nil : lang
                                langFilter = langValue
                            } label: {
                                Label {
                                    Text(SourceLanguage.displayName(for: lang))
                                } icon: {
                                    if langFilter == lang {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
                if scanlators.count > 1 {
                    Menu(NSLocalizedString("SCANLATOR")) {
                        ForEach(scanlators, id: \.self) { scanlator in
                            Button {
                                if let filterIndex = scanlatorFilter.firstIndex(of: scanlator) {
                                    scanlatorFilter.remove(at: filterIndex)
                                } else {
                                    scanlatorFilter.append(scanlator)
                                }
                            } label: {
                                Label {
                                    Text(scanlator.isEmpty ? NSLocalizedString("NO_SCANLATOR") : scanlator)
                                } icon: {
                                    if scanlatorFilter.contains(scanlator) {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .menuActionDismissDisabled()
            Section(NSLocalizedString("TITLE_DISPLAY_MODE")) {
                ForEach(ChapterTitleDisplayMode.allCases, id: \.rawValue) { mode in
                    Button {
                        displayMode = mode
                        let key = "Manga.chapterDisplayMode.\(mangaId)"
                        if mode == .default {
                            UserDefaults.standard.removeObject(forKey: key)
                        } else {
                            UserDefaults.standard.set(mode.rawValue, forKey: key)
                        }
                    } label: {
                        Label {
                            Text(mode.localizedTitle)
                        } icon: {
                            if displayMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 21, weight: .regular))
        }
        .foregroundStyle(.tint)
    }
}
