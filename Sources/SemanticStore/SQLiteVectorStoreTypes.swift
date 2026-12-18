//
//  SQLiteVectorStoreTypes.swift
//  SwiftAgents
//
//  Errors and store-specific value types of ``SQLiteVectorStore``. The shared
//  search/indexing value types (`MemoryMatch`, `IndexOutcome`, `SyncSummary`)
//  live un-gated in SemanticStore.swift, where the store-agnostic protocol is
//  declared.
//

#if SQLiteVectorStore

import Foundation
import Providers

/// A chunk whose embedding the caller already computed — the input to
/// ``SQLiteVectorStore/indexChunks(_:path:source:hash:)``, e.g. when migrating
/// an existing index without re-embedding it.
public struct EmbeddedChunk: Sendable {
    public let text: String
    public let embedding: Vector
    /// 1-indexed line span within the document; `0`/`0` means the chunk
    /// covers the whole artifact.
    public let startLine: Int
    public let endLine: Int

    public init(text: String, embedding: Vector, startLine: Int = 0, endLine: Int = 0) {
        self.text = text
        self.embedding = embedding
        self.startLine = startLine
        self.endLine = endLine
    }
}

/// One row of the store's file bookkeeping: the content hash recorded when
/// (`path`, `source`) was last indexed, as returned by
/// ``SQLiteVectorStore/storedFiles(source:)``.
public struct StoredFile: Equatable, Sendable {
    public let path: String
    public let source: String
    /// Empty when the document's chunks were replaced without a hash (e.g. a
    /// direct `indexText`), i.e. its indexed content is of unknown freshness.
    public let hash: String
    /// The file's modification date for ``SQLiteVectorStore/indexFile(at:source:workspaceDir:)``,
    /// the indexing time for ``SQLiteVectorStore/indexChunks(_:path:source:hash:)``.
    public let modified: Date
    /// Content size in UTF-8 bytes.
    public let size: Int

    public init(path: String, source: String, hash: String, modified: Date, size: Int) {
        self.path = path
        self.source = source
        self.hash = hash
        self.modified = modified
        self.size = size
    }
}

/// Errors thrown by ``SQLiteVectorStore``.
public enum SQLiteVectorStoreError: Error, CustomStringConvertible {
    case dimensionMismatch(expected: Int, got: Int)
    case embeddingConfigurationChanged(stored: String?, current: String)

    public var description: String {
        switch self {
            case let .dimensionMismatch(expected, got):
                return "embedding dimension \(got) does not match store dimension \(expected)"
            case let .embeddingConfigurationChanged(stored, current):
                return "stored embeddings use a different model or prompt format "
                    + "(fingerprint \(stored ?? "none") ≠ \(current)) — rebuild the index"
        }
    }
}

#endif
