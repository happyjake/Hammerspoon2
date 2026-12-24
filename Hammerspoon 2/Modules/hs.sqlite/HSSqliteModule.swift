//
//  HSSqliteModule.swift
//  Hammerspoon 2
//
//  Fork-only module.
//
//  A synchronous bridge to the system libsqlite3, shaped like bun:sqlite and better-sqlite3:
//  open a database, exec schema, run parameterised writes, query parameterised reads, and group
//  writes in a transaction that rolls back when its function throws.
//
//  Upstream's `require('node:sqlite')` is Node's API over the same library. This one reports SQL
//  errors through return values instead of throwing, caches prepared statements by their SQL
//  text, binds whole numbers as integers, and closes every database at reload.
//

import Foundation
import JavaScriptCore

/// Open SQLite databases and work with them synchronously.
///
/// ```js
/// const db = hs.sqlite.open("~/Library/Application Support/MyConfig/data.db")
/// db.exec("CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, name TEXT)")
/// db.run("INSERT INTO t (name) VALUES (?)", ["alice"])
/// const rows = db.query("SELECT * FROM t WHERE name LIKE ?", ["a%"])
/// ```
///
/// A statement that fails is logged, and reported by what the method returns (`false`, `null` or
/// an empty array); it does not throw. Statements are prepared once and kept, by their SQL text,
/// so use `?` placeholders instead of building values into the SQL.
///
/// Every database still open when the configuration reloads is closed.
@objc protocol HSSqliteModuleAPI: JSExport {
    /// Open a database file, creating it if it does not exist.
    /// - Parameter path: The path of the database file. `~` is expanded. The directory must already exist. `":memory:"` opens a private in-memory database
    /// - Returns: The open database, or `null` if it could not be opened
    /// - Example:
    /// ```js
    /// const db = hs.sqlite.open("~/Library/Application Support/MyConfig/data.db")
    /// ```
    @objc func open(_ path: String) -> HSSqliteDB?
}

@_documentation(visibility: private)
@MainActor
@objc class HSSqliteModule: NSObject, HSModuleAPI, HSSqliteModuleAPI {
    var moduleName = "hs.sqlite"
    let engineID: UUID

    /// Every database opened and not yet collected, so shutdown can close the ones still open.
    /// A database is never active (pinned): one that JavaScript has dropped closes itself.
    private var databases = HSObjectTracker<HSSqliteDB>()

    required init(engineID: UUID) {
        self.engineID = engineID
        super.init()
        AKGarbage("Init of \(moduleName): \(engineID)")
    }

    isolated deinit {
        AKGarbage("Deinit of \(moduleName): \(engineID)")
    }

    func shutdown() {
        databases.shutdown()
    }

    @objc func toString() -> String { moduleName }

    @objc func open(_ path: String) -> HSSqliteDB? {
        let expanded = NSString(string: path).expandingTildeInPath
        guard let database = HSSqliteDB(path: expanded) else { return nil }
        databases.add(database)
        return database
    }
}

// MARK: - Registration

/// SKIP_DOCS
@objc protocol ModuleRootSqliteAPI: JSExport {
    @objc var sqlite: HSSqliteModule { get }
}

extension ModuleRoot: ModuleRootSqliteAPI {
    @objc var sqlite: HSSqliteModule { getOrCreate(name: "sqlite", type: HSSqliteModule.self) }
}
