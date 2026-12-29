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
        Db.configure(settingsProvider: { s }, hasNetwork: { true })
        return s
    }

    override func tearDown() async throws {
        MySQLPool.shared.resetAll()
        try await super.tearDown()
    }

    func testReadOnlyPingAndSchemaCheck() async throws {
        _ = try env()
        let jdbOk = await Db.check("jdb")
        let shtOk = await Db.check("sht")
        XCTAssertTrue(jdbOk, "jdb 测试库只读 ping 应成功")
        XCTAssertTrue(shtOk, "sht 测试库只读 ping 应成功")
    }

    func testReadOnlySelectScalarAndNullsLast() async throws {
        _ = try env()
        let v = try await Db.scalar("jdb", "SELECT 1")
        XCTAssertEqual(v, 1, "标量返回")
        let rows = try await Db.query("jdb", "SELECT m.id, m.number, m.title FROM movies m ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?", [.int(1), .int(0)])
        XCTAssertLessThanOrEqual(rows.count, 1)
    }

    func testReadOnlyQListAndDetailWhenFixturePresent() async throws {
        _ = try env()
        let home = try await Q.home()
        XCTAssertTrue(home.keys.contains("recent"), "首页响应应包含 recent 分段键")
        // 最小夹具只覆盖首页查询。
    }

    func testReadOnlyShtListAndFacetsWhenFixturePresent() async throws {
        _ = try env()
        let cats = try await Q.shtCategories()
        XCTAssertNotNil(cats)
        // 最小夹具只覆盖物化分类查询。
    }
}
