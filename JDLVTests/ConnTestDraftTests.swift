import XCTest
@testable import JDLV
import JDLVCore

/// T13：PG 测试连接显式草稿（仅本地 CI 专用测试库；无 JDLV_TEST_PG_* 时跳过）。
final class ConnTestDraftTests: XCTestCase {
    private func fixtureEnv() throws -> (host: String, port: Int, user: String, pass: String) {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["JDLV_TEST_PG_HOST"] else {
            throw XCTSkip("本地无 PostgreSQL 测试库（CI 注入 JDLV_TEST_PG_*）")
        }
        return (host, Int(env["JDLV_TEST_PG_PORT"] ?? "5432") ?? 5432,
                env["JDLV_TEST_PG_USER"] ?? "postgres", env["JDLV_TEST_PG_PASS"] ?? "")
    }
    private func draftSettings(_ f: (host: String, port: Int, user: String, pass: String),
                               jdb: String, sht: String, pass overridePass: String? = nil) -> AppSettings {
        var s = AppSettings()
        s.remoteHost = f.host; s.remotePort = String(f.port); s.remoteUser = f.user
        s.remotePass = overridePass ?? f.pass; s.remoteJdb = jdb; s.remoteSht = sht
        s.dbSsl = false; s.connectTimeout = 5; s.queryTimeout = 8
        return s
    }
    override func tearDown() async throws {
        AppBootstrap.box.update(AppSettings())
        AppBootstrap.injectRuntime()
        try await super.tearDown()
    }
    func testDraftBTestedWhileGlobalPointsToBrokenA() async throws {
        let f = try fixtureEnv()
        var broken = AppSettings()
        broken.remoteHost = f.host; broken.remotePort = String(f.port); broken.remoteUser = f.user
        broken.remotePass = f.pass; broken.remoteJdb = "nope_global_a"; broken.remoteSht = "nope_global_a"; broken.dbSsl = false
        AppBootstrap.box.update(broken); AppBootstrap.injectRuntime()
        let env = ProcessInfo.processInfo.environment
        let jdb = env["JDLV_TEST_PG_JDB"] ?? "javdb_test"
        let sht = env["JDLV_TEST_PG_SHT"] ?? "sehuatang_test"
        let r = await SettingsDiagnostics.testConnection(draftSettings(f, jdb: jdb, sht: sht))
        XCTAssertTrue(r.hasPrefix("✓"), "草稿测试库必须可测成功: \(r)")
    }
    func testDraftBrokenDbFailsNamingIt() async throws {
        let f = try fixtureEnv()
        let env = ProcessInfo.processInfo.environment
        let jdb = env["JDLV_TEST_PG_JDB"] ?? "javdb_test"
        let r = await SettingsDiagnostics.testConnection(draftSettings(f, jdb: jdb, sht: "nope_sht_db"))
        XCTAssertFalse(r.hasPrefix("✓"))
        XCTAssertTrue(r.contains("nope_sht_db") || r.contains("库名不存在"), "失败文案必须点名义库: \(r)")
    }
    func testWrongPasswordReportsAuthError() async throws {
        let f = try fixtureEnv()
        let env = ProcessInfo.processInfo.environment
        let jdb = env["JDLV_TEST_PG_JDB"] ?? "javdb_test"
        let sht = env["JDLV_TEST_PG_SHT"] ?? "sehuatang_test"
        let r = await SettingsDiagnostics.testConnection(draftSettings(f, jdb: jdb, sht: sht, pass: "definitely-wrong-pass"))
        XCTAssertFalse(r.hasPrefix("✓"))
        XCTAssertTrue(r.contains("28P01") || r.contains("密码") || r.contains("认证") || r.contains("password"), "PG 认证失败文案: \(r)")
    }
}
