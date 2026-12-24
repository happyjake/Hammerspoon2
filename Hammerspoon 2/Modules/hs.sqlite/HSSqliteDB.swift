//
//  HSSqliteDB.swift
//  Hammerspoon 2
//
//  Fork-only. One SQLite connection: the sqlite3 handle, a small cache of prepared statements,
//  and the synchronous exec / run / query / transaction surface JavaScript sees.
//

import Foundation
import JavaScriptCore
import SQLite3

/// An open SQLite database, from `hs.sqlite.open()`.
///
/// Statements run synchronously. One that fails is logged and reported by the method's return
/// value; only a misuse of the API itself (parameters that are not an array, a value that cannot
/// be bound, a nested transaction) throws.
@objc protocol HSSqliteDBAPI: HSTypeAPI, JSExport {
    /// Run one or more SQL statements that take no parameters and return no rows.
    ///
    /// Use this for schema and pragmas (`CREATE`, `DROP`, `PRAGMA`) and other fixed statements.
    /// - Parameter sql: The SQL to run. It may hold several statements separated by `;`
    /// - Returns: `true` if every statement ran, `false` if one failed (the error is logged)
    /// - Example:
    /// ```js
    /// db.exec("CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, name TEXT)")
    /// ```
    @objc func exec(_ sql: String) -> Bool

    /// Run one statement that writes, with parameters.
    ///
    /// A boolean is bound as `0` or `1`, a whole number as an INTEGER, any other number as a
    /// REAL, and a `Uint8Array` as a BLOB.
    /// - Parameters:
    ///   - sql: The SQL to run, with a `?` for each parameter
    ///   - params?: {Array<string | number | boolean | null | Uint8Array>} The values to bind, in order
    /// - Returns: {{changes: number, lastInsertRowid: number} | null} How many rows the statement changed and the row ID of the last row inserted, or `null` if it failed (the error is logged)
    /// - Example:
    /// ```js
    /// const result = db.run("INSERT INTO t (name) VALUES (?)", ["alice"])
    /// console.log(result.lastInsertRowid)
    /// ```
    @objc func run(_ sql: String, _ params: JSValue) -> JSValue?

    /// Run one statement that reads, with parameters, and return all of its rows.
    ///
    /// Each row is a plain object with a property for each column. An INTEGER or a REAL comes
    /// back as a number (an INTEGER beyond 2^53 is rounded), a TEXT as a string, a NULL as `null`
    /// and a BLOB as an opaque native object.
    /// - Parameters:
    ///   - sql: The SQL to run, with a `?` for each parameter
    ///   - params?: {Array<string | number | boolean | null | Uint8Array>} The values to bind, in order
    /// - Returns: {Record<string, number | string | null | object>[]} The rows, in the order SQLite returned them. Empty if there are none, or if the statement failed (the error is logged)
    /// - Example:
    /// ```js
    /// const rows = db.query("SELECT id, name FROM t WHERE name LIKE ?", ["a%"])
    /// for (const row of rows) console.log(row.id, row.name)
    /// ```
    @objc func query(_ sql: String, _ params: JSValue) -> JSValue?

    /// Run a function inside a transaction.
    ///
    /// The transaction is committed when the function returns. If it throws, the transaction is
    /// rolled back and the exception is thrown on to you. Transactions cannot be nested: starting
    /// one inside another throws.
    /// - Parameter fn: {() => any} The function to run. It takes no arguments
    /// - Returns: {any} What the function returned, or `null` if the transaction could not be started or committed
    /// - Example:
    /// ```js
    /// db.transaction(() => {
    ///     db.run("UPDATE t SET name = ? WHERE id = ?", ["bob", 1])
    ///     db.run("DELETE FROM t WHERE id = ?", [2])
    /// })
    /// ```
    @objc func transaction(_ fn: JSValue) -> JSValue?

    /// Close the database.
    ///
    /// Closing a database that is already closed does nothing. Closing one from inside its own
    /// `transaction()` function throws. After this, `exec()` returns `false`, `run()` returns
    /// `null` and `query()` returns no rows.
    /// - Example:
    /// ```js
    /// db.close()
    /// ```
    @objc func close()
}

@_documentation(visibility: private)
@MainActor
@safe @objc final class HSSqliteDB: NSObject, HSSqliteDBAPI, HSTrackedObject {
    @objc var typeName = "HSSqliteDB"

    /// The path the database was opened with, after `~` expansion
    let path: String

    /// Whether the connection is open. False after `close()`, and after module shutdown.
    var isOpen: Bool { unsafe db != nil }

    private var db: OpaquePointer?

    @safe private final class PreparedStatement {
        let handle: OpaquePointer
        private(set) var columnNames: [String]
        private var generation: Int32 = 0

        init(_ handle: OpaquePointer) {
            unsafe self.handle = handle
            columnNames = unsafe Self.columnNames(of: handle)
        }

        func reset() {
            // A reprepare changes SQLite's metadata during step(). Keep the names from before
            // this execution for its rows, then refresh them for the next.
            let current = unsafe sqlite3_stmt_status(handle, SQLITE_STMTSTATUS_REPREPARE, 0)
            if current != generation {
                columnNames = unsafe Self.columnNames(of: handle)
                generation = current
            }
            unsafe sqlite3_reset(handle)
            unsafe sqlite3_clear_bindings(handle)
        }

        private static func columnNames(of handle: OpaquePointer) -> [String] {
            (0..<(unsafe sqlite3_column_count(handle))).map { index in
                guard let name = unsafe sqlite3_column_name(handle, index) else { return "" }
                return unsafe String(cString: name)
            }
        }
    }

    /// A result column: its name, the same name as a JavaScript string (made once per query and
    /// used as the property key of every row), and the index of the SQLite column to read.
    @safe private struct Column {
        let name: String
        let key: JSStringRef
        var index: Int32
    }

    // Tells SQLite to copy bound bytes before the bind call returns, since Swift's buffers do
    // not outlive it.
    nonisolated(unsafe) private static let transient = unsafe unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var stmtCache: [String: PreparedStatement] = [:]
    private var stmtOrder: [String] = []  // least recently used first
    private let stmtCacheCap = 64
    private var inTransaction = false

    init?(path: String) {
        self.path = path
        super.init()
        var handle: OpaquePointer?
        let rc = unsafe sqlite3_open_v2(
            path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let handle = unsafe handle else {
            let message = unsafe handle.flatMap { unsafe sqlite3_errmsg($0) }.map { unsafe String(cString: $0) } ?? "rc=\(rc)"
            AKError("hs.sqlite.open: failed to open \(path): \(message)")
            // sqlite3_open_v2 can hand back a handle even when it fails; closing nil is a no-op
            unsafe sqlite3_close_v2(handle)
            return nil
        }
        unsafe self.db = handle
        AKDebug("hs.sqlite: opened \(path)")
    }

    isolated deinit {
        closeHandle()
        AKGarbage("Deinit of \(typeName): \(path)")
    }

    /// Close the connection, whatever state it is in. Called by module shutdown.
    func destroy() {
        closeHandle()
    }

    @objc func toString() -> String {
        "<\(typeName): \(path), \(isOpen ? "open" : "closed")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    // MARK: - JS-exposed API

    @objc func exec(_ sql: String) -> Bool {
        guard let db = unsafe db else {
            AKError("hs.sqlite.exec: database is closed")
            return false
        }
        var errmsg: UnsafeMutablePointer<CChar>?
        let rc = unsafe sqlite3_exec(db, sql, nil, nil, &errmsg)
        if rc != SQLITE_OK {
            let message = unsafe errmsg.map { unsafe String(cString: $0) } ?? "rc=\(rc)"
            unsafe sqlite3_free(errmsg)
            AKError("hs.sqlite.exec: \(message) — SQL: \(sql.prefix(200))")
            return false
        }
        return true
    }

    @objc func run(_ sql: String, _ params: JSValue) -> JSValue? {
        guard let db = unsafe db else {
            AKError("hs.sqlite.run: database is closed")
            return nil
        }
        guard let statement = cachedPrepare(sql) else { return nil }
        let stmt = unsafe statement.handle
        defer { statement.reset() }

        if !(unsafe bindParams(stmt: stmt, params: params)) { return nil }

        let rc = unsafe sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            AKError("hs.sqlite.run: step failed (\(rc)): \(unsafe Self.errorMessage(db)) — SQL: \(sql.prefix(200))")
            return nil
        }

        let changes = unsafe sqlite3_changes64(db)
        let lastRowid = unsafe sqlite3_last_insert_rowid(db)
        guard let context = JSContext.current(), let result = JSValue(newObjectIn: context) else { return nil }
        result.setValue(NSNumber(value: changes), forProperty: "changes")
        result.setValue(NSNumber(value: lastRowid), forProperty: "lastInsertRowid")
        return result
    }

    @objc func query(_ sql: String, _ params: JSValue) -> JSValue? {
        guard let context = params.context ?? JSContext.current() else { return nil }
        guard let db = unsafe db else {
            AKError("hs.sqlite.query: database is closed")
            return JSValue(newArrayIn: context)
        }
        guard let statement = cachedPrepare(sql) else { return JSValue(newArrayIn: context) }
        let stmt = unsafe statement.handle
        var needsReset = true
        defer {
            if needsReset { statement.reset() }
        }

        if !(unsafe bindParams(stmt: stmt, params: params)) {
            return JSValue(newArrayIn: context)
        }

        var rc = unsafe sqlite3_step(stmt)
        if rc != SQLITE_ROW {
            if rc != SQLITE_DONE {
                AKError("hs.sqlite.query: step failed (\(rc)): \(unsafe Self.errorMessage(db)) — SQL: \(sql.prefix(200))")
            }
            return JSValue(newArrayIn: context)
        }

        guard let ctx = unsafe context.jsGlobalContextRef else { return JSValue(newArrayIn: context) }
        var columns: [Column] = []
        var columnPositions: [String: Int] = [:]
        for (index, name) in statement.columnNames.enumerated() {
            if let position = columnPositions[name] {
                // Swift's Dictionary keeps the first key's spelling and the last value, also for
                // column names that are canonically equivalent Unicode.
                columns[position].index = Int32(index)
            } else if let key = name.withCString({ unsafe JSStringCreateWithUTF8CString($0) }) {
                columnPositions[name] = columns.count
                unsafe columns.append(Column(name: name, key: key, index: Int32(index)))
            }
        }
        defer {
            for column in columns { unsafe JSStringRelease(column.key) }
        }

        // Native buffers are invisible to JavaScriptCore's collector. Root the cells until the
        // result owns them, and finish with SQLite before any JavaScript property is written.
        var values: [JSValueRef] = unsafe []
        unsafe values.reserveCapacity(columns.count)
        defer {
            for unsafe value in unsafe values { unsafe JSValueUnprotect(ctx, value) }
        }
        var rowCount = 0
        while rc == SQLITE_ROW {
            for column in columns {
                let value = unsafe columnValue(stmt: stmt, index: column.index, context: context)
                unsafe JSValueProtect(ctx, value)
                unsafe values.append(value)
            }
            rowCount += 1
            rc = unsafe sqlite3_step(stmt)
        }
        let stepError = rc == SQLITE_DONE ? nil : unsafe Self.errorMessage(db)
        statement.reset()
        needsReset = false
        if let stepError {
            AKError("hs.sqlite.query: step failed (\(rc)): \(stepError) — SQL: \(sql.prefix(200))")
            return JSValue(newArrayIn: context)
        }

        guard let rows = unsafe JSObjectMakeArray(ctx, 0, nil, nil) else { return JSValue(newArrayIn: context) }
        unsafe JSValueProtect(ctx, rows)
        defer { unsafe JSValueUnprotect(ctx, rows) }
        if !(unsafe canAssignResultsDirectly(columns: columns, rowCount: rowCount, rows: rows, context: context)) {
            // Keep the collection bridge's ordering and setter behaviour for intercepted
            // assignments. Wrapping a cell keeps the value it already has, including Data's
            // Objective-C wrapper, without converting it again.
            var collection: [[String: Any]] = []
            for rowIndex in 0..<rowCount {
                var row: [String: Any] = [:]
                for (index, column) in columns.enumerated() {
                    if let cell = unsafe JSValue(jsValueRef: values[rowIndex * columns.count + index], in: context) {
                        row[column.name] = cell
                    }
                }
                collection.append(row)
            }
            return JSValue(object: collection, in: context)
        }

        for rowIndex in 0..<rowCount {
            guard let row = unsafe JSObjectMake(ctx, nil, nil) else { continue }
            unsafe JSValueProtect(ctx, row)
            for (index, column) in columns.enumerated() {
                let value = unsafe values[rowIndex * columns.count + index]
                // An ordinary property assignment, as the NSDictionary bridge makes
                unsafe JSObjectSetProperty(ctx, row, column.key, value, 0, nil)
            }
            unsafe JSObjectSetPropertyAtIndex(ctx, rows, UInt32(rowIndex), row, nil)
            unsafe JSValueUnprotect(ctx, row)
        }
        return unsafe JSValue(jsValueRef: rows, in: context)
    }

    @objc func transaction(_ fn: JSValue) -> JSValue? {
        guard unsafe db != nil else {
            AKError("hs.sqlite.transaction: database is closed")
            return nil
        }
        guard let context = fn.context else { return nil }
        if inTransaction {
            throwJSError("hs.sqlite.transaction: nested transactions are not supported", on: context)
            return nil
        }
        guard fn.isObject else {
            throwJSError("hs.sqlite.transaction: argument must be a function", on: context)
            return nil
        }
        if !exec("BEGIN") { return nil }
        inTransaction = true

        // JavaScriptCore calls the context's exception handler when a throw crosses back into
        // native code, then clears `context.exception`, so the exception cannot be read from the
        // context after the call. A handler of our own, for the length of the call, catches it
        // whatever handler the host installed.
        let savedHandler = context.exceptionHandler
        var caughtException: JSValue?
        context.exceptionHandler = { _, exception in
            caughtException = exception
        }

        let result = fn.call(withArguments: [])

        context.exceptionHandler = savedHandler

        if let caughtException {
            _ = exec("ROLLBACK")
            inTransaction = false
            context.exception = caughtException  // thrown on to the JavaScript caller
            return nil
        }

        if !exec("COMMIT") {
            inTransaction = false
            return nil
        }
        inTransaction = false
        return result
    }

    @objc func close() {
        guard unsafe db != nil else { return }
        if inTransaction, let context = JSContext.current() {
            throwJSError("hs.sqlite.close: cannot close inside an open transaction", on: context)
            return
        }
        closeHandle()
    }

    // MARK: - Internal helpers

    private func closeHandle() {
        guard let handle = unsafe db else { return }
        for statement in stmtCache.values { unsafe sqlite3_finalize(statement.handle) }
        stmtCache.removeAll()
        stmtOrder.removeAll()
        unsafe sqlite3_close_v2(handle)
        unsafe db = nil
        AKDebug("hs.sqlite: closed \(path)")
    }

    private static func errorMessage(_ db: OpaquePointer) -> String {
        guard let message = unsafe sqlite3_errmsg(db) else { return "unknown error" }
        return unsafe String(cString: message)
    }

    /// Whether rows can be built with the C API and behave exactly as if the collection bridge
    /// had built them: true unless a script has put something on `Object.prototype` or
    /// `Array.prototype` that an assignment to a row or to the result array would reach.
    private func canAssignResultsDirectly(columns: [Column], rowCount: Int, rows: JSObjectRef, context: JSContext) -> Bool {
        guard let ctx = unsafe context.jsGlobalContextRef,
              let object = unsafe JSObjectMake(ctx, nil, nil),
              let objectPrototype = unsafe JSObjectGetPrototype(ctx, object),
              let arrayPrototype = unsafe JSObjectGetPrototype(ctx, rows),
              unsafe JSValueIsObject(ctx, objectPrototype), unsafe JSValueIsObject(ctx, arrayPrototype),
              let objectProto = unsafe JSValueToObject(ctx, objectPrototype, nil),
              let arrayProto = unsafe JSValueToObject(ctx, arrayPrototype, nil) else { return false }
        // The intrinsic prototypes are ordinary objects. Do not walk a prototype that was added
        // above them: it could be a Proxy, with traps that run arbitrary JavaScript.
        guard unsafe JSValueIsNull(ctx, JSObjectGetPrototype(ctx, objectProto)),
              unsafe JSValueIsStrictEqual(ctx, JSObjectGetPrototype(ctx, arrayProto), objectPrototype) else { return false }
        for column in columns where unsafe JSObjectHasProperty(ctx, objectProto, column.key) { return false }

        // Only the indices that will be assigned are checked. HasProperty sees keys that are not
        // enumerable, without calling a getter or enumerating a prototype.
        for index in 0..<rowCount
        where unsafe JSObjectHasPropertyForKey(ctx, arrayProto, JSValueMakeNumber(ctx, Double(index)), nil) {
            return false
        }
        return true
    }

    private func cachedPrepare(_ sql: String) -> PreparedStatement? {
        if let statement = stmtCache[sql] {
            // Now the most recently used
            stmtOrder.removeAll { $0 == sql }
            stmtOrder.append(sql)
            return statement
        }
        var handle: OpaquePointer?
        let rc = unsafe sqlite3_prepare_v2(db, sql, -1, &handle, nil)
        guard rc == SQLITE_OK, let handle = unsafe handle else {
            let message = unsafe db.map { unsafe Self.errorMessage($0) } ?? "(no handle)"
            AKError("hs.sqlite: prepare failed (\(rc)): \(message) — SQL: \(sql.prefix(200))")
            return nil
        }
        if stmtCache.count >= stmtCacheCap {
            let evicted = stmtOrder.removeFirst()
            if let old = stmtCache.removeValue(forKey: evicted) {
                unsafe sqlite3_finalize(old.handle)
            }
        }
        let statement = unsafe PreparedStatement(handle)
        stmtCache[sql] = statement
        stmtOrder.append(sql)
        return statement
    }

    private func bindParams(stmt: OpaquePointer, params: JSValue) -> Bool {
        guard !params.isUndefined && !params.isNull else { return true }
        if !params.isArray {
            throwJSError("hs.sqlite: params must be an array", on: params.context)
            return false
        }
        let count = Int(params.objectForKeyedSubscript("length")?.toInt32() ?? 0)
        for i in 0..<count {
            guard let value = params.atIndex(i) else { continue }
            let index = Int32(i + 1)
            if value.isNull || value.isUndefined {
                unsafe sqlite3_bind_null(stmt, index)
            } else if value.isBoolean {
                unsafe sqlite3_bind_int64(stmt, index, value.toBool() ? 1 : 0)
            } else if value.isNumber {
                let number = value.toDouble()
                if number.rounded() == number && abs(number) <= 9_007_199_254_740_992 /* 2^53 */ {
                    unsafe sqlite3_bind_int64(stmt, index, Int64(number))
                } else {
                    unsafe sqlite3_bind_double(stmt, index, number)
                }
            } else if value.isString {
                let string = value.toString() ?? ""
                unsafe sqlite3_bind_text(stmt, index, string, -1, Self.transient)
            } else if value.isObject {
                // A Uint8Array, or anything else with a numeric `length` and indexed bytes
                if let lengthValue = value.objectForKeyedSubscript("length"), lengthValue.isNumber {
                    let length = Int(lengthValue.toInt32())
                    if length >= 0 {
                        var bytes = [UInt8](repeating: 0, count: length)
                        for j in 0..<length {
                            bytes[j] = UInt8((value.atIndex(j)?.toUInt32() ?? 0) & 0xff)
                        }
                        bytes.withUnsafeBytes { buffer in
                            _ = unsafe sqlite3_bind_blob(stmt, index, buffer.baseAddress, Int32(length), Self.transient)
                        }
                        continue
                    }
                }
                throwJSError("hs.sqlite: cannot bind value at index \(i): unsupported object type", on: params.context)
                return false
            } else {
                throwJSError("hs.sqlite: cannot bind value at index \(i): unsupported type", on: params.context)
                return false
            }
        }
        return true
    }

    private func columnValue(stmt: OpaquePointer, index: Int32, context: JSContext) -> JSValueRef {
        let ctx = unsafe context.jsGlobalContextRef
        switch unsafe sqlite3_column_type(stmt, index) {
        case SQLITE_INTEGER:
            // As NSNumber's bridge does: through a double, so rounded above 2^53
            return unsafe JSValueMakeNumber(ctx, Double(sqlite3_column_int64(stmt, index)))
        case SQLITE_FLOAT:
            return unsafe JSValueMakeNumber(ctx, sqlite3_column_double(stmt, index))
        case SQLITE_TEXT:
            if let text = unsafe sqlite3_column_text(stmt, index) {
                let string = unsafe JSStringCreateWithUTF8CString(UnsafeRawPointer(text).assumingMemoryBound(to: CChar.self))
                defer { unsafe JSStringRelease(string) }
                // Both paths stop at the first NUL. JavaScriptCore gives an empty string for
                // malformed UTF-8; keep Swift's replacement characters on that uncommon path
                // only, without copying valid text through Swift.
                if unsafe text.pointee != 0 && JSStringGetLength(string) == 0 {
                    return unsafe JSValue(object: String(cString: text), in: context).jsValueRef
                }
                return unsafe JSValueMakeString(ctx, string)
            }
            let empty = unsafe JSStringCreateWithUTF8CString("")
            defer { unsafe JSStringRelease(empty) }
            return unsafe JSValueMakeString(ctx, empty)
        case SQLITE_BLOB:
            // Data's Objective-C wrapper, as the collection bridge gave
            return unsafe JSValue(object: columnData(stmt: stmt, index: index), in: context).jsValueRef
        default:
            return unsafe JSValueMakeNull(ctx)
        }
    }

    private func columnData(stmt: OpaquePointer, index: Int32) -> Data {
        let length = Int(unsafe sqlite3_column_bytes(stmt, index))
        guard length > 0, let raw = unsafe sqlite3_column_blob(stmt, index) else { return Data() }
        return unsafe Data(bytes: raw, count: length)
    }

    private func throwJSError(_ message: String, on context: JSContext?) {
        guard let context else { return }
        context.exception = JSValue(newErrorFromMessage: message, in: context)
    }
}
