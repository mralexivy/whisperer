//
//  SQLiteDatabase.swift
//  WhispererIOS
//
//  A small, safe wrapper over the system SQLite3 C API: one connection, WAL,
//  foreign keys on, cached prepared statements, typed binds/columns, transactions
//  that roll back on throw, and `user_version` migrations.
//
//  Thread safety: every call takes a recursive lock, so the wrapper is safe from
//  any thread and a `write { }` body may call back into the same database. The
//  owning store is an actor anyway; the lock keeps the wrapper honest on its own.
//

import Foundation
import SQLite3

nonisolated enum SQLiteError: Error, CustomStringConvertible, Equatable {
    case open(code: Int32, message: String)
    case prepare(code: Int32, message: String)
    case step(code: Int32, message: String)
    case bind(code: Int32, message: String)
    case migration(version: Int, message: String)

    var description: String {
        switch self {
        case .open(let c, let m): "open failed (\(c)): \(m)"
        case .prepare(let c, let m): "prepare failed (\(c)): \(m)"
        case .step(let c, let m): "step failed (\(c)): \(m)"
        case .bind(let c, let m): "bind failed (\(c)): \(m)"
        case .migration(let v, let m): "migration \(v) failed: \(m)"
        }
    }

    /// True for UNIQUE / PRIMARY KEY / FOREIGN KEY violations.
    var isConstraint: Bool {
        switch self {
        case .step(let c, _): (c & 0xFF) == SQLITE_CONSTRAINT
        default: false
        }
    }
}

/// A bindable / readable SQLite value.
nonisolated enum SQLValue: Sendable, Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

/// Swift values that bind directly into statements.
nonisolated protocol SQLBindable {
    var sqlValue: SQLValue { get }
}

nonisolated extension Int: SQLBindable { var sqlValue: SQLValue { .int(Int64(self)) } }
nonisolated extension Int64: SQLBindable { var sqlValue: SQLValue { .int(self) } }
nonisolated extension Double: SQLBindable { var sqlValue: SQLValue { .double(self) } }
nonisolated extension Float: SQLBindable { var sqlValue: SQLValue { .double(Double(self)) } }
nonisolated extension Bool: SQLBindable { var sqlValue: SQLValue { .int(self ? 1 : 0) } }
nonisolated extension String: SQLBindable { var sqlValue: SQLValue { .text(self) } }
nonisolated extension Data: SQLBindable { var sqlValue: SQLValue { .blob(self) } }
nonisolated extension UUID: SQLBindable { var sqlValue: SQLValue { .text(uuidString) } }
/// Dates are stored as REAL seconds since the reference date (lossless round trip).
nonisolated extension Date: SQLBindable { var sqlValue: SQLValue { .double(timeIntervalSinceReferenceDate) } }
nonisolated extension SQLValue: SQLBindable { var sqlValue: SQLValue { self } }
nonisolated extension Optional: SQLBindable where Wrapped: SQLBindable {
    var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

/// One result row. Valid only inside the `query` mapping closure.
nonisolated struct SQLRow {
    fileprivate let stmt: OpaquePointer

    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
    func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
    func int64(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
    func bool(_ i: Int32) -> Bool { sqlite3_column_int64(stmt, i) != 0 }
    func string(_ i: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, i) else { return "" }
        return String(cString: c)
    }
    func optionalString(_ i: Int32) -> String? { isNull(i) ? nil : string(i) }
    func optionalDouble(_ i: Int32) -> Double? { isNull(i) ? nil : double(i) }
    func uuid(_ i: Int32) -> UUID? { optionalString(i).flatMap(UUID.init(uuidString:)) }
    func date(_ i: Int32) -> Date { Date(timeIntervalSinceReferenceDate: double(i)) }
    func data(_ i: Int32) -> Data? {
        guard !isNull(i) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, i))
        guard n > 0, let p = sqlite3_column_blob(stmt, i) else { return Data() }
        return Data(bytes: p, count: n)
    }
}

/// A migration step: brings the schema from `version - 1` to `version`.
nonisolated struct SQLiteMigration: Sendable {
    let version: Int
    let sql: String
}

nonisolated final class SQLiteDatabase: @unchecked Sendable {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    let url: URL
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var cache: [String: OpaquePointer] = [:]
    private var transactionDepth = 0

    /// Opens (creating if needed) with WAL, foreign keys and Data Protection
    /// `completeUntilFirstUserAuthentication` (works in the background after first unlock).
    init(url: URL) throws {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "no handle"
            sqlite3_close_v2(db)
            throw SQLiteError.open(code: rc, message: msg)
        }
        handle = db
        sqlite3_busy_timeout(db, 5_000)
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA synchronous = NORMAL")
        applyFileProtection()
    }

    deinit {
        for (_, stmt) in cache { sqlite3_finalize(stmt) }
        if let handle { sqlite3_close_v2(handle) }
    }

    /// Finalizes statements and closes the connection. Further calls throw.
    func close() {
        lock.lock(); defer { lock.unlock() }
        for (_, stmt) in cache { sqlite3_finalize(stmt) }
        cache.removeAll()
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    // MARK: - Statements

    /// Runs one or more statements without parameters (DDL, pragmas).
    func executeScript(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let handle else { throw SQLiteError.open(code: SQLITE_MISUSE, message: "closed") }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? errorMessage
            sqlite3_free(err)
            throw SQLiteError.step(code: rc, message: msg)
        }
    }

    /// Runs one statement. Returns the number of changed rows.
    @discardableResult
    func execute(_ sql: String, _ args: [any SQLBindable] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepared(sql, args)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            if rc == SQLITE_ROW { continue }
            throw SQLiteError.step(code: rc, message: errorMessage)
        }
        return Int(sqlite3_changes(handle))
    }

    /// Runs a query and maps every row.
    func query<T>(_ sql: String, _ args: [any SQLBindable] = [], _ map: (SQLRow) throws -> T) throws -> [T] {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepared(sql, args)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SQLiteError.step(code: rc, message: errorMessage) }
            out.append(try map(SQLRow(stmt: stmt)))
        }
        return out
    }

    func queryFirst<T>(_ sql: String, _ args: [any SQLBindable] = [], _ map: (SQLRow) throws -> T) throws -> T? {
        try query(sql, args, map).first
    }

    func scalarInt(_ sql: String, _ args: [any SQLBindable] = []) throws -> Int? {
        try queryFirst(sql, args) { $0.isNull(0) ? nil : $0.int(0) } ?? nil
    }

    // MARK: - Transactions

    /// Runs `body` in one IMMEDIATE transaction; rolls back if it throws. Nested
    /// calls join the outer transaction (savepoints), so helpers compose.
    @discardableResult
    func write<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let depth = transactionDepth
        let savepoint = "sp\(depth)"
        if depth == 0 { try execute("BEGIN IMMEDIATE") } else { try execute("SAVEPOINT \(savepoint)") }
        // The counter moves exactly once per successful BEGIN/SAVEPOINT: up here, down right after the body
        // (success or not). COMMIT/RELEASE and the rollbacks run outside the counter logic, so a failing
        // COMMIT (disk full, I/O error) can no longer leave the depth at -1 and break every later write.
        transactionDepth += 1
        let value: T
        do {
            value = try body()
        } catch {
            transactionDepth -= 1
            rollback(depth: depth, savepoint: savepoint)
            throw error
        }
        transactionDepth -= 1
        do {
            try testBeforeCommit?()
            if depth == 0 { try execute("COMMIT") } else { try execute("RELEASE \(savepoint)") }
        } catch {
            rollback(depth: depth, savepoint: savepoint)
            throw error
        }
        return value
    }

    /// Test hook: runs right before COMMIT/RELEASE of every `write` and may throw to simulate a failing commit.
    var testBeforeCommit: (() throws -> Void)?

    private func rollback(depth: Int, savepoint: String) {
        if depth == 0 {
            _ = try? execute("ROLLBACK")
        } else {
            _ = try? execute("ROLLBACK TO \(savepoint)")
            _ = try? execute("RELEASE \(savepoint)")
        }
    }

    var isInTransaction: Bool {
        lock.lock(); defer { lock.unlock() }
        return transactionDepth > 0
    }

    // MARK: - Migrations

    var userVersion: Int {
        (try? scalarInt("PRAGMA user_version")) ?? 0
    }

    /// Applies every migration whose version is above `user_version`, each in its
    /// own transaction together with the `user_version` bump.
    func migrate(_ migrations: [SQLiteMigration]) throws {
        lock.lock(); defer { lock.unlock() }
        let current = userVersion
        for m in migrations.sorted(by: { $0.version < $1.version }) where m.version > current {
            do {
                try write {
                    try executeScript(m.sql)
                    try execute("PRAGMA user_version = \(m.version)")
                }
                Logger.info("Database migrated to v\(m.version)", subsystem: .app)
            } catch {
                throw SQLiteError.migration(version: m.version, message: String(describing: error))
            }
        }
    }

    // MARK: - Private

    private var errorMessage: String {
        guard let handle else { return "closed" }
        return String(cString: sqlite3_errmsg(handle))
    }

    private func prepared(_ sql: String, _ args: [any SQLBindable]) throws -> OpaquePointer {
        guard let handle else { throw SQLiteError.open(code: SQLITE_MISUSE, message: "closed") }
        let stmt: OpaquePointer
        if let cached = cache[sql] {
            stmt = cached
        } else {
            var s: OpaquePointer?
            let rc = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &s, nil)
            guard rc == SQLITE_OK, let s else { throw SQLiteError.prepare(code: rc, message: errorMessage) }
            cache[sql] = s
            stmt = s
        }
        let expected = Int(sqlite3_bind_parameter_count(stmt))
        guard expected == args.count else {
            throw SQLiteError.bind(code: SQLITE_RANGE, message: "expected \(expected) arguments, got \(args.count)")
        }
        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch arg.sqlValue {
            case .null: rc = sqlite3_bind_null(stmt, idx)
            case .int(let v): rc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let v): rc = sqlite3_bind_text(stmt, idx, v, -1, Self.transient)
            case .blob(let v):
                rc = v.withUnsafeBytes { buf in
                    sqlite3_bind_blob(stmt, idx, buf.baseAddress, Int32(buf.count), Self.transient)
                }
            }
            if rc != SQLITE_OK {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                throw SQLiteError.bind(code: rc, message: errorMessage)
            }
        }
        return stmt
    }

    private func applyFileProtection() {
        #if os(iOS)
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            guard fm.fileExists(atPath: path) else { continue }
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        }
        #endif
    }
}
