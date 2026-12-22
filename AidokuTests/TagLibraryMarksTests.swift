//
//  TagLibraryMarksTests.swift
//  AidokuTests
//
//  SUWA-46 R2 (e), A6 and A8: library mark from the app and followed through notifications; one title per card;
//  «Opciones de <título>» and a 44 pt touch zone for «···».
//

import Foundation
import Testing

@testable import Aidoku

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[MangaIdentifier]] = []
    var all: [[MangaIdentifier]] { lock.withLock { batches } }
    func add(_ batch: [MangaIdentifier]) { lock.withLock { batches.append(batch) } }
}

@MainActor
@Suite(.serialized) struct TagLibraryMarksTests {
    private func entry(_ id: Int, serverSays: Bool = false) -> TagSearchEntry {
        .init(sourceKey: "s.1", key: "\(id)", title: "Manga \(id)", cover: nil, inLibrary: serverSays)
    }

    private func identifier(_ id: Int) -> MangaIdentifier {
        .init(sourceKey: "s.1", mangaKey: "\(id)")
    }

    @Test func theMarkIsWhatTheAppsLibraryHasNotWhatTheServerSays() async {
        let marks = TagLibraryMarks(contained: { _ in [MangaIdentifier(sourceKey: "s.1", mangaKey: "2")] }, center: NotificationCenter())
        // the server says «in library» for 1 (the app removed it) and nothing for 2 (the app has it)
        await marks.track([entry(1, serverSays: true), entry(2, serverSays: false)])
        #expect(!marks.isInLibrary(entry(1, serverSays: true)))
        #expect(marks.isInLibrary(entry(2)))
    }

    @Test func addingAndRemovingFollowTheNotifications() async throws {
        let center = NotificationCenter()
        let marks = TagLibraryMarks(contained: { _ in [] }, center: center)
        await marks.track([entry(1)])
        #expect(!marks.isInLibrary(entry(1)))
        center.post(name: .addToLibrary, object: identifier(1))
        try await eventually("the added manga is marked") { marks.isInLibrary(entry(1)) }
        center.post(name: .removeFromLibrary, object: identifier(1))
        try await eventually("the removed manga loses the mark") { !marks.isInLibrary(entry(1)) }
        // notifications of another type of object are ignored
        center.post(name: .addToLibrary, object: "no es un identificador")
        center.post(name: .addToLibrary, object: nil)
        // a valid one right after: when it is in, the two before it were already seen and ignored
        center.post(name: .addToLibrary, object: identifier(9))
        try await eventually("the later one is in") { marks.isInLibrary(entry(9)) }
        #expect(!marks.isInLibrary(entry(1)))
    }

    @Test func aMangaAlreadyKnownIsNotAskedAgain() async {
        let asked = Asked()
        let marks = TagLibraryMarks(contained: { ids in
            asked.add(ids)
            return []
        }, center: NotificationCenter())
        await marks.track([entry(1), entry(2)])
        await marks.track([entry(2), entry(3)])
        #expect(asked.all == [[identifier(1), identifier(2)], [identifier(3)]])
    }

    // MARK: Title once, and no server mark in the cards

    private func sourceText(_ path: String, file: String = #filePath) throws -> String {
        let root = URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    @Test func theCardsDrawTheTitleOnceAndTakeTheMarkFromTheApp() throws {
        for path in ["Aidoku/Features/Search/TagSearchView.swift", "Aidoku/Features/Search/TagMoreView.swift"] {
            let text = try sourceText(path)
            #expect(!text.contains("Text(entry.title)"), "\(path) repeats the title under the cover")
            #expect(!text.contains("bookmarked: entry.inLibrary"), "\(path) takes the mark from the server")
            #expect(text.contains("marks.isInLibrary(entry)"), "\(path)")
        }
    }

    // MARK: A8

    @Test func theMenuButtonHasASpokenLabelWithTheTitleInSpanishAndEnglish() {
        let es = String(format: spanishText("FOR_YOU_OPTIONS_OF") ?? "", "Pick me up")
        #expect(es == "Opciones de Pick me up")
        #expect(String(format: englishText("FOR_YOU_OPTIONS_OF") ?? "", "Pick me up") == "Options for Pick me up")
        #expect(DiscardMenuAppearance.optionsLabel(title: "Pick me up").contains("Pick me up"))
        #expect(DiscardMenuAppearance.optionsLabel(title: "Pick me up") == NSLocalizedString("FOR_YOU_OPTIONS_OF").replacingOccurrences(of: "%@", with: "Pick me up"))
    }

    @Test func theTouchZoneIsAtLeast44Points() {
        #expect(DiscardMenuAppearance.tapSize >= 44)
    }

    @Test func bothMenusUseTheLabelAndTheZone() throws {
        for path in ["Aidoku/Features/Browse/ForYou/ForYouView.swift", "Aidoku/Features/Manga/MangaDiscardViews.swift"] {
            let text = try sourceText(path)
            #expect(text.contains("DiscardMenuAppearance.optionsLabel"), "\(path)")
            #expect(text.contains("DiscardMenuAppearance.tapSize"), "\(path)")
        }
    }
}
