//
//  HSSqliteIntegrationTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. Integration tests for hs.sqlite.
//

import Testing
import JavaScriptCore
import Foundation
@testable import Hammerspoon_2

private func tmpDBPath() -> String {
    let dir = FileManager.default.temporaryDirectory
    return dir.appendingPathComponent(UUID().uuidString + ".db").path
}

private func escapeJS(_ s: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: s, options: .fragmentsAllowed)
    return data.flatMap { String(data: $0, encoding: .utf8) } ?? "''"
}

@MainActor
private func makeSqliteHarness() -> JSTestHarness {
    let harness = JSTestHarness()
    harness.loadModule(HSSqliteModule.self, as: "sqlite")
    return harness
}

@Suite("hs.sqlite API structure")
@MainActor
struct HSSqliteStructureTests {
    @Test("hs.sqlite is registered on the module root")
    func testRegistered() {
        let harness = JSTestHarness()
        harness.loadModuleRoot()
        #expect(harness.evalTypeOf("hs.sqlite.open") == "function")
        #expect(harness.evalString("String(hs.sqlite)") == "hs.sqlite")
        #expect(!harness.hasException)
    }

    @Test("Opening a bad path returns null without throwing")
    func testOpenBadPathReturnsNull() {
        let harness = makeSqliteHarness()
        harness.expectTrue("hs.sqlite.open('/nonsense/path/that/does/not/exist/and/cannot/be/created/db.sqlite') === null")
        #expect(!harness.hasException)
    }

    @Test("An open database has the five methods, and nothing the port dropped")
    func testDBSurface() throws {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        #expect(!harness.hasException)
        harness.expectTrue("typeof db === 'object' && db !== null")
        for method in ["exec", "run", "query", "transaction", "close"] {
            #expect(harness.evalTypeOf("db.\(method)") == "function", "db.\(method)")
        }
        // No consumer read these two, so they are no longer exported
        #expect(harness.evalTypeOf("db.path") == "undefined")
        #expect(harness.evalTypeOf("db.isOpen") == "undefined")

        let database = try #require(harness.evalValue("db")?.toObject() as? HSSqliteDB)
        #expect(database.isOpen)
        #expect(database.path == path)
        #expect(harness.evalString("String(db)") == "<HSSqliteDB: \(path), open>")
        harness.eval("db.close()")
        #expect(!database.isOpen)
        #expect(harness.evalString("String(db)") == "<HSSqliteDB: \(path), closed>")
    }

    @Test("~ in the path is expanded")
    func testTildeExpansion() throws {
        let harness = makeSqliteHarness()
        let name = "hs-sqlite-test-\(UUID().uuidString).db"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // The user's own temporary directory is under their home directory only by its real
        // path on some systems, so this test uses the caches directory, which always is.
        let directory = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).path
        try #require(directory.hasPrefix(home + "/"))
        let tildePath = "~" + directory.dropFirst(home.count) + "/" + name
        let realPath = directory + "/" + name
        defer { try? FileManager.default.removeItem(atPath: realPath) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(tildePath)))")
        harness.expectTrue("db !== null && db.exec('CREATE TABLE t (id INTEGER)')")
        #expect(FileManager.default.fileExists(atPath: realPath))
        harness.eval("db.close()")
    }
}

@Suite("hs.sqlite CRUD round-trips")
@MainActor
struct HSSqliteCRUDTests {
    @Test("exec creates a table, run inserts, query reads back")
    func testBasicRoundTrip() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.expectTrue("db.exec('CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, weight REAL)') === true")
        harness.eval("var r = db.run('INSERT INTO t (name, weight) VALUES (?, ?)', ['alice', 1.5])")
        harness.expectTrue("r.changes === 1")
        harness.expectTrue("r.lastInsertRowid === 1")
        harness.expectTrue("JSON.stringify(Object.keys(r).sort()) === '[\"changes\",\"lastInsertRowid\"]'")

        harness.eval("var rows = db.query('SELECT * FROM t')")
        harness.expectTrue("rows.length === 1")
        harness.expectTrue("rows[0].id === 1")
        harness.expectTrue("rows[0].name === 'alice'")
        harness.expectTrue("rows[0].weight === 1.5")
        harness.eval("db.close()")
    }

    @Test("Type bindings: null, boolean, integer, float, string")
    func testTypeBindings() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (a, b, c, d, e)')")
        harness.eval("db.run('INSERT INTO t VALUES (?, ?, ?, ?, ?)', [null, true, 42, 3.14, 'hello'])")
        harness.eval("var rows = db.query('SELECT *, typeof(c) AS ctype, typeof(d) AS dtype FROM t')")
        harness.expectTrue("rows[0].a === null")
        // booleans → INTEGER 0/1
        harness.expectTrue("rows[0].b === 1")
        harness.expectTrue("rows[0].c === 42")
        harness.expectTrue("rows[0].d === 3.14")
        harness.expectTrue("rows[0].e === 'hello'")
        // A whole number is stored as an INTEGER, not as the REAL node:sqlite would bind
        harness.expectTrue("rows[0].ctype === 'integer'")
        harness.expectTrue("rows[0].dtype === 'real'")
        harness.eval("db.close()")
    }

    @Test("A whole number bound into a TEXT column reads back without a fraction")
    func testWholeNumberIntoTextColumn() {
        // launcher_kv (key TEXT PRIMARY KEY, value TEXT) stores counters this way: bound as a
        // REAL, 5 would be stored as '5.0'.
        let harness = makeSqliteHarness()
        harness.eval("var db = hs.sqlite.open(':memory:')")
        harness.eval("db.exec('CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT)')")
        harness.eval("db.run('INSERT INTO kv VALUES (?, ?)', ['n', 5])")
        harness.expectTrue("db.query('SELECT value FROM kv')[0].value === '5'")
        harness.eval("db.close()")
    }

    @Test("ON CONFLICT UPSERT works")
    func testUpsert() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("""
            db.exec(`CREATE TABLE app_usage (
              bundleID TEXT PRIMARY KEY,
              count INTEGER NOT NULL DEFAULT 0,
              lastTs INTEGER NOT NULL
            )`)
        """)
        harness.eval("""
            for (var i = 0; i < 3; i++) {
              db.run(`INSERT INTO app_usage (bundleID, count, lastTs)
                       VALUES (?, 1, ?)
                       ON CONFLICT(bundleID) DO UPDATE
                         SET count = count + 1, lastTs = ?`,
                     ['com.apple.Safari', 1000 + i, 1000 + i])
            }
        """)
        harness.eval("var rows = db.query('SELECT * FROM app_usage')")
        harness.expectTrue("rows.length === 1")
        harness.expectTrue("rows[0].count === 3")
        harness.expectTrue("rows[0].lastTs === 1002")
        harness.eval("db.close()")
    }

    @Test("Multi-statement exec splits correctly")
    func testMultiStatementExec() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.expectTrue("""
            db.exec(`
              CREATE TABLE a (id INTEGER);
              CREATE TABLE b (id INTEGER);
              CREATE INDEX idx_a ON a(id);
            `)
        """)
        harness.eval("var tables = db.query(\"SELECT name FROM sqlite_master WHERE type='table' ORDER BY name\")")
        harness.expectTrue("tables.length === 2")
        harness.expectTrue("tables[0].name === 'a'")
        harness.expectTrue("tables[1].name === 'b'")
        harness.eval("db.close()")
    }

    @Test("Empty result set returns empty array")
    func testEmptyResult() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (id INTEGER)')")
        harness.eval("var rows = db.query('SELECT * FROM t WHERE id = ?', [999])")
        harness.expectTrue("Array.isArray(rows)")
        harness.expectTrue("rows.length === 0")
        harness.eval("db.close()")
    }
}

@Suite("hs.sqlite transactions")
@MainActor
struct HSSqliteTransactionTests {
    @Test("Transaction success commits")
    func testCommit() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (id INTEGER)')")
        harness.eval("""
            var r = db.transaction(() => {
                db.run('INSERT INTO t VALUES (?)', [1])
                db.run('INSERT INTO t VALUES (?)', [2])
                return 'committed'
            })
        """)
        harness.expectTrue("r === 'committed'")
        harness.eval("var rows = db.query('SELECT * FROM t ORDER BY id')")
        harness.expectTrue("rows.length === 2")
        harness.eval("db.close()")
    }

    @Test("Transaction body throw rolls back, and the same error reaches the caller")
    func testRollback() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (id INTEGER)')")
        harness.eval("db.run('INSERT INTO t VALUES (?)', [99])")
        harness.eval("""
            var thrown = new Error('nope'), caught = null
            try {
              db.transaction(() => {
                db.run('INSERT INTO t VALUES (?)', [1])
                throw thrown
              })
            } catch (e) { caught = e }
        """)
        harness.expectTrue("caught === thrown")
        // Only the pre-existing row should survive.
        harness.eval("var rows = db.query('SELECT * FROM t ORDER BY id')")
        harness.expectTrue("rows.length === 1")
        harness.expectTrue("rows[0].id === 99")
        // The connection is out of the transaction: a new one can start
        harness.expectTrue("db.transaction(() => 'again') === 'again'")
        harness.eval("db.close()")
    }

    @Test("Nested transactions throw")
    func testNestedTransactionThrows() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (id INTEGER)')")
        harness.eval("""
            var inner = false, message = null
            try {
              db.transaction(() => {
                db.transaction(() => { inner = true })
              })
            } catch (e) { message = e.message }
        """)
        harness.expectTrue("message === 'hs.sqlite.transaction: nested transactions are not supported'")
        harness.expectTrue("inner === false")
        harness.eval("db.close()")
    }

    @Test("close() inside a transaction throws and leaves the database open")
    func testCloseInsideTransactionThrows() {
        let harness = makeSqliteHarness()
        harness.eval("var db = hs.sqlite.open(':memory:')")
        harness.eval("db.exec('CREATE TABLE t (id INTEGER)')")
        harness.eval("""
            var message = null
            try { db.transaction(() => { db.close() }) } catch (e) { message = e.message }
        """)
        harness.expectTrue("message === 'hs.sqlite.close: cannot close inside an open transaction'")
        harness.expectTrue("db.exec('INSERT INTO t VALUES (1)') === true")
        harness.eval("db.close()")
    }
}

@Suite("hs.sqlite lifecycle")
@MainActor
struct HSSqliteLifecycleTests {
    @Test("close() is idempotent")
    func testCloseIdempotent() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.close()")
        harness.eval("db.close()")
        #expect(!harness.hasException)
    }

    @Test("Operations on closed DB fail gracefully (no throw)")
    func testClosedDBGraceful() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.close()")
        harness.expectTrue("db.exec('CREATE TABLE t (id INTEGER)') === false")
        harness.expectTrue("db.run('INSERT INTO t VALUES (?)', [1]) === null")
        harness.eval("var r3 = db.query('SELECT * FROM t')")
        harness.expectTrue("Array.isArray(r3) && r3.length === 0")
        harness.expectTrue("db.transaction(() => 1) === null")
        #expect(!harness.hasException)
    }

    @Test("Statement cache evicts past 64 entries")
    func testStatementCacheEviction() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (id INTEGER)')")
        // 70 distinct queries — past the 64-entry cap. Should still succeed,
        // not crash, not leak (eviction finalizes the LRU entry).
        harness.eval("""
            for (var i = 0; i < 70; i++) {
              db.query('SELECT ' + i + ' AS x FROM t')
            }
            var sentinel = db.query('SELECT 999 AS x')
        """)
        harness.expectTrue("sentinel[0].x === 999")
        harness.eval("db.close()")
    }

    @Test("Module shutdown closes every database still open, and releases the file")
    func testShutdownClosesDatabases() throws {
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let harness = JSTestHarness()
        let module = HSSqliteModule(engineID: UUID())
        harness.loadModule(module, as: "sqlite")

        harness.eval("var a = hs.sqlite.open(\(escapeJS(path))), b = hs.sqlite.open(':memory:'), c = hs.sqlite.open(':memory:')")
        harness.eval("a.exec('CREATE TABLE t (id INTEGER); INSERT INTO t VALUES (1)'); c.close()")
        let first = try #require(harness.evalValue("a")?.toObject() as? HSSqliteDB)
        let second = try #require(harness.evalValue("b")?.toObject() as? HSSqliteDB)
        #expect(first.isOpen && second.isOpen)
        #expect(openDescriptorCount(forPath: path) > 0)

        module.shutdown()

        #expect(!first.isOpen && !second.isOpen)
        #expect(openDescriptorCount(forPath: path) == 0, "SQLite still holds the database file open")
        harness.expectTrue("a.exec('SELECT 1') === false")
        #expect(!harness.hasException)
    }

    /// How many of this process's file descriptors are open on the file at `path`
    private func openDescriptorCount(forPath path: String) -> Int {
        guard let resolved = realpath(path, nil) else { return 0 }
        defer { free(resolved) }
        let target = String(cString: resolved)
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        return (0..<getdtablesize()).count { descriptor in
            fcntl(descriptor, F_GETPATH, &buffer) == 0 && String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self) == target
        }
    }

    @Test("Shutdown closes a database that is inside a transaction")
    func testShutdownInsideTransaction() throws {
        let harness = JSTestHarness()
        let module = HSSqliteModule(engineID: UUID())
        harness.loadModule(module, as: "sqlite")
        let shutdown: @convention(block) () -> Void = { MainActor.assumeIsolated { module.shutdown() } }
        harness.context.setObject(shutdown, forKeyedSubscript: "shutdownModule" as NSString)

        harness.eval("var db = hs.sqlite.open(':memory:'); db.exec('CREATE TABLE t (id INTEGER)')")
        let database = try #require(harness.evalValue("db")?.toObject() as? HSSqliteDB)
        harness.expectTrue("db.transaction(() => { db.run('INSERT INTO t VALUES (1)'); shutdownModule(); return 1 }) === null")
        #expect(!database.isOpen)
        #expect(!harness.hasException)
    }
}

@Suite("hs.sqlite edge cases")
@MainActor
struct HSSqliteEdgeCaseTests {
    @Test("Invalid SQL returns null/false without throwing")
    func testInvalidSQL() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.expectTrue("db.exec('THIS IS NOT SQL') === false")
        harness.expectTrue("db.run('THIS IS NOT SQL', []) === null")
        harness.expectTrue("db.query('THIS IS NOT SQL', []).length === 0")
        #expect(!harness.hasException)
        harness.eval("db.close()")
    }

    @Test("BLOB round-trip preserves bytes (via Uint8Array)")
    func testBlobRoundTrip() {
        let harness = makeSqliteHarness()
        let path = tmpDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        harness.eval("var db = hs.sqlite.open(\(escapeJS(path)))")
        harness.eval("db.exec('CREATE TABLE t (b BLOB)')")
        harness.eval("db.run('INSERT INTO t VALUES (?)', [new Uint8Array([1, 2, 3, 250, 0, 99])])")
        harness.eval("var rows = db.query('SELECT b, hex(b) AS h FROM t')")
        harness.expectTrue("rows.length === 1")
        harness.expectTrue("rows[0].h === '010203FA0063'")
        #expect(harness.evalValue("rows[0].b")?.toObject() as? Data == Data([1, 2, 3, 250, 0, 99]))
        harness.eval("db.close()")
    }

    @Test("Byte-like values above 255 are bound by their low byte instead of trapping")
    func testBlobFromWideElements() {
        let harness = makeSqliteHarness()
        harness.eval("var db = hs.sqlite.open(':memory:')")
        harness.expectTrue("db.query('SELECT hex(?) AS h', [new Uint16Array([0x1ff, 0x100, 7])])[0].h === 'FF0007'")
        #expect(!harness.hasException)
        harness.eval("db.close()")
    }
}
