//
//  SuwayomiNewChapters.swift
//  Aidoku
//
//  SUWA-50: what the server found since a moment, in one read-only request: the chapters of its library with their
//  manga, the ids of that library and the newest `fetchedAt` of the whole server (its clock, in seconds).
//

import Foundation

struct SuwayomiNewChaptersPayload: Encodable, Sendable {
    let variables: Variables
    // no `first` in the chapters: with a limit, the oldest ones would be lost
    let query = """
        query GetNewChapters($since: LongString!) {
          chapters(
            filter: {inLibrary: {equalTo: true}, fetchedAt: {greaterThan: $since}}
            order: [{by: FETCHED_AT, byType: DESC}]
          ) {
            nodes {
              id
              mangaId
              chapterNumber
              scanlator
              fetchedAt
              isRead
              manga {
                title
              }
            }
          }
          library: mangas(condition: {inLibrary: true}) {
            nodes {
              id
            }
          }
          newest: chapters(order: [{by: FETCHED_AT, byType: DESC}], first: 1) {
            nodes {
              fetchedAt
            }
          }
        }
        """

    struct Variables: Encodable, Sendable {
        let since: String
    }

    init(since: Int) {
        variables = .init(since: String(since))
    }
}

/// The answer, as the check reads it.
struct SuwayomiNewChapters: Decodable, Sendable {
    struct Chapter: Decodable, Sendable, Equatable {
        let id: Int
        let mangaId: Int
        /// -1 when the source gives none.
        let chapterNumber: Float?
        let scanlator: String?
        let fetchedAt: Int
        let isRead: Bool
        let mangaTitle: String

        private enum CodingKeys: String, CodingKey {
            case id, mangaId, chapterNumber, scanlator, fetchedAt, isRead, manga
        }

        private struct Manga: Decodable {
            let title: String?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            mangaId = try container.decode(Int.self, forKey: .mangaId)
            chapterNumber = try container.decodeIfPresent(Float.self, forKey: .chapterNumber)
            scanlator = try container.decodeIfPresent(String.self, forKey: .scanlator)
            fetchedAt = try container.decode(Seconds.self, forKey: .fetchedAt).value
            isRead = try container.decodeIfPresent(Bool.self, forKey: .isRead) ?? false
            mangaTitle = try container.decodeIfPresent(Manga.self, forKey: .manga)?.title ?? ""
        }
    }

    /// The chapters of the library found since the moment asked for.
    let chapters: [Chapter]
    /// The ids of the manga in the server library.
    let library: Set<Int>
    /// The highest `fetchedAt` of the whole server (0 without chapters): it does not go down because a series of the
    /// library loses its last chapter.
    let newest: Int

    /// A `LongString`: the number as text.
    private struct Seconds: Decodable {
        let value: Int

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self), let value = Int(text) {
                self.value = value
            } else {
                value = try container.decode(Int.self)
            }
        }
    }

    private enum RootKeys: String, CodingKey {
        case data
    }

    private struct Root: Decodable {
        struct Nodes<Node: Decodable>: Decodable {
            let nodes: [Node]
        }

        struct Manga: Decodable {
            let id: Int
        }

        struct Newest: Decodable {
            let fetchedAt: Seconds
        }

        let chapters: Nodes<Chapter>
        let library: Nodes<Manga>
        let newest: Nodes<Newest>
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self).decode(Root.self, forKey: .data)
        chapters = root.chapters.nodes
        library = Set(root.library.nodes.map(\.id))
        newest = root.newest.nodes.first?.fetchedAt.value ?? 0
    }
}
