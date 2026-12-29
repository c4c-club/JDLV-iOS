import XCTest
@testable import JDLV
import JDLVCore

/// T13：冒烟只读校验；专用 PG 测试库的 fixture 由 CI/T14 初始化脚本预置，
/// 本测试不执行建表或写入（缺 JDLV_TEST_PG_HOST 时跳过）。
final class ProductionSmokeFixtureTests: XCTestCase {
    func testReadOnlySmokeFixturePresent() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["JDLV_TEST_PG_HOST"] else {
            throw XCTSkip("本地无 PostgreSQL 测试库（CI 注入 JDLV_TEST_PG_*）")
        }
        var s = AppSettings()
        s.remoteHost = host
        s.remotePort = env["JDLV_TEST_PG_PORT"] ?? "5432"
        s.remoteUser = env["JDLV_TEST_PG_USER"] ?? "postgres"
        s.remotePass = env["JDLV_TEST_PG_PASS"] ?? ""
        s.remoteJdb = env["JDLV_TEST_PG_JDB"] ?? "javdb_test"
        s.remoteSht = env["JDLV_TEST_PG_SHT"] ?? "sehuatang_test"
        s.dbSsl = false
        AppBootstrap.box.update(s)
        AppBootstrap.injectRuntime()
        let rows = try await Db.query("jdb", "select id, number, title from movies where number = ? limit 1", [.string("S001")])
        XCTAssertEqual(rows.first?.s("title"), "冒烟影片 S001", "CI 预置冒烟种子应就位")
    }
}
