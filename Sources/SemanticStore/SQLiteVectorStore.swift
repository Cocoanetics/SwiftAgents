//
//  SQLiteVectorStore.swift
//  SwiftAgents
//
//  A persistent, SQLite-backed cousin of `LocalVectorStore`. Embeddings live
//  in a sqlite-vec `vec0` index (cosine KNN runs inside the engine) and the
//  chunk text is mirrored into an FTS5 index, so one store answers semantic
//  (`search`), keyword (`keywordSearch`), and fused (`hybridSearch`) queries.
//
//  Provenance + incremental indexing mirror openclaw's memory engine: every
//  chunk records its source `path`, a `source` category, and its line span
//  (`startLine`/`endLine`); a `files` table tracks per-file hashes so re-
//  indexing skips unchanged files and prunes deleted ones; and results render
//  a `source:path:start:end` citation.
//
//  Backed by `SQLiteKit` (Cocoanetics/SQLiteKit); gated behind the package's
//  opt-in `SQLiteVectorStore` trait, so the default build never compiles it.
//

#if SQLiteVectorStore

import Foundation
import Providers
import SQLiteKit

/// Stores text chunks and their embeddings in SQLite, searchable by semantic
/// similarity (sqlite-vec `vec0`, cosine), full-text keyword match (FTS5), or a
/// fusion of both — with file-level provenance and incremental re-indexing.
public final class SQLiteVectorStore {
    /// Where the database lives. `.memory` is ephemeral; `.file` persists.
    public enum Storage {
        case memory
        case file(String)
    }

    /// Internal (not private) so tests can stage legacy schemas.
    let database: SQLiteDatabase
    private let embeddingProvider: EmbeddingProvider
    /// Fixed once the first vector is indexed (or recovered on reopen).
    private var dimensions: Int?

    /// Opens (or creates) a store. `.memory` is ephemeral; `.file(path)`
    /// persists and recovers prior vectors on reopen. On Apple platforms the
    /// embedding provider defaults to on-device `NLContextualEmbedding` (no API
    /// key, no extra model); elsewhere supply one explicitly (e.g. `OpenAI`).
    ///
    /// Throws ``SQLiteVectorStoreError/embeddingConfigurationChanged(stored:current:)``
    /// when a persisted index holds chunks embedded with a different model or
    /// task-prefix format than the provider would produce now — the index is a
    /// cache, so discard the file and rebuild (Canon's `WikiSearchIndex` does
    /// exactly that).
    public init(storage: Storage = .memory, embeddingProvider: EmbeddingProvider? = nil) throws {
        #if canImport(NaturalLanguage)
        self.embeddingProvider = embeddingProvider ?? ContextualEmbeddingProvider()
        #else
        guard let embeddingProvider else {
            preconditionFailure(
                "SQLiteVectorStore requires an explicit embeddingProvider on platforms without NaturalLanguage."
            )
        }
        self.embeddingProvider = embeddingProvider
        #endif

        let location: SQLiteDatabase.Location
        switch storage {
            case .memory: location = .memory
            case let .file(path): location = .file(path)
        }
        self.database = try SQLiteDatabase(location)
        try ensureBaseSchema()
        self.dimensions = try Self.readConfiguredDimensions(database)
        try migrateVectorSchemaIfNeeded()
        try checkEmbeddingFingerprint()
    }

    /// Number of indexed chunks.
    public func count() throws -> Int {
        guard let row = try database.evaluate("SELECT count(*) FROM chunks;").first?.rows.first,
              case let .integer(value) = row[0] else { return 0 }
        return Int(value)
    }

    // MARK: - Indexing

    /// Chunks `text` (line-aware, with overlap), embeds each chunk, and stores
    /// it under (`path`, `source`). Re-indexing the same (`path`, `source`)
    /// replaces its previous chunks. Returns the number of chunks stored.
    @discardableResult
    public func indexText(_ text: String, path: String, source: String = "memory") async throws -> Int {
        // Embed first (the only async work), then write synchronously — keeps
        // the non-Sendable SQLite handles off the await path.
        var pending: [EmbeddedChunk] = []
        for chunk in LineChunker.chunk(text) {
            guard let embedding = try await embeddingProvider.embedding(for: chunk.text, role: .document)
            else { continue }
            pending.append(EmbeddedChunk(
                text: chunk.text, embedding: embedding, startLine: chunk.startLine, endLine: chunk.endLine
            ))
        }
        return try writeChunks(pending, path: path, source: source)
    }

    /// Stores already-embedded `chunks` under (`path`, `source`) without
    /// calling the embedding provider — e.g. to migrate an existing index.
    /// The vectors must come from the same model (and task-prefix format) as
    /// this store's provider, or similarity against embedded queries is
    /// meaningless. Re-indexing the same (`path`, `source`) replaces its
    /// previous chunks. When `hash` is given it is recorded as the document's
    /// content hash (see ``storedFiles(source:)``). Returns the number of
    /// chunks stored.
    @discardableResult
    public func indexChunks(
        _ chunks: [EmbeddedChunk],
        path: String,
        source: String = "memory",
        hash: String? = nil
    ) throws -> Int {
        let count = try writeChunks(chunks, path: path, source: source)
        if let hash {
            let size = chunks.reduce(0) { $0 + $1.text.utf8.count }
            try upsertFile(
                path: path, source: source, hash: hash,
                mtime: Int(Date().timeIntervalSince1970), size: size
            )
        }
        return count
    }

    /// Replaces the chunks of (`path`, `source`) with `chunks` in one
    /// transaction across `chunks`, `vec_chunks`, and `fts_chunks`. Clears the
    /// document's recorded hash first, so a stale one can never vouch for the
    /// new content — callers that know the new hash record it afterwards. The
    /// `files` row itself stays, so `prune` still finds the document.
    private func writeChunks(_ chunks: [EmbeddedChunk], path: String, source: String) throws -> Int {
        try database.execute("UPDATE files SET hash = '' WHERE path = ? AND source = ?;", [.text(path), .text(source)])
        guard let first = chunks.first else {
            try deleteChunks(path: path, source: source)   // nothing to store → clear prior
            return 0
        }
        try ensureVectorSchema(dimensions: first.embedding.count)
        guard let dimensions else { return 0 }

        let model = embeddingProvider.embeddingModelIdentifier
        let now = Int(Date().timeIntervalSince1970)
        try database.execute("BEGIN;")
        do {
            try deleteChunks(path: path, source: source)
            let insertChunk = try SQLiteStatement(database, """
                INSERT INTO chunks(path, source, start_line, end_line, hash, model, text, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                """)
            let insertVector = try SQLiteStatement(
                database, "INSERT INTO vec_chunks(chunk_id, embedding, source) VALUES (?, ?, ?);"
            )
            let insertText = try SQLiteStatement(
                database, "INSERT INTO fts_chunks(rowid, text) VALUES (?, ?);"
            )
            for chunk in chunks {
                guard chunk.embedding.count == dimensions else {
                    throw SQLiteVectorStoreError.dimensionMismatch(expected: dimensions, got: chunk.embedding.count)
                }
                try insertChunk.bind([
                    .text(path), .text(source),
                    .integer(Int64(chunk.startLine)), .integer(Int64(chunk.endLine)),
                    .text(fnv1aHash(chunk.text.utf8)), .text(model),
                    .text(chunk.text), .integer(Int64(now))
                ])
                _ = try insertChunk.step()
                insertChunk.reset()

                let id = database.lastInsertRowID
                try insertVector.bind([.integer(id), .blob(Self.packedFloat32(chunk.embedding)), .text(source)])
                _ = try insertVector.step()
                insertVector.reset()

                try insertText.bind([.integer(id), .text(chunk.text)])
                _ = try insertText.step()
                insertText.reset()
            }
            try database.execute("COMMIT;")
        } catch {
            try? database.execute("ROLLBACK;")
            throw error
        }
        return chunks.count
    }

    /// Indexes a file on disk, skipping it when its content hash is unchanged
    /// since the last index (the incremental fast path). `workspaceDir`, if
    /// given, is stripped from the stored `path` so citations stay relative.
    @discardableResult
    public func indexFile(
        at filePath: String,
        source: String = "memory",
        workspaceDir: String? = nil
    ) async throws -> IndexOutcome {
        let content: String
        do {
            content = try String(contentsOfFile: filePath, encoding: .utf8)
        } catch {
            return .missing
        }
        let hash = fnv1aHash(content.utf8)
        let storedPath = relativePath(filePath, to: workspaceDir)

        if try fileHash(path: storedPath, source: source) == hash {
            return .unchanged
        }

        let chunkCount = try await indexText(content, path: storedPath, source: source)
        let attributes = try? FileManager.default.attributesOfItem(atPath: filePath)
        let mtime = Int((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        try upsertFile(path: storedPath, source: source, hash: hash, mtime: mtime, size: content.utf8.count)
        return .indexed(chunks: chunkCount)
    }

    /// Indexes every file in `files` (incrementally), then prunes chunks for
    /// any previously-indexed file of this `source` that is no longer listed —
    /// the directory-sync flow openclaw runs over its memory folder.
    @discardableResult
    public func sync(
        files: [String],
        source: String = "memory",
        workspaceDir: String? = nil
    ) async throws -> SyncSummary {
        var summary = SyncSummary()
        var seen = Set<String>()
        for file in files {
            switch try await indexFile(at: file, source: source, workspaceDir: workspaceDir) {
                case .indexed:
                    summary.indexed += 1
                    seen.insert(relativePath(file, to: workspaceDir))
                case .unchanged:
                    summary.unchanged += 1
                    seen.insert(relativePath(file, to: workspaceDir))
                case .missing:
                    summary.missing += 1
            }
        }
        summary.removed = try prune(source: source, keep: seen)
        return summary
    }

    // MARK: - Search

    /// The `topN` chunks most similar to `text` by cosine distance, optionally
    /// restricted to the given `sources`. `score` is cosine similarity.
    public func search(text: String, topN: Int, sources: [String]? = nil) async throws -> [MemoryMatch] {
        guard topN > 0, dimensions != nil,
              let query = try await embeddingProvider.embedding(for: text, role: .query) else { return [] }
        return try hydrate(try vectorCandidates(query, limit: topN, sources: sources))
    }

    /// The `topN` chunks matching the FTS5 `query` (caller supplies valid FTS5
    /// syntax), ranked by bm25 normalized to `(0, 1]`, optionally restricted to
    /// `sources`.
    public func keywordSearch(_ query: String, topN: Int, sources: [String]? = nil) throws -> [MemoryMatch] {
        guard topN > 0, dimensions != nil else { return [] }
        return try hydrate(try keywordCandidates(matching: query, limit: topN, sources: sources))
    }

    /// Hybrid search: fuse semantic (vec0 cosine) and lexical (FTS5 bm25)
    /// retrieval. Both legs are normalized to `[0, 1]` and combined as
    /// `vectorWeight * cosine + textWeight * bm25`, unioned by chunk — a chunk
    /// found by only one leg scores 0 on the other. Each leg over-samples
    /// `topN * oversample` candidates. Degrades to lexical-only when no
    /// embedding is available, and to semantic-only when the query has no terms.
    public func hybridSearch(
        text: String,
        topN: Int,
        vectorWeight: Double = 0.7,
        textWeight: Double = 0.3,
        oversample: Int = 8,
        sources: [String]? = nil
    ) async throws -> [MemoryMatch] {
        guard topN > 0, dimensions != nil else { return [] }
        let limit = topN * max(1, oversample)

        var keyword: [(id: Int64, score: Double)] = []
        if let ftsQuery = Self.buildFTSQuery(text) {
            keyword = (try? keywordCandidates(matching: ftsQuery, limit: limit, sources: sources)) ?? []
        }
        var vector: [(id: Int64, score: Double)] = []
        if let query = try await embeddingProvider.embedding(for: text, role: .query) {
            vector = try vectorCandidates(query, limit: limit, sources: sources)
        }

        var fused: [Int64: (vector: Double, text: Double)] = [:]
        for entry in vector { fused[entry.id, default: (vector: 0, text: 0)].vector = entry.score }
        for entry in keyword { fused[entry.id, default: (vector: 0, text: 0)].text = entry.score }

        let ranked = fused
            .map { (id: $0.key, score: vectorWeight * $0.value.vector + textWeight * $0.value.text) }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
        return try hydrate(Array(ranked.prefix(topN)))
    }

    /// Multi-query search fused with Reciprocal Rank Fusion. Every `vector` query
    /// is embedded and run as vec0 cosine KNN; every `keyword` query is run as
    /// FTS5 bm25; all the resulting ranked lists are merged by
    /// `reciprocalRankFusion`. The first `vector` and first `keyword` query are
    /// treated as the user's "original" and weighted `originalWeight`; any further
    /// queries (e.g. lex/vec/hyde expansions) get `expansionWeight`.
    ///
    /// This is the seam query expansion plugs into: pass the raw query alone
    /// (`vector: [q], keyword: [q]`) for a plain RRF hybrid, or the raw query plus
    /// expansions for the full pipeline. Each leg over-samples `topN * oversample`
    /// candidates. Returns up to `topN` chunks scored by their fused RRF rank.
    public func fusedSearch(
        vector vectorQueries: [String],
        keyword keywordQueries: [String],
        topN: Int,
        originalWeight: Double = 2.0,
        expansionWeight: Double = 1.0,
        k: Int = 60,
        oversample: Int = 8,
        sources: [String]? = nil
    ) async throws -> [MemoryMatch] {
        guard topN > 0, dimensions != nil else { return [] }
        let limit = topN * max(1, oversample)

        var lists: [(items: [Int64], weight: Double)] = []
        for (index, text) in vectorQueries.enumerated() {
            guard let query = try await embeddingProvider.embedding(for: text, role: .query) else { continue }
            let ids = try vectorCandidates(query, limit: limit, sources: sources).map(\.id)
            lists.append((ids, index == 0 ? originalWeight : expansionWeight))
        }
        for (index, text) in keywordQueries.enumerated() {
            guard let ftsQuery = Self.buildFTSQuery(text) else { continue }
            let ids = ((try? keywordCandidates(matching: ftsQuery, limit: limit, sources: sources)) ?? [])
                .map(\.id)
            lists.append((ids, index == 0 ? originalWeight : expansionWeight))
        }
        guard !lists.isEmpty else { return [] }

        let fused = reciprocalRankFusion(lists, k: k).map { (id: $0.item, score: $0.score) }
        return try hydrate(Array(fused.prefix(topN)))
    }

    /// Expansion-driven search: rewrites `text` into typed sub-queries via
    /// `expander` (`.lex` → keyword, `.vec` / `.hyde` → vector), then fuses the
    /// original query together with every expansion through `fusedSearch` / RRF
    /// (the original is weighted above its expansions). A strong-signal gate skips
    /// the expansion entirely when a bm25 probe shows the literal query already has
    /// a clear winner. Degrades to the plain query if the expander throws. For
    /// custom fusion weights, route expansions through `fusedSearch` directly.
    public func expandedSearch(
        text: String,
        using expander: QueryExpander,
        intent: String? = nil,
        topN: Int,
        strongSignalGating: Bool = true,
        strongSignalMinScore: Double = 0.85,
        strongSignalMinGap: Double = 0.15,
        sources: [String]? = nil
    ) async throws -> [MemoryMatch] {
        // Strong-signal gate: a quick bm25 probe. When the top keyword hit is
        // clearly ahead of the runner-up the literal query already nails it, so
        // skip the (possibly expensive) expansion. An explicit `intent` always
        // expands — it may disambiguate a non-obvious match.
        if strongSignalGating, intent == nil, let ftsQuery = Self.buildFTSQuery(text) {
            let probe = (try? keywordCandidates(matching: ftsQuery, limit: 2, sources: sources)) ?? []
            let top = probe.first?.score ?? 0
            let second = probe.count > 1 ? probe[1].score : 0
            if top >= strongSignalMinScore, top - second >= strongSignalMinGap {
                return try await fusedSearch(vector: [text], keyword: [text], topN: topN, sources: sources)
            }
        }

        let expansions = (try? await expander.expand(text, intent: intent)) ?? []
        var vectorQueries = [text]    // index 0 is the user's original → highest RRF weight
        var keywordQueries = [text]
        for expansion in expansions {
            switch expansion.kind {
                case .lex: keywordQueries.append(expansion.text)
                case .vec, .hyde: vectorQueries.append(expansion.text)
            }
        }
        return try await fusedSearch(vector: vectorQueries, keyword: keywordQueries, topN: topN, sources: sources)
    }

    /// Reranks `candidates` (given in fused / RRF order) with `reranker`, blending
    /// each candidate's reranker score with its fusion rank — position-aware, so
    /// the reranker reorders the shortlist without overruling a strong retrieval
    /// signal. Blend: `rrfWeight · (1 / rank) + (1 − rrfWeight) · rerankScore`,
    /// where `rrfWeight` is 0.75 (rank 1–3) / 0.60 (4–10) / 0.40 (11+). Returns
    /// the candidates re-sorted, each carrying its blended score. Typically run
    /// over a `fusedSearch` / `expandedSearch` shortlist, then sliced to the final
    /// result count.
    public func rerank(
        query: String,
        candidates: [MemoryMatch],
        using reranker: Reranker,
        intent: String? = nil
    ) async throws -> [MemoryMatch] {
        guard !candidates.isEmpty else { return [] }
        let scores = try await reranker.scores(
            query: query, candidates: candidates.map(\.text), intent: intent)

        let blended = candidates.enumerated().map { index, candidate -> MemoryMatch in
            let rrfRank = index + 1                                   // 1-indexed fusion position
            let rrfWeight = rrfRank <= 3 ? 0.75 : (rrfRank <= 10 ? 0.60 : 0.40)
            let rerankScore = index < scores.count ? scores[index] : 0
            let blendedScore = rrfWeight * (1.0 / Double(rrfRank)) + (1 - rrfWeight) * rerankScore
            return MemoryMatch(
                path: candidate.path, source: candidate.source,
                startLine: candidate.startLine, endLine: candidate.endLine,
                text: candidate.text, score: blendedScore)
        }
        return blended.sorted { $0.score != $1.score ? $0.score > $1.score : $0.path < $1.path }
    }

    // MARK: - Retrieval legs

    /// `vec0` cosine KNN over the query vector, restricted to `sources` inside
    /// the KNN (via the `source` metadata column) so it returns up to `limit`
    /// hits from the wanted sources; score is cosine similarity.
    private func vectorCandidates(
        _ query: Vector,
        limit: Int,
        sources: [String]?
    ) throws -> [(id: Int64, score: Double)] {
        guard let filter = Self.sourceFilter(sources, column: "source") else { return [] }
        let knn = try database.evaluate(
            """
            SELECT chunk_id, distance FROM vec_chunks
            WHERE embedding MATCH ? AND k = \(limit)\(filter.clause)
            ORDER BY distance;
            """,
            [.blob(Self.packedFloat32(query))] + filter.values
        )
        return (knn.first?.rows ?? []).compactMap { row -> (id: Int64, score: Double)? in
            guard case let .integer(id) = row[0] else { return nil }
            return (id, 1 - Self.double(row[1]))
        }
    }

    /// FTS5 `MATCH` over `query`, restricted to `sources` before the `LIMIT`;
    /// score is bm25 relevance normalized to `(0, 1]`.
    private func keywordCandidates(
        matching query: String,
        limit: Int,
        sources: [String]?
    ) throws -> [(id: Int64, score: Double)] {
        guard let filter = Self.sourceFilter(sources, column: "chunks.source") else { return [] }
        let join = sources == nil ? "" : " JOIN chunks ON chunks.chunk_id = fts_chunks.rowid"
        let hits = try database.evaluate(
            """
            SELECT fts_chunks.rowid, fts_chunks.rank FROM fts_chunks\(join)
            WHERE fts_chunks MATCH ?\(filter.clause)
            ORDER BY fts_chunks.rank
            LIMIT \(limit);
            """,
            [.text(query)] + filter.values
        )
        return (hits.first?.rows ?? []).compactMap { row -> (id: Int64, score: Double)? in
            guard case let .integer(id) = row[0] else { return nil }
            return (id, Self.bm25Score(Self.double(row[1])))
        }
    }

    /// An ` AND <column> IN (?, …)` clause plus its bound values for `sources`;
    /// an empty clause for no filter, and `nil` when `sources` is empty (no
    /// chunk can match).
    private static func sourceFilter(
        _ sources: [String]?,
        column: String
    ) -> (clause: String, values: [SQLiteValue])? {
        guard let sources else { return ("", []) }
        guard !sources.isEmpty else { return nil }
        let placeholders = Array(repeating: "?", count: sources.count).joined(separator: ", ")
        return (" AND \(column) IN (\(placeholders))", sources.map { .text($0) })
    }

    // MARK: - Hydration

    /// Fetches provenance + text for the matched chunk ids and re-assembles
    /// them in the engine's order.
    private func hydrate(_ ordered: [(id: Int64, score: Double)]) throws -> [MemoryMatch] {
        guard !ordered.isEmpty else { return [] }
        let idList = ordered.map { String($0.id) }.joined(separator: ",")
        let rows = try database.evaluate(
            "SELECT chunk_id, path, source, start_line, end_line, text FROM chunks WHERE chunk_id IN (\(idList));"
        ).first?.rows ?? []

        var meta: [Int64: MemoryMatch] = [:]
        for row in rows {
            guard case let .integer(id) = row[0] else { continue }
            meta[id] = MemoryMatch(
                path: Self.string(row[1]), source: Self.string(row[2]),
                startLine: Self.integer(row[3]), endLine: Self.integer(row[4]),
                text: Self.string(row[5]), score: 0
            )
        }
        return ordered.compactMap { entry in
            guard let base = meta[entry.id] else { return nil }
            return MemoryMatch(
                path: base.path, source: base.source,
                startLine: base.startLine, endLine: base.endLine,
                text: base.text, score: entry.score
            )
        }
    }

    // MARK: - File bookkeeping

    private func fileHash(path: String, source: String) throws -> String? {
        let rows = try database.evaluate(
            "SELECT hash FROM files WHERE path = ? AND source = ?;",
            [.text(path), .text(source)]
        ).first?.rows ?? []
        guard let row = rows.first, case let .text(hash) = row[0] else { return nil }
        return hash
    }

    private func upsertFile(path: String, source: String, hash: String, mtime: Int, size: Int) throws {
        try database.execute(
            """
            INSERT INTO files(path, source, hash, mtime, size) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(path, source) DO UPDATE SET
                hash = excluded.hash, mtime = excluded.mtime, size = excluded.size;
            """,
            [.text(path), .text(source), .text(hash), .integer(Int64(mtime)), .integer(Int64(size))]
        )
    }

    /// Removes a chunk and its vector + FTS rows for one (`path`, `source`).
    private func deleteChunks(path: String, source: String) throws {
        let rows = try database.evaluate(
            "SELECT chunk_id FROM chunks WHERE path = ? AND source = ?;",
            [.text(path), .text(source)]
        ).first?.rows ?? []
        let ids = rows.compactMap { row -> Int64? in
            if case let .integer(id) = row[0] { return id }
            return nil
        }
        guard !ids.isEmpty else { return }
        let idList = ids.map(String.init).joined(separator: ",")
        try database.execute("DELETE FROM vec_chunks WHERE chunk_id IN (\(idList));")
        try database.execute("DELETE FROM fts_chunks WHERE rowid IN (\(idList));")
        try database.execute("DELETE FROM chunks WHERE path = ? AND source = ?;", [.text(path), .text(source)])
    }

    /// Drops every file of `source` whose path isn't in `keep`, returning the count.
    private func prune(source: String, keep: Set<String>) throws -> Int {
        let rows = try database.evaluate(
            "SELECT path FROM files WHERE source = ?;", [.text(source)]
        ).first?.rows ?? []
        let paths = rows.compactMap { row -> String? in
            if case let .text(path) = row[0] { return path }
            return nil
        }
        var removed = 0
        for path in paths where !keep.contains(path) {
            try deleteChunks(path: path, source: source)
            try database.execute("DELETE FROM files WHERE path = ? AND source = ?;", [.text(path), .text(source)])
            removed += 1
        }
        return removed
    }

    // MARK: - Schema

    /// Dimension-independent tables — created eagerly so file bookkeeping works
    /// before any vector exists. (`vec_chunks` is created lazily; see below.)
    private func ensureBaseSchema() throws {
        try database.execute(
            """
            CREATE TABLE IF NOT EXISTS files(
                path TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT 'memory',
                hash TEXT NOT NULL,
                mtime INTEGER NOT NULL,
                size INTEGER NOT NULL,
                PRIMARY KEY (path, source)
            );
            CREATE TABLE IF NOT EXISTS chunks(
                chunk_id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT 'memory',
                start_line INTEGER NOT NULL,
                end_line INTEGER NOT NULL,
                hash TEXT NOT NULL,
                model TEXT NOT NULL,
                text TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_chunks_path ON chunks(path);
            CREATE INDEX IF NOT EXISTS idx_chunks_source ON chunks(source);
            CREATE TABLE IF NOT EXISTS vec_config(dimensions INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS embed_config(fingerprint TEXT NOT NULL);
            CREATE VIRTUAL TABLE IF NOT EXISTS fts_chunks USING fts5(text);
            """
        )
    }

    /// Creates the `vec0` index once the first embedding reveals the dimension
    /// (which `vec0` bakes into the column type), and pins it for reopen.
    private func ensureVectorSchema(dimensions dim: Int) throws {
        if let existing = dimensions {
            guard existing == dim else {
                throw SQLiteVectorStoreError.dimensionMismatch(expected: existing, got: dim)
            }
            return
        }
        try database.execute("INSERT INTO vec_config(dimensions) VALUES(\(dim));")
        try database.execute(Self.createVectorTable(dimensions: dim))
        dimensions = dim
    }

    /// `vec0` DDL. `source` is a metadata column, so source filters run inside
    /// the KNN rather than after it (sqlite-vec ≥ 0.1.6).
    private static func createVectorTable(dimensions dim: Int) -> String {
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS vec_chunks USING vec0(
            chunk_id INTEGER PRIMARY KEY,
            embedding float[\(dim)] distance_metric=cosine,
            source text
        );
        """
    }

    /// Rebuilds a `vec_chunks` created before the `source` metadata column
    /// existed, copying every stored vector (no re-embedding) and taking each
    /// chunk's source from `chunks`.
    private func migrateVectorSchemaIfNeeded() throws {
        guard let dim = dimensions,
              let row = try database.evaluate(
                  "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'vec_chunks';"
              ).first?.rows.first,
              case let .text(sql) = row[0],
              !sql.contains("source text") else { return }

        try database.execute("BEGIN;")
        do {
            try database.execute(
                """
                CREATE TEMP TABLE vec_migration AS
                    SELECT vec_chunks.chunk_id AS chunk_id, vec_chunks.embedding AS embedding,
                           chunks.source AS source
                    FROM vec_chunks JOIN chunks ON chunks.chunk_id = vec_chunks.chunk_id;
                DROP TABLE vec_chunks;
                """
            )
            try database.execute(Self.createVectorTable(dimensions: dim))
            try database.execute(
                """
                INSERT INTO vec_chunks(chunk_id, embedding, source)
                    SELECT chunk_id, embedding, source FROM temp.vec_migration;
                DROP TABLE temp.vec_migration;
                """
            )
            try database.execute("COMMIT;")
        } catch {
            try? database.execute("ROLLBACK;")
            throw error
        }
    }

    private static func readConfiguredDimensions(_ database: SQLiteDatabase) throws -> Int? {
        guard let row = try database.evaluate("SELECT dimensions FROM vec_config LIMIT 1;").first?.rows.first,
              case let .integer(dim) = row[0] else { return nil }
        return Int(dim)
    }

    // MARK: - Embedding fingerprint

    /// Outcome of comparing the stored embedding fingerprint against the
    /// current provider configuration on open.
    enum FingerprintCheck: Equatable {
        case accept    // matches — the stored geometry is current
        case stamp     // adopt the current configuration (empty store, or legacy-safe)
        case mismatch  // geometry drift — the index must be rebuilt
    }

    /// Captures everything that shapes stored vector geometry beyond the
    /// dimension: the model id plus the rendered role prompts, so a change to
    /// ``EmbeddingTaskPrefix`` invalidates affected indexes — drift the
    /// dimension guard cannot see (same model, same width, different prompt).
    /// Chunking parameters are deliberately excluded: they change granularity,
    /// not geometry. Mirrors qmd's embedding fingerprint.
    static func embeddingFingerprint(model: String) -> String {
        let probe = "__svs_fingerprint_probe__"
        let prefix = EmbeddingTaskPrefix.forModel(model)
        return fnv1aHash([
            "model:\(model)",
            "query:\(prefix?.apply(to: probe, role: .query) ?? probe)",
            "document:\(prefix?.apply(to: probe, role: .document) ?? probe)"
        ].joined(separator: "\n").utf8)
    }

    /// Pure decision for ``checkEmbeddingFingerprint()``. A recorded mismatch
    /// next to indexed chunks means rebuild — and so does an absent record
    /// (an index from before fingerprinting) when today's prefix table would
    /// embed differently than the bare legacy form. A legacy index for a
    /// symmetric model embeds identically then and now, so it is adopted, and
    /// an empty store always adopts the current configuration.
    static func fingerprintCheck(
        stored: String?,
        current: String,
        hasChunks: Bool,
        prefixed: Bool
    ) -> FingerprintCheck {
        if stored == current { return .accept }
        if hasChunks {
            return (stored != nil || prefixed) ? .mismatch : .stamp
        }
        return .stamp
    }

    private func checkEmbeddingFingerprint() throws {
        let model = embeddingProvider.embeddingModelIdentifier
        let current = Self.embeddingFingerprint(model: model)
        let stored = try storedFingerprint()
        switch Self.fingerprintCheck(
            stored: stored,
            current: current,
            hasChunks: (try count()) > 0,
            prefixed: EmbeddingTaskPrefix.forModel(model) != nil
        ) {
            case .accept:
                break
            case .stamp:
                try database.execute("DELETE FROM embed_config;")
                try database.execute("INSERT INTO embed_config(fingerprint) VALUES (?);", [.text(current)])
            case .mismatch:
                throw SQLiteVectorStoreError.embeddingConfigurationChanged(stored: stored, current: current)
        }
    }

    private func storedFingerprint() throws -> String? {
        guard let row = try database.evaluate("SELECT fingerprint FROM embed_config LIMIT 1;").first?.rows.first,
              case let .text(value) = row[0] else { return nil }
        return value
    }

    // MARK: - Encoding helpers

    /// A `[Double]` embedding packed as little-endian float32 bytes — the
    /// compact blob form sqlite-vec accepts for `vec0` inserts and `MATCH`
    /// operands (≈6 KB for a 1536-d vector vs ≈20 KB as a JSON literal).
    private static func packedFloat32(_ vector: Vector) -> Data {
        var data = Data(capacity: vector.count * 4)
        for value in vector {
            var littleEndian = Float(value).bitPattern.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Converts FTS5's bm25 `rank` (negative; more negative = more relevant)
    /// to a `(0, 1]` relevance score, so the lexical leg can be fused with
    /// cosine on a common scale. Mirrors openclaw's `bm25RankToScore`.
    private static func bm25Score(_ rank: Double) -> Double {
        guard rank.isFinite else { return 1 / (1 + 999) }
        if rank < 0 {
            let relevance = -rank
            return relevance / (1 + relevance)
        }
        return 1 / (1 + rank)
    }

    /// Tokenizes a natural-language query into a safe FTS5 OR-query
    /// (`"foo" OR "bar"`). Returns `nil` when no usable terms remain.
    private static func buildFTSQuery(_ raw: String) -> String? {
        let tokens = raw
            .split { !($0.isLetter || $0.isNumber || $0 == "_") }
            .map(String.init)
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"" }.joined(separator: " OR ")
    }

    private static func double(_ value: SQLiteValue) -> Double {
        switch value {
            case let .real(number): return number
            case let .integer(number): return Double(number)
            default: return .nan
        }
    }

    static func integer(_ value: SQLiteValue) -> Int {
        if case let .integer(number) = value { return Int(number) }
        return 0
    }

    static func string(_ value: SQLiteValue) -> String {
        if case let .text(text) = value { return text }
        return ""
    }
}

/// The store-agnostic core — `indexText` / `indexFile` / `sync` / `search` /
/// `count` already match the protocol; keyword, hybrid, fused, and expanded
/// search remain SQLite-store extras.
extension SQLiteVectorStore: SemanticStore {}

#endif
