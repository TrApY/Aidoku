//
//  MigrationRunner.swift
//  Aidoku
//
//  Runs the migrations of a migration screen: the loading screen, what it does afterwards (MigrationFlow) and the
//  notice with its buttons (SUWA-53 M3, M9).
//

import AidokuRunner
import SwiftUI

@MainActor
final class MigrationRunner: ObservableObject {
    struct Request {
        var options: MigrationOptions
        var fromSeries: [AidokuRunner.Manga]
        var toSeries: [MangaIdentifier: AidokuRunner.Manga?]
        var withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:]
        var allowShortfall = false
    }

    typealias Migrate = @MainActor (Request, @escaping @Sendable (Float) -> Void) async -> MigrationReport

    @Published private(set) var notice: MigrationNotice?
    /// Something was not migrated since the screen opened.
    @Published private(set) var hasFailed = false

    /// Closes the screen.
    var onClose: () -> Void = {}
    /// The entries a round migrated.
    var onMigrated: ([AidokuRunner.Manga]) -> Void = { _ in }

    private let mode: MigrationMode
    private let policy: MigrationShortfallPolicy
    private let migrate: Migrate
    private var request: Request?
    private var report = MigrationReport()
    private var asked = false

    init(mode: MigrationMode, policy: MigrationShortfallPolicy = .current, migrate: Migrate? = nil) {
        self.mode = mode
        self.policy = policy
        self.migrate = migrate ?? { request, progress in
            var environment = MigrationEnvironment.live
            environment.shortfallPolicy = policy
            return await MangaManager.shared.migrate(
                options: request.options,
                fromSeries: request.fromSeries,
                toSeries: request.toSeries,
                withChapters: request.withChapters,
                allowShortfall: request.allowShortfall,
                environment: environment,
                progressReport: progress
            )
        }
    }

    func start(_ request: Request) {
        self.request = request
        report = .init()
        asked = false
        run(request)
    }

    /// A button of the notice.
    func choose(_ action: MigrationNotice.Action) {
        notice = nil
        let step = MigrationFlow.next(after: action, report: report, mode: mode)
        if action == .migrateAnyway || action == .cancel {
            asked = true
        } else if action == .retry {
            asked = false
        }
        Task {
            await waitForTheNoticeToGo()
            apply(step)
        }
    }

    private func apply(_ step: MigrationStep) {
        switch step {
            case .close:
                onClose()
            case .stay:
                break
            case let .notice(notice):
                self.notice = notice
            case let .run(ids, allowShortfall):
                guard var request else { return }
                request.fromSeries.removeAll { !ids.contains($0.identifier) }
                request.allowShortfall = allowShortfall
                run(request)
        }
    }

    private func run(_ request: Request) {
        guard let appDelegate = UIApplication.shared.appDelegate else { return }
        let several = mode != .single
        appDelegate.showLoadingIndicator(style: several ? .progress : .indefinite) {
            Task {
                if several {
                    UIApplication.shared.isIdleTimerDisabled = true
                }
                let round = await self.migrate(request) { progress in
                    Task { @MainActor in
                        UIApplication.shared.appDelegate?.indicatorProgress = progress
                    }
                }

                NotificationCenter.default.post(name: .updateLibrary, object: nil)
                NotificationCenter.default.post(name: .updateHistory, object: nil)

                if several {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
                await appDelegate.hideLoadingIndicator()

                self.report = self.report.merging(round, of: Set(request.fromSeries.map(\.identifier)))
                if !self.report.failures.isEmpty {
                    self.hasFailed = true
                }
                self.onMigrated(round.migrated.map(\.from))
                self.apply(MigrationFlow.next(report: self.report, mode: self.mode, policy: self.policy, asked: self.asked))
            }
        }
    }

    /// Nothing can be presented over an alert that is still going away.
    private func waitForTheNoticeToGo() async {
        for _ in 0..<40 {
            guard let top = UIApplication.shared.appDelegate?.topViewController else { return }
            if !(top is UIAlertController) && !top.isBeingDismissed { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

extension View {
    /// The notice of a migration that left something out, with its buttons.
    func migrationNotice(_ runner: MigrationRunner) -> some View {
        modifier(MigrationNoticeModifier(runner: runner))
    }
}

private struct MigrationNoticeModifier: ViewModifier {
    @ObservedObject var runner: MigrationRunner

    func body(content: Content) -> some View {
        content.alert(
            runner.notice?.title ?? "",
            isPresented: .init(get: { runner.notice != nil }, set: { _ in }),
            presenting: runner.notice
        ) { notice in
            ForEach(notice.actions, id: \.self) { action in
                Button(action.title, role: action == .cancel ? .cancel : nil) {
                    runner.choose(action)
                }
            }
        } message: { notice in
            Text(notice.message)
        }
    }
}
