//
//  ReaderAutoScrollAwakeTests.swift
//  AidokuTests
//
//  SUWA-49 A4: the screen stays on while the webtoon scrolls by itself, and only then.
//

import AidokuRunner
import Foundation
import Testing
import UIKit

@testable import Aidoku

extension ImagePipelineSwappingTests.ReaderReturnPositionTests {
    @Test func theScreenStaysOnWhileItScrollsByItself() async throws {
        let app = UIApplication.shared
        let before = app.isIdleTimerDisabled
        let button = UserDefaults.standard.object(forKey: "Reader.autoScroll")
        // with the button off, the reader stops the auto scroll at the next page report
        UserDefaults.standard.set(true, forKey: "Reader.autoScroll")
        app.isIdleTimerDisabled = false
        defer {
            app.isIdleTimerDisabled = before
            UserDefaults.standard.set(button, forKey: "Reader.autoScroll")
        }
        let opened = try await webtoon(manga("despierta", [c1]), on: c1)
        let webtoon = opened.webtoon
        #expect(!app.isIdleTimerDisabled)

        webtoon.toggleAutoScroll()
        #expect(app.isIdleTimerDisabled)
        // a finger pauses it: it goes on when let go
        webtoon.scrollViewWillBeginDragging(webtoon.scrollView)
        try #require(webtoon.isAutoScrolling)
        #expect(app.isIdleTimerDisabled)
        webtoon.scrollViewDidEndDragging(webtoon.scrollView, willDecelerate: false)
        #expect(app.isIdleTimerDisabled)
        webtoon.toggleAutoScroll()
        #expect(!app.isIdleTimerDisabled)

        // leaving the reader with it going
        webtoon.toggleAutoScroll()
        #expect(app.isIdleTimerDisabled)
        opened.window.rootViewController = UIViewController()
        #expect(try await eventually { !webtoon.isAutoScrolling })
        #expect(!app.isIdleTimerDisabled)
        await opened.close()
    }
}
