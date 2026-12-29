//
//  StoreTests.swift
//  JDLVCoreTests
//
//  P5 本地四库存储层单测（SQLite / LocalStore / IdxDb / ShadowDb / PageCache / EmbStore / Indexer）。
//  对齐 Android: app/src/main/java/com/jdlv/mobile/core/cache/*（docs/_extract/06_store.md）
//               与 data/LocalStore.kt（docs/_extract/13_theme_prefs_models.md §C）。
//
//  Linux 兼容: 全部同步断言（仅 1 例 async 的协议注入用例）; 临时目录用
//  NSTemporaryDirectory() + FileManager（Linux corelibs 可用）; 时间敏感用例
//  通过内部 db 句柄回填 ts/updated_at（确定性, 不依赖时钟）, 仅 TTL 用例 sleep 1.1s。
//

import XCTest
@testable import JDLVCore

final class StoreTests: XCTestCase {

    // MARK: - 工具

    private func tmpDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "jdlv-store-" + tag + "-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func movie(
        id: String, title: String = "", number: String = "",
        release: String = "2024-01-01", extra: [String: SQLValue] = [:]
    ) -> Row {
        var map: [String: SQLValue] = [
            "id": .string(id),
            "title": .string(title),
            "number": .string(number),
            "release_date": .string(release),
        ]
        for (k, v) in extra { map[k] = v }
        return Row(map)
    }

    private static func thread(
        tid: String, title: String = "", board: String = "", boardName: String = "",
        type: String = "", magnetCount: Int64 = 0
    ) -> Row {
        Row([
            "tid": .string(tid),
            "title": .string(title),
            "board": .string(board),
            "board_name": .string(boardName),
            "type": .string(type),
            "magnet_count": .int(magnetCount),
        ])
    }

    /// 不可压缩伪随机可打印 ASCII（确定性 LCG; 容量裁剪用例需要 size 稳定）
    private static func pseudoRandomString(_ seed: UInt64, _ len: Int) -> String {
        var s = seed
        var out = [UInt8]()
        for _ in 0..<len {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            out.append(32 + UInt8(truncatingIfNeeded: s >> 33) % 95)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func countTable(_ db: SQLite, _ table: String) throws -> Int64 {
        guard let v = try db.scalar("SELECT COUNT(*) FROM \(table)"),
              case .int(let x) = v else { return 0 }
        return x
    }

    private func tableNames(_ db: SQLite) throws -> Set<String> {
        let rows = try db.query(
            "SELECT name FROM sqlite_master WHERE type = 'table'", [])
        return Set(rows.map { $0.s("name") })
    }

    private func indexNames(_ db: SQLite) throws -> Set<String> {
        let rows = try db.query(
            "SELECT name FROM sqlite_master WHERE type = 'index'", [])
        return Set(rows.map { $0.s("name") })
    }

    // MARK: - A. SQLite 薄封装（6）

    func test_sqlite_execRunQueryScalar() throws {
        let db = try SQLite(path: tmpDir("core") + "/t.db")
        defer { db.close() }
        try db.exec("CREATE TABLE t(a INTEGER, b TEXT)")
        try db.run("INSERT INTO t(a, b) VALUES(?, ?)", [.int(7), .string("x")])
        let rows = try db.query("SELECT a, b FROM t")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].i("a"), 7)
        XCTAssertEqual(rows[0].s("b"), "x")
        guard case .int(let n)? = try db.scalar("SELECT COUNT(*) FROM t") else {
            return XCTFail()
        }
        XCTAssertEqual(n, 1)
    }

    func test_sqlite_bindRoundtripAllTypes() throws {
        let db = try SQLite(path: tmpDir("core") + "/t.db")
        defer { db.close() }
        try db.exec("CREATE TABLE t(i INTEGER, d REAL, s TEXT, b BLOB, bo INTEGER, n TEXT)")
        let blob = Data([0, 1, 2, 255])
        try db.run(
            "INSERT INTO t(i, d, s, b, bo, n) VALUES(?,?,?,?,?,?)",
            [.int(-42), .double(3.5), .string("中文"), .data(blob), .bool(true), .null])
        let r = try db.query("SELECT * FROM t")[0]
        XCTAssertEqual(r.i("i"), -42)
        XCTAssertEqual(r.d("d"), 3.5)
        XCTAssertEqual(r.s("s"), "中文")
        XCTAssertEqual(r["b"], .data(blob))
        XCTAssertEqual(r.b("bo"), true)
        XCTAssertEqual(r["n"], SQLValue.null)
    }

    func test_sqlite_emptyBlobStaysBlob() throws {
        let db = try SQLite(path: tmpDir("core") + "/t.db")
        defer { db.close() }
        try db.exec("CREATE TABLE t(b BLOB)")
        try db.run("INSERT INTO t(b) VALUES(?)", [.data(Data())])
        guard case .data(let blob)? = try db.scalar("SELECT b FROM t") else {
            return XCTFail("空 Data 不应变成 NULL")
        }
        XCTAssertEqual(blob.count, 0)
    }

    func test_sqlite_transactionRollbackOnError() throws {
        let db = try SQLite(path: tmpDir("core") + "/t.db")
        defer { db.close() }
        try db.exec("CREATE TABLE t(a INTEGER)")
        do {
            try db.transaction {
                try db.run("INSERT INTO t(a) VALUES(1)")
                throw StoreError(code: -9, message: "boom", sql: "")
            }
            XCTFail("应上抛")
        } catch { /* 预期 */ }
        guard case .int(let n)? = try db.scalar("SELECT COUNT(*) FROM t") else { return XCTFail() }
        XCTAssertEqual(n, 0, "事务体抛错必须回滚")
        // 嵌套 transaction 合并进外层
        try db.transaction {
            try db.transaction { try db.run("INSERT INTO t(a) VALUES(2)") }
        }
        XCTAssertEqual(try countTable(db, "t"), 1)
    }

    func test_sqlite_changesCounts() throws {
        let db = try SQLite(path: tmpDir("core") + "/t.db")
        defer { db.close() }
        try db.exec("CREATE TABLE t(a INTEGER)")
        try db.run("INSERT INTO t(a) VALUES(1)")
        try db.run("INSERT INTO t(a) VALUES(2)")
        try db.run("INSERT INTO t(a) VALUES(3)")
        let n = try db.run("UPDATE t SET a = 9 WHERE a > 1")
        XCTAssertEqual(n, 2)
        XCTAssertEqual(db.changes, 2)
    }

    func test_sqlite_lastErrorCarriesErrmsg() throws {
        let db = try SQLite(path: tmpDir("core") + "/t.db")
        defer { db.close() }
        XCTAssertThrowsError(try db.exec("SELECT * FROM nope")) { err in
            guard let se = err as? StoreError else { return XCTFail("应为 StoreError") }
            XCTAssertTrue(se.message.contains("no such table"))
            XCTAssertTrue(se.sql.contains("nope"))
        }
    }

    // MARK: - B. LocalStore（jdlv_local.db v1, 10）

    func test_local_ddlBothTables() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        let names = try tableNames(st.db)
        XCTAssertTrue(names.contains("favorites"))
        XCTAssertTrue(names.contains("read_history"))
    }

    func test_local_favToggleTrueThenFalse() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        XCTAssertTrue(try st.favToggle(kind: "movie", itemId: "m1", title: "T1"))
        XCTAssertFalse(try st.favToggle(kind: "movie", itemId: "m1", title: "T1"), "第二次 toggle = 取消收藏")
        XCTAssertEqual(try countTable(st.db, "favorites"), 0)
        XCTAssertTrue(try st.favToggle(kind: "sht", itemId: "m1", title: "T1"), "不同 kind 互不影响")
    }

    func test_local_favIs() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        XCTAssertFalse(try st.favIs(kind: "movie", itemId: "m1"))
        try st.favToggle(kind: "movie", itemId: "m1", title: "T1")
        XCTAssertTrue(try st.favIs(kind: "movie", itemId: "m1"))
    }

    func test_local_favListTsDescAndKindFilter() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        try st.favToggle(kind: "movie", itemId: "a", title: "A")
        try st.favToggle(kind: "movie", itemId: "b", title: "B")
        try st.favToggle(kind: "actor", itemId: "c", title: "C")
        // 回填 ts 保证确定性: a=100, b=300, c=200
        try st.db.run("UPDATE favorites SET ts = 100 WHERE item_id = 'a'")
        try st.db.run("UPDATE favorites SET ts = 300 WHERE item_id = 'b'")
        try st.db.run("UPDATE favorites SET ts = 200 WHERE item_id = 'c'")
        XCTAssertEqual(try st.favList().map { $0.s("id") }, ["b", "c", "a"], "ts DESC 新→旧")
        XCTAssertEqual(try st.favList(kind: "movie").map { $0.s("id") }, ["b", "a"])
        XCTAssertEqual(try st.favList(kind: "actor").map { $0.s("id") }, ["c"])
    }

    func test_local_favListRowKeysKindIdTitleTs() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        try st.favToggle(kind: "movie", itemId: "m1", title: "T1")
        let r = try st.favList().first!
        XCTAssertEqual(r.s("kind"), "movie")
        XCTAssertEqual(r.s("id"), "m1", "行键为 id（非 item_id）")
        XCTAssertEqual(r.s("title"), "T1")
        XCTAssertGreaterThan(r.d("ts"), 1_600_000_000, "ts 为 epoch 秒 REAL")
    }

    func test_local_historyMarkReplaceRefreshes() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        try st.historyMark(kind: "movie", itemId: "m1", title: "old")
        try st.db.run("UPDATE read_history SET ts = 100 WHERE item_id = 'm1'")
        try st.historyMark(kind: "movie", itemId: "m1", title: "new")
        XCTAssertEqual(try countTable(st.db, "read_history"), 1, "REPLACE upsert 不重复")
        let rows = try st.db.query("SELECT title, ts FROM read_history")
        XCTAssertEqual(rows[0].s("title"), "new")
        XCTAssertGreaterThan(rows[0].d("ts"), 100, "重复标记刷新 ts")
    }

    func test_local_historyIs() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        XCTAssertFalse(try st.historyIs(kind: "sht", itemId: "t1"))
        try st.historyMark(kind: "sht", itemId: "t1", title: "TT")
        XCTAssertTrue(try st.historyIs(kind: "sht", itemId: "t1"))
    }

    func test_local_historyAndFavSetSubsets() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        try st.historyMark(kind: "movie", itemId: "a", title: "A")
        try st.historyMark(kind: "movie", itemId: "c", title: "C")
        XCTAssertEqual(try st.historySet(kind: "movie", ids: ["a", "b", "c"]), ["a", "c"])
        XCTAssertEqual(try st.historySet(kind: "movie", ids: []), [])
        XCTAssertTrue(try st.favToggle(kind: "movie", itemId: "b", title: "B"))
        XCTAssertEqual(try st.favSet(kind: "movie", ids: ["a", "b"]), ["b"])
    }

    func test_local_batchSetChunksOver500() throws {
        let st = try LocalStore(directory: tmpDir("local"))
        defer { st.close() }
        // 520 个 id, 标记偶数下标（260 个）→ 跨 2 个 500/块 IN 查询
        var ids: [String] = []
        for i in 0..<520 { ids.append(String(format: "id%03d", i)) }
        for (i, id) in ids.enumerated() where i % 2 == 0 {
            try st.historyMark(kind: "movie", itemId: id, title: id)
        }
        let got = try st.historySet(kind: "movie", ids: ids)
        XCTAssertEqual(got.count, 260)
        XCTAssertTrue(got.contains("id000"))
        XCTAssertTrue(got.contains("id518"))
        XCTAssertFalse(got.contains("id001"))
    }
}
