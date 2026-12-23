//
//  SQLiteDatabaseTests.swift
//  WhispererIOSTests
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite("SQLiteDatabase")
struct SQLiteDatabaseTests {

    @Test func migratesFromEmpty() throws {
        let box = try PersistenceSandbox()
        let db = try SQLiteDatabase(url: box.databaseURL)
        #expect(db.userVersion == 0)
        try db.migrate(LibrarySchema.migrations)
        #expect(db.userVersion == LibrarySchema.migrations.map(\.version).max())

        let tables = Set(try db.query("SELECT name FROM sqlite_master WHERE type IN ('table')") { $0.string(0) })
        for t in ["recording", "transcript_revision", "segment", "bookmark", "speaker_label", "artifact",
                  "rewrite", "job", "model_install", "tombstone", "search_index"] {
            #expect(tables.contains(t), "missing table \(t)")
        }
        let indexes = Set(try db.query("SELECT name FROM sqlite_master WHERE type = 'index'") { $0.string(0) })
        #expect(indexes.contains("recording_created_at"))
        #expect(indexes.contains("segment_revision_start"))

        #expect(try db.queryFirst("PRAGMA journal_mode") { $0.string(0) } == "wal")
        #expect(try db.scalarInt("PRAGMA foreign_keys") == 1)

        // Re-running is a no-op.
        try db.migrate(LibrarySchema.migrations)
        #expect(db.userVersion == 1)
    }

    @Test func reopeningKeepsData() throws {
        let box = try PersistenceSandbox()
        do {
            let db = try SQLiteDatabase(url: box.databaseURL)
            try db.migrate(LibrarySchema.migrations)
            try db.execute("INSERT INTO model_install (id, version, checksum, size_bytes, runtime, license, state) VALUES (?,?,?,?,?,?,?)",
                           ["m", "1", "c", 10, "r", "MIT", "installed"])
            db.close()
        }
        let db = try SQLiteDatabase(url: box.databaseURL)
        try db.migrate(LibrarySchema.migrations)
        #expect(try db.scalarInt("SELECT count(*) FROM model_install") == 1)
    }

    @Test func writeRollsBackOnThrow() throws {
        struct Boom: Error {}
        let box = try PersistenceSandbox()
        let db = try SQLiteDatabase(url: box.databaseURL)
        try db.executeScript("CREATE TABLE t (v INTEGER)")

        #expect(throws: Boom.self) {
            try db.write {
                try db.execute("INSERT INTO t (v) VALUES (1)")
                throw Boom()
            }
        }
        #expect(try db.scalarInt("SELECT count(*) FROM t") == 0)
        #expect(!db.isInTransaction)

        // Nested failure rolls back only the inner part.
        try db.write {
            try db.execute("INSERT INTO t (v) VALUES (1)")
            _ = try? db.write {
                try db.execute("INSERT INTO t (v) VALUES (2)")
                throw Boom()
            }
        }
        #expect(try db.query("SELECT v FROM t") { $0.int(0) } == [1])
    }

    @Test func typedBindsRoundTrip() throws {
        let box = try PersistenceSandbox()
        let db = try SQLiteDatabase(url: box.databaseURL)
        try db.executeScript("CREATE TABLE t (i INTEGER, d REAL, s TEXT, b BLOB, n TEXT)")
        let date = Date()
        let blob = Data([0, 1, 2, 255])
        try db.execute("INSERT INTO t VALUES (?,?,?,?,?)", [Int64.max, date, "שָׁלוֹם ёлка", blob, String?.none])
        let row = try #require(try db.queryFirst("SELECT i, d, s, b, n FROM t") { r in
            (r.int64(0), r.date(1), r.string(2), r.data(3), r.optionalString(4))
        })
        #expect(row.0 == Int64.max)
        #expect(row.1 == date)
        #expect(row.2 == "שָׁלוֹם ёлка")
        #expect(row.3 == blob)
        #expect(row.4 == nil)
    }

    @Test func wrongArgumentCountThrows() throws {
        let box = try PersistenceSandbox()
        let db = try SQLiteDatabase(url: box.databaseURL)
        try db.executeScript("CREATE TABLE t (v INTEGER)")
        #expect(throws: SQLiteError.self) { try db.execute("INSERT INTO t (v) VALUES (?)", []) }
        // The cached statement still works afterwards.
        try db.execute("INSERT INTO t (v) VALUES (?)", [3])
        #expect(try db.scalarInt("SELECT v FROM t") == 3)
    }
}

@Suite("SQLiteDatabase commit failure")
struct SQLiteDatabaseCommitFailureTests {
    struct CommitFailed: Error {}

    @Test func failingCommitDoesNotBreakLaterWrites() throws {
        let box = try PersistenceSandbox()
        let db = try SQLiteDatabase(url: box.databaseURL)
        try db.executeScript("CREATE TABLE t (v INTEGER)")

        db.testBeforeCommit = { throw CommitFailed() }
        #expect(throws: CommitFailed.self) {
            try db.write { try db.execute("INSERT INTO t (v) VALUES (1)") }
        }
        #expect(!db.isInTransaction)
        db.testBeforeCommit = nil

        // Plain and nested writes still work (depth was not left at -1, no "SAVEPOINT sp-1").
        try db.write { try db.execute("INSERT INTO t (v) VALUES (2)") }
        try db.write {
            try db.write { try db.execute("INSERT INTO t (v) VALUES (3)") }
        }
        #expect(try db.query("SELECT v FROM t ORDER BY v") { $0.int(0) } == [2, 3])
    }

    @Test func failingReleaseOfANestedWriteRollsBackOnlyThatPart() throws {
        let box = try PersistenceSandbox()
        let db = try SQLiteDatabase(url: box.databaseURL)
        try db.executeScript("CREATE TABLE t (v INTEGER)")
        try db.write {
            try db.execute("INSERT INTO t (v) VALUES (1)")
            db.testBeforeCommit = { throw CommitFailed() }
            _ = try? db.write { try db.execute("INSERT INTO t (v) VALUES (2)") }
            db.testBeforeCommit = nil
        }
        try db.write { try db.execute("INSERT INTO t (v) VALUES (3)") }
        #expect(try db.query("SELECT v FROM t ORDER BY v") { $0.int(0) } == [1, 3])
    }
}
