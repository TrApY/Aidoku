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
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        let dated = discards.map { ($0, $0.at.flatMap { parser.date(from: $0) }) }
        return dated
            .sorted { ($0.1 ?? .distantPast, $0.0.mangaId) > ($1.1 ?? .distantPast, $1.0.mangaId) }
            .map { discard, date in
                let title = discard.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return DiscardedRow(
                    mangaId: discard.mangaId,
                    title: title.isEmpty ? String(format: untitled, discard.mangaId) : title,
                    date: date.map { formatter.string(from: $0) }
                )
            }
    }

    /// «Descartados (N)».
    static func menuTitle(count: Int, format: String = NSLocalizedString("FOR_YOU_MENU_DISCARDED")) -> String {
        String(format: format, count)
    }
}

/// The screen: every discard, newest first, each with «Permitir que vuelva a salir» (it can take a while to
/// come back, so it doesn't say «recommend again»; R15).
struct DiscardedView: View {
    @ObservedObject var store: SuwayomiDiscardStore
    @StateObject private var notice = DiscardNoticeModel()

    private var rows: [DiscardedRow] {
        DiscardedRows.make(Array(store.discards.values))
    }

    var body: some View {
        Group {
            if rows.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "hand.thumbsdown")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(NSLocalizedString("FOR_YOU_DISCARDED_EMPTY"))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(rows) { row in
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title)
                                    .lineLimit(2)
                                if let date = row.date {
                                    Text(date)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Button(NSLocalizedString("FOR_YOU_ALLOW_AGAIN")) {
                                Task {
                                    if await store.restore(mangaId: row.mangaId) == false {
                                        notice.showFailure()
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 150)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: rows)
        .overlay(alignment: .bottom) {
            if let current = notice.notice {
                DiscardNoticeBar(notice: current) {}
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: notice.notice)
        .task {
            await store.refresh()
        }
    }
}
