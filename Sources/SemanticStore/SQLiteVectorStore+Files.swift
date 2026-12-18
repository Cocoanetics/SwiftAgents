//
//  SQLiteVectorStore+Files.swift
//  SwiftAgents
//
//  Read access to ``SQLiteVectorStore``'s file bookkeeping, so a caller can
//  report index freshness without embedding anything.
//

#if SQLiteVectorStore

import Foundation
import SQLiteKit

extension SQLiteVectorStore {
    /// The file bookkeeping rows — the content hash recorded per (`path`,
    /// `source`) at its last index — optionally for one `source`, ordered by
    /// source then path. Lets a caller report index freshness (which documents
    /// are indexed, which have changed) without embedding anything.
    public func storedFiles(source: String? = nil) throws -> [StoredFile] {
        let query = "SELECT path, source, hash, mtime, size FROM files"
        let results = if let source {
            try database.evaluate("\(query) WHERE source = ? ORDER BY source, path;", [.text(source)])
        } else {
            try database.evaluate("\(query) ORDER BY source, path;")
        }
        return (results.first?.rows ?? []).map { row in
            StoredFile(
                path: Self.string(row[0]), source: Self.string(row[1]), hash: Self.string(row[2]),
                modified: Date(timeIntervalSince1970: TimeInterval(Self.integer(row[3]))),
                size: Self.integer(row[4])
            )
        }
    }
}

#endif
