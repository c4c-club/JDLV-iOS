import XCTest
import JDLVCore
@testable import JDLV

/// T13：PG 98t 列表/计数/导出 SQL 准入与主版 COALESCE 过滤（旧 sht_threads/派生表形态已移除）。
final class ShtFilterSqlTests: XCTestCase {
    private func check(_ which: String, _ sql: String) -> String? { SqlPolicy.check(which, sql) }
    private var mainFilter: String { "COALESCE(NULLIF(TRIM(t.board), ''), t.cat_name) = 'tc'" }

    func testListPageSqlWithCoalescePassesPolicy() {
        let sql = "SELECT t.tid, t.title, t.post_date FROM threads t WHERE \(mainFilter) " +
            "ORDER BY t.post_date DESC NULLS LAST, t.tid DESC NULLS LAST LIMIT ? OFFSET ?"
        XCTAssertNil(check("sht", sql), "COALESCE 主版过滤必须通过 sht.list.page 准入")
    }
    func testListCountSqlWithCoalescePassesPolicy() {
        let sql = "SELECT COUNT(*) FROM threads t WHERE \(mainFilter)"
        XCTAssertNil(check("sht", sql))
    }
    func testExportSqlWithCoalescePassesPolicy() {
        let sql = "SELECT t.tid, t.title, t.post_date, t.board_name FROM threads t " +
            "WHERE \(mainFilter) ORDER BY t.post_date DESC NULLS LAST, t.tid DESC NULLS LAST LIMIT ? OFFSET ?"
        XCTAssertNil(check("sht", sql))
    }
    func testMaterializedFacetsPassPolicy() {
        XCTAssertNil(check("sht", "SELECT board AS main, board_name AS name, c FROM facet_board ORDER BY c DESC NULLS LAST"))
        XCTAssertNil(check("sht", "SELECT cat_name AS name, c FROM facet_cat ORDER BY c DESC NULLS LAST"))
        XCTAssertNil(check("sht", "SELECT board_name AS sub, \"type\" AS name, c FROM facet_board_type ORDER BY c DESC NULLS LAST"))
        XCTAssertEqual(check("sht", "SELECT cat_name AS name, c FROM facet_cat ORDER BY c DESC"), "未登记 (未匹配任何模板)", "旧无 NULLS LAST 形态淘汰")
    }
}
