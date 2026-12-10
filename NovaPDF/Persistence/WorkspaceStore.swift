import Darwin
import CryptoKit
import Foundation
import SQLite3

/// The digest is of the immutable PDF generation, not its path/mtime or a UI session ID.
struct DocumentFingerprint: Hashable, Sendable {
    let hash: String

    static func file(_ url: URL) throws -> Self {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        // A fixed buffer avoids allocating Data for every read. Read rather
        // than mmap so a truncated file throws instead of faulting the process.
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1024 * 1024, alignment: 64)
        defer { buffer.deallocate() }
        var digest = SHA256()
        while true {
            try Task.checkCancellation()
            let length = Darwin.read(input.fileDescriptor, buffer.baseAddress, buffer.count)
            if length == 0 { break }
            if length < 0 {
                let code = errno
                if code == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.baseAddress, count: length))
        }
        return Self(hash: hex(digest.finalize()))
    }

    static func checksum(_ bytes: Data) -> String { hex(SHA256.hash(data: bytes)) }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

struct WorkspaceChunk: Codable, Equatable, Sendable {
    let index: Int
    let kind: String
    let bounds: CGRect?
    let text: String
    let terms: [String: Int]
    let vector: [Float]?
    let language: String
}

struct WorkspaceChatTurn: Codable, Equatable, Sendable {
    let user: Bool
    let text: String
}

struct WorkspaceChat: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let turns: [WorkspaceChatTurn]
    let updated: Date
}

struct WorkspaceStoreError: LocalizedError {
    let operation: String
    let code: Int32
    var errorDescription: String? { "本地知识库操作失败（\(operation)，SQLite \(code)）。" }
}

/// Pointer access is confined to the WorkspaceStore actor; only the owner closes it.
private final class WorkspaceConnection {
    let handle: OpaquePointer

    init(path: String) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw WorkspaceStoreError(operation: "open", code: result)
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit { sqlite3_close_v2(handle) }
}

actor WorkspaceStore {
    // Hosted XCTest runs must never read or clear a user's application cache.
    static let shared: WorkspaceStore = {
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        return testing ? WorkspaceStore(url: nil) : WorkspaceStore()
    }()
    private let url: URL?
    private var connection: WorkspaceConnection?
    private var blocked = Set<DocumentFingerprint>()
    private var quarantined = Set<DocumentFingerprint>()
    private var epoch = UUID()
    private(set) var committedPageTransactions = 0

    init(url: URL? = URL.applicationSupportDirectory
        .appendingPathComponent("NovaPDF", isDirectory: true).appendingPathComponent("WorkspaceStore.sqlite")) {
        self.url = url
    }

    func generation() -> UUID { epoch }

    private func open() throws -> OpaquePointer {
        if let connection { return connection.handle }
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let db = try WorkspaceConnection(path: url?.path ?? ":memory:")
        if let url { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA foreign_keys=ON;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS documents(
              doc_hash TEXT PRIMARY KEY, file_name TEXT NOT NULL, page_count INTEGER NOT NULL, updated_at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS page_cache(
              doc_hash TEXT NOT NULL REFERENCES documents(doc_hash) ON DELETE CASCADE, page_number INTEGER NOT NULL,
              page_revision INTEGER NOT NULL, text_hash TEXT NOT NULL, PRIMARY KEY(doc_hash,page_number));
            CREATE TABLE IF NOT EXISTS page_chunks(
              doc_hash TEXT NOT NULL, page_number INTEGER NOT NULL, page_revision INTEGER NOT NULL, chunk_index INTEGER NOT NULL,
              block_kind TEXT NOT NULL, bounds_json TEXT, text TEXT NOT NULL, terms_json TEXT NOT NULL, vector_blob BLOB,
              language TEXT NOT NULL, PRIMARY KEY(doc_hash,page_number,chunk_index),
              FOREIGN KEY(doc_hash,page_number) REFERENCES page_cache(doc_hash,page_number) ON DELETE CASCADE);
            CREATE TABLE IF NOT EXISTS chat_threads(
              thread_id TEXT PRIMARY KEY, doc_hash TEXT NOT NULL REFERENCES documents(doc_hash) ON DELETE CASCADE,
              title TEXT NOT NULL, messages_json TEXT NOT NULL, updated_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS chat_by_document ON chat_threads(doc_hash,updated_at);
            """, in: db.handle)
        let parserVersion = try withStatement("PRAGMA user_version", db.handle) { statement in
            try row(statement) ? sqlite3_column_int(statement, 0) : 0
        }
        if parserVersion != 2 {
            // M1 stored flat text. M2 invalidates parsed pages, never chat history.
            try exec("BEGIN IMMEDIATE; DELETE FROM page_cache; PRAGMA user_version=2; COMMIT; PRAGMA wal_checkpoint(TRUNCATE);", in: db.handle)
        }
        connection = db
        return db.handle
    }

    func register(_ fingerprint: DocumentFingerprint, name: String, pageCount: Int, generation: UUID) throws {
        guard generation == epoch, !blocked.contains(fingerprint) else { return }
        let db = try open()
        try withStatement("""
            INSERT INTO documents VALUES(?,?,?,?) ON CONFLICT(doc_hash)
            DO UPDATE SET file_name=excluded.file_name,page_count=excluded.page_count,updated_at=excluded.updated_at
            """, db) { stmt in
            try bind(fingerprint.hash, 1, stmt); try bind(name, 2, stmt)
            try check(sqlite3_bind_int64(stmt, 3, Int64(pageCount)), "bind pages")
            try check(sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970), "bind date")
            try done(stmt)
        }
    }

    func storePage(_ chunks: [WorkspaceChunk], document: DocumentFingerprint, page: Int, revision: Int,
                   generation: UUID) throws {
        try storePages([(page, revision, chunks)], document: document, generation: generation)
    }

    func storePages(_ batch: [(page: Int, revision: Int, chunks: [WorkspaceChunk])],
                    document: DocumentFingerprint, generation: UUID) throws {
        guard !batch.isEmpty, generation == epoch, !blocked.contains(document) else { return }
        try Task.checkCancellation()
        let db = try open()
        try exec("BEGIN IMMEDIATE", in: db)
        do {
            try writePages(batch, document: document, in: db)
            try Task.checkCancellation()
            try exec("COMMIT", in: db)
            committedPageTransactions += 1
        } catch {
            try? exec("ROLLBACK", in: db)
            throw error
        }
    }

    private func writePages(_ batch: [(page: Int, revision: Int, chunks: [WorkspaceChunk])],
                            document: DocumentFingerprint, in db: OpaquePointer) throws {
        let encoder = Self.encoder()
        let delete = try prepareStatement("DELETE FROM page_cache WHERE doc_hash=? AND page_number=?", db)
        defer { sqlite3_finalize(delete) }
        let pageInsert = try prepareStatement("INSERT INTO page_cache VALUES(?,?,?,?)", db)
        defer { sqlite3_finalize(pageInsert) }
        let chunkInsert = try prepareStatement("INSERT INTO page_chunks VALUES(?,?,?,?,?,?,?,?,?,?)", db)
        defer { sqlite3_finalize(chunkInsert) }
        for (page, revision, chunks) in batch {
            try Task.checkCancellation()
            let hash = DocumentFingerprint.checksum(try encoder.encode(chunks))
            try pageKey(document, page, statement: delete)
            try stepAndReset(delete)
            try pageKey(document, page, statement: pageInsert)
            try check(sqlite3_bind_int64(pageInsert, 3, Int64(revision)), "bind revision")
            try bind(hash, 4, pageInsert)
            try stepAndReset(pageInsert)
            for chunk in chunks {
                try Task.checkCancellation()
                try pageKey(document, page, statement: chunkInsert)
                try check(sqlite3_bind_int64(chunkInsert, 3, Int64(revision)), "bind revision")
                try check(sqlite3_bind_int64(chunkInsert, 4, Int64(chunk.index)), "bind index")
                try bind(chunk.kind, 5, chunkInsert)
                let bounds = try chunk.bounds.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
                try bind(bounds, 6, chunkInsert); try bind(chunk.text, 7, chunkInsert)
                let terms = String(decoding: try encoder.encode(chunk.terms), as: UTF8.self)
                try bind(terms, 8, chunkInsert)
                try bindBlob(chunk.vector.map(Self.encodeVector), 9, chunkInsert)
                try bind(chunk.language, 10, chunkInsert)
                try stepAndReset(chunkInsert)
            }
        }
    }

    /// The immutable source digest authenticates which PDF page this revision belongs to.
    /// The row checksum detects incomplete or corrupt cached chunks, including vectors.
    func page(_ number: Int, document: DocumentFingerprint, revision: Int) throws -> [WorkspaceChunk]? {
        guard !blocked.contains(document) else { return nil }
        let db = try open()
        let expected = try withStatement("SELECT text_hash FROM page_cache WHERE doc_hash=? AND page_number=? AND page_revision=?", db) {
            try pageKey(document, number, statement: $0)
            try check(sqlite3_bind_int64($0, 3, Int64(revision)), "bind revision")
            return try row($0) ? string($0, 0) : nil
        }
        guard let expected else { return nil }
        let chunks = try withStatement("""
            SELECT chunk_index, block_kind, bounds_json, text, terms_json, vector_blob, language
            FROM page_chunks WHERE doc_hash=? AND page_number=? AND page_revision=? ORDER BY chunk_index
            """, db) { stmt in
            try pageKey(document, number, statement: stmt)
            try check(sqlite3_bind_int64(stmt, 3, Int64(revision)), "bind revision")
            var values = [WorkspaceChunk]()
            while try row(stmt) {
                guard let kind = string(stmt, 1), let text = string(stmt, 3),
                      let json = string(stmt, 4), let language = string(stmt, 6) else { break }
                let bounds = try string(stmt, 2).map { try JSONDecoder().decode(CGRect.self, from: Data($0.utf8)) }
                let terms = try JSONDecoder().decode([String: Int].self, from: Data(json.utf8))
                let vector = sqlite3_column_blob(stmt, 5).map {
                    Self.decodeVector(Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 5))))
                }
                values.append(.init(index: Int(sqlite3_column_int64(stmt, 0)), kind: kind,
                    bounds: bounds, text: text, terms: terms, vector: vector, language: language))
            }
            return values
        }
        return try Self.checksum(chunks) == expected ? chunks : nil
    }

    func chats(document: DocumentFingerprint) throws -> [WorkspaceChat] {
        guard !blocked.contains(document) else { return [] }
        return try withStatement("SELECT thread_id,title,messages_json,updated_at FROM chat_threads WHERE doc_hash=? ORDER BY updated_at DESC", open()) {
            try bind(document.hash, 1, $0)
            var chats = [WorkspaceChat]()
            while try row($0) {
                guard let rawID = string($0, 0), let id = UUID(uuidString: rawID), let title = string($0, 1),
                      let json = string($0, 2), let turns = try? JSONDecoder().decode([WorkspaceChatTurn].self, from: Data(json.utf8)) else { continue }
                chats.append(.init(id: id, title: title, turns: turns, updated: Date(timeIntervalSince1970: sqlite3_column_double($0, 3))))
            }
            return chats
        }
    }

    func storeChat(_ chat: WorkspaceChat, document: DocumentFingerprint, generation: UUID) throws {
        try Task.checkCancellation()
        guard generation == epoch, !blocked.contains(document) else { return }
        let json = String(decoding: try JSONEncoder().encode(chat.turns), as: UTF8.self)
        try withStatement("""
            INSERT INTO chat_threads VALUES(?,?,?,?,?) ON CONFLICT(thread_id)
            DO UPDATE SET doc_hash=excluded.doc_hash,title=excluded.title,messages_json=excluded.messages_json,updated_at=excluded.updated_at
            """, open()) {
                try bind(chat.id.uuidString, 1, $0); try bind(document.hash, 2, $0)
                try bind(chat.title, 3, $0); try bind(json, 4, $0)
                try check(sqlite3_bind_double($0, 5, chat.updated.timeIntervalSince1970), "bind date")
                try done($0)
            }
    }

    func removeChat(_ id: UUID, document: DocumentFingerprint) throws {
        try withStatement("DELETE FROM chat_threads WHERE doc_hash=? AND thread_id=?", open()) {
            try bind(document.hash, 1, $0); try bind(id.uuidString, 2, $0); try done($0)
        }
    }

    /// Suppress in-flight writers before removing the old generation's cached text and chats.
    func quarantine(_ document: DocumentFingerprint) throws {
        // Separate the completed purge from the write block so a failed
        // delete/checkpoint isn't mistaken for a successful quarantine.
        guard !quarantined.contains(document) else { return }
        blocked.insert(document)
        let db = try open()
        try withStatement("DELETE FROM documents WHERE doc_hash=?", db) {
            try bind(document.hash, 1, $0); try done($0)
        }
        try check(sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil), "quarantine checkpoint")
        quarantined.insert(document)
    }

    func clearAllCache() throws {
        epoch = UUID()
        let db = try open()
        try exec("DELETE FROM documents; VACUUM; PRAGMA wal_checkpoint(TRUNCATE);", in: db)
    }

    func sizeBytes() -> Int64 {
        guard let url else { return 0 }
        return [url.path, url.path + "-wal", url.path + "-shm"].reduce(0) { total, path in
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            return total + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    private func pageKey(_ document: DocumentFingerprint, _ page: Int, statement: OpaquePointer) throws {
        try bind(document.hash, 1, statement)
        try check(sqlite3_bind_int64(statement, 2, Int64(page)), "bind page")
    }

    private func withStatement<T>(_ sql: String, _ db: OpaquePointer, _ body: (OpaquePointer) throws -> T) throws -> T {
        let stmt = try prepareStatement(sql, db)
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func prepareStatement(_ sql: String, _ db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard code == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw WorkspaceStoreError(operation: "prepare", code: code)
        }
        return stmt
    }

    private func bind(_ value: String?, _ index: Int32, _ stmt: OpaquePointer) throws {
        guard let value else { return try check(sqlite3_bind_null(stmt, index), "bind null") }
        let status = value.withCString { ptr in
            sqlite3_bind_text(stmt, index, ptr, Int32(value.utf8.count), transient)
        }
        try check(status, "bind text")
    }

    private func bindBlob(_ value: Data?, _ index: Int32, _ stmt: OpaquePointer) throws {
        guard let value, !value.isEmpty else { return try check(sqlite3_bind_null(stmt, index), "bind null blob") }
        let status = value.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stmt, index, ptr.baseAddress, Int32(ptr.count), transient)
        }
        try check(status, "bind blob")
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func string(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard let data = sqlite3_column_text(stmt, col) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: data, count: Int(sqlite3_column_bytes(stmt, col))), as: UTF8.self)
    }

    private func row(_ stmt: OpaquePointer) throws -> Bool {
        let code = sqlite3_step(stmt)
        if code == SQLITE_ROW { return true }
        guard code == SQLITE_DONE else { throw WorkspaceStoreError(operation: "query", code: code) }
        return false
    }

    private func done(_ stmt: OpaquePointer) throws {
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw WorkspaceStoreError(operation: "write", code: code) }
    }

    private func stepAndReset(_ stmt: OpaquePointer) throws {
        try done(stmt)
        try check(sqlite3_reset(stmt), "reset page statement")
        try check(sqlite3_clear_bindings(stmt), "clear page statement")
    }

    private func check(_ code: Int32, _ operation: String) throws {
        guard code == SQLITE_OK else { throw WorkspaceStoreError(operation: operation, code: code) }
    }

    private func exec(_ sql: String, in db: OpaquePointer) throws { try check(sqlite3_exec(db, sql, nil, nil, nil), "execute") }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func checksum(_ chunks: [WorkspaceChunk]) throws -> String {
        DocumentFingerprint.checksum(try encoder().encode(chunks))
    }

    private static func encodeVector(_ vector: [Float]) -> Data {
        var bits = vector.map { $0.bitPattern.littleEndian }
        return bits.withUnsafeMutableBytes { Data($0) }
    }

    private static func decodeVector(_ data: Data) -> [Float] {
        data.withUnsafeBytes { bytes in
            (0..<(bytes.count / 4)).map {
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
            }
        }
    }
}
