import XCTest
import PostgresNIO
@testable import JDLVCore

/// T13：PostgreSQL 只读集成测试。专用测试库 fixture 由 CI 初始化脚本预置；
/// 未设置 JDLV_TEST_PG_HOST 时跳过（不连接生产库，不写 fixture）。
final class PostgresIntegrationTests: XCTestCase {
    private func env() throws -> MySQLPoolSettings {
        let e = ProcessInfo.processInfo.environment
        guard let host = e["JDLV_TEST_PG_HOST"], !host.isEmpty else {
            throw XCTSkip("本地无 PostgreSQL 测试库（设置 JDLV_TEST_PG_HOST/PORT/USER/PASS/JDB/SHT）")
        }
        let port = Int(e["JDLV_TEST_PG_PORT"] ?? "5432") ?? 5432
        let user = e["JDLV_TEST_PG_USER"] ?? "postgres"
        let pass = e["JDLV_TEST_PG_PASS"] ?? ""
        let jdb = e["JDLV_TEST_PG_JDB"] ?? "javdb_test"
        let sht = e["JDLV_TEST_PG_SHT"] ?? "sehuatang_test"
        let s = MySQLPoolSettings(host: host, port: port, user: user, pass: pass, jdbDb: jdb, shtDb: sht, tls: false, connectTimeout: 5, queryTimeout: 8)
        Db.configure(s)
        return s
    }

    override func tearDown() async throws {
        await MySQLPool.shared.shutdown()
        try await super.tearDown()
    }

    func testReadOnlyPingAndSchemaCheck() async throws {
        _ = try env()
        XCTAssertTrue(await Db.check("jdb"), "jdb 测试库只读 ping 应成功")
        XCTAssertTrue(await Db.check("sht"), "sht 测试库只读 ping 应成功")
    }

    func testReadOnlySelectScalarAndNullsLast() async throws {
        _ = try env()
        let v = try await Db.scalar("jdb", "SELECT 2 AS b, 1 AS a")
        XCTAssertEqual(v, .int(2), "首列取值")
        let rows = try await Db.query("jdb", "SELECT id FROM movies ORDER BY release_date DESC NULLS LAST, id DESC NULLS LAST LIMIT 1")
        XCTAssertLessThanOrEqual(rows.count, 1)
    }

    func testReadOnlyQListAndDetailWhenFixturePresent() async throws {
        _ = try env()
        let home = try await Q.home()
        XCTAssertNotNil(home["items"])
        let r = try await Db.query("jdb", "SELECT id FROM movies ORDER BY id LIMIT 1")
        if let id = r.first?.s("id"), !id.isEmpty {
            _ = try await Q.movie(id)
        }
    }

    func testReadOnlyShtListAndFacetsWhenFixturePresent() async throws {
        _ = try env()
        let cats = try await Q.shtCategories()
        XCTAssertNotNil(cats)
        let r = try await Db.query("sht", "SELECT tid FROM threads ORDER BY tid LIMIT 1")
        if let tid = r.first?.s("tid"), !tid.isEmpty {
            _ = try await Q.shtThread(tid)
        }
    }
}
