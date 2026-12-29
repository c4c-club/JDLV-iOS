import XCTest
import Foundation
@testable import JDLVCore

// T03 纯函数单测：PG SQLSTATE 错误映射 / 连接级判定 / 归一化；ConnFactory 配置核对。
final class PgErrTextTests: XCTestCase {

    private func dbErr(_ state: String, _ msg: String = "boom") -> DbError {
        DbError(kind: .semantic, message: msg, errorCode: nil, sqlState: state)
    }

    func test57014IsTimeoutNotConnection() {
        let e = dbErr("57014", "canceling statement due to statement timeout")
        XCTAssertFalse(ErrText.isConn(e))
        XCTAssertEqual(ErrText.sqlState(of: e), "57014")
        XCTAssertTrue(ErrText.isQueryCanceled(e))
        let text = ErrText.of(e)
        XCTAssertTrue(text.contains("超时"), "57014 应为超时文案: \(text)")
        XCTAssertFalse(text.contains("本地缓存"))
        XCTAssertFalse(text.contains("不可达"))
        // normalize 把 57014 归一为 QueryTimeoutError
        let n = ErrText.normalize(e)
        XCTAssertTrue(n is QueryTimeoutError)
        XCTAssertFalse(ErrText.isConn(n))
    }

    func test08xxxIsConnection() {
        for st in ["08000", "08001", "08003", "08006", "08P01"] {
            let e = dbErr(st, "server closed the connection unexpectedly")
            XCTAssertTrue(ErrText.isConn(e), "08xxx 应为连接级: \(st)")
            let text = ErrText.of(e)
            XCTAssertTrue(text.contains("与数据库通信中断"), "08xxx 文案: \(text)")
            // 其余摘要保留，不说本地缓存
            XCTAssertFalse(text.contains("本地缓存"))
        }
    }

    func testAuthAndCatalogAndSchemaErrors() {
        let cases: [(String, String)] = [
            ("28P01", "账号或密码错误"),
            ("28000", "账号或密码错误"),
            ("3D000", "库名不存在"),
            ("42P01", "表不存在"),
            ("42703", "未知列"),
            ("42601", "SQL 语法错误"),
        ]
        for (st, expect) in cases {
            let e = dbErr(st, "detail")
            XCTAssertFalse(ErrText.isConn(e), "\(st) 不应判为连接级")
            let text = ErrText.of(e)
            XCTAssertTrue(text.contains(expect), "\(st) 文案含 \(expect): \(text)")
            XCTAssertFalse(text.contains("本地缓存"))
        }
    }

    func testOtherSqlStateKeepsSummaryAndIsNotLocalCache() {
        let e = dbErr("25006", "cannot execute INSERT in a read-only transaction")
        XCTAssertFalse(ErrText.isConn(e))
        let text = ErrText.of(e)
        XCTAssertTrue(text.contains("25006"))
        XCTAssertTrue(text.contains("read-only"))
        XCTAssertFalse(text.contains("本地缓存"))
        XCTAssertFalse(text.contains("正在显示本地数据"))
    }

    func testNoNetworkAndTimeoutWordingNoLocalCache() {
        let t = ErrText.of(QueryTimeoutError(""))
        XCTAssertTrue(t.contains("超时"))
        XCTAssertFalse(t.contains("本地缓存"))
        let n = ErrText.of(NoNetworkError(""))
        XCTAssertEqual(n, "无网络连接")
        XCTAssertFalse(n.contains("本地缓存"))
        // 自定义 NoNetworkError 消息仍然透传
        XCTAssertEqual(ErrText.of(NoNetworkError("无网络连接")), "无网络连接")
    }

    func testIsConnKindsAndSpecialErrors() {
        XCTAssertFalse(ErrText.isConn(QueryTimeoutError("x")))
        XCTAssertFalse(ErrText.isConn(NoNetworkError("x")))
        XCTAssertFalse(ErrText.isConn(CancellationError()))
        XCTAssertFalse(ErrText.isConn(SemanticUnavailableError("x")))
        XCTAssertFalse(ErrText.isConn(DbError(kind: .semantic, message: "x")))
        XCTAssertTrue(ErrText.isConn(DbError(kind: .connection, message: "x")))
        XCTAssertFalse(ErrText.isConn(DbError(kind: .timeout, message: "x")))
        XCTAssertFalse(ErrText.isConn(DbError(kind: .noNetwork, message: "x")))
        // DbError 带 28P01 即使 kind=connection 也不应连接级（SQLSTATE 优先）
        XCTAssertFalse(ErrText.isConn(DbError(kind: .connection, message: "x", sqlState: "28P01")))
        // DbError 超时文案
        XCTAssertTrue(ErrText.of(DbError(kind: .timeout, message: "x")).contains("超时"))
    }

    func testConnFactoryConfigurationTLSDefaultAndTimeout() throws {
        let s = MySQLPoolSettings(host: "db.example.com", port: 5432, user: "u", pass: "", jdbDb: "javdb", shtDb: "sehuatang")
        let cfg = try ConnFactory.configuration("jdb", s)
        XCTAssertEqual(cfg.host, "db.example.com")
        XCTAssertEqual(cfg.port, 5432)
        // 默认 TLS 关闭
        XCTAssertFalse(cfg.tls.isAllowed)
        XCTAssertFalse(cfg.tls.isEnforced)
        XCTAssertNil(cfg.options.tlsServerName)
        // 不发送额外启动参数（不 SET）
        XCTAssertTrue(cfg.options.additionalStartupParameters.isEmpty)
        // connectTimeout 秒 → 毫秒
        XCTAssertEqual(cfg.options.connectTimeout, .milliseconds(8000))
        // 未知数据源仍类型化报错
        XCTAssertThrowsError(try ConnFactory.configuration("nope", s))
        // sht 映射到 shtDb（通过不公开的 database 属性不可读，改验证不抛错）
        XCTAssertNoThrow(try ConnFactory.configuration("sht", s))
    }
}
