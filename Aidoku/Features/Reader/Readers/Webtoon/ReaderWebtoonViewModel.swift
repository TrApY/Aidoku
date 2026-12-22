//
//  ReaderWebtoonViewModel.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 9/27/22.
//

import AidokuRunner
import Foundation

@MainActor
class ReaderWebtoonViewModel: ReaderPagedViewModel {
    func setPages(chapter: AidokuRunner.Chapter, pages: [Page]) {
        self.chapter = chapter
        self.pages = pages // pendiente[A2#9]
        if preloadedChapter == chapter {
             // pendiente[A2#10]
            preloadedPages = []
        }
    }
}
