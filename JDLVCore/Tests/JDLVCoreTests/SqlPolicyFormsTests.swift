import XCTest
@testable import JDLVCore

/// T13：PG 语法/政策门禁样例（替代旧 MySQL MATCH/AGAINST/反引号形态）。
final class SqlPolicyFormsTests: XCTestCase {
    private func assertOk(_ sql: String, which: String = "jdb", _ note: String = "") {
        XCTAssertNil(SqlPolicy.check(which, sql), note + ": " + sql)
    }
    private func assertRejected(_ sql: String, which: String = "jdb", _ note: String = "") {
        XCTAssertNotNil(SqlPolicy.check(which, sql), note + ": " + sql)
    }

    func testPgQuotedIdentifiersNullsLastAndPgClassProbes() {
        assertOk("SELECT id, name AS name FROM actors WHERE gender = 'f' ORDER BY videos_count DESC NULLS LAST, id DESC NULLS LAST LIMIT ? OFFSET ?")
        assertOk("SELECT rid, \"rank\", movie_id FROM hot_reviews WHERE period = ? AND period_key = ? ORDER BY \"rank\" NULLS LAST, rid DESC NULLS LAST LIMIT ? OFFSET ?")
        assertOk("SELECT relname AS t FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = current_schema() AND c.relkind IN ('r','p','v','m') ORDER BY relname")
        assertOk("SELECT column_name AS name FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = ? ORDER BY ordinal_position")
    }

    func testMaterializedFacetViewsAndRecipes() {
        assertOk("SELECT board AS main, board_name AS name, c FROM facet_board ORDER BY c DESC NULLS LAST", which: "sht")
        assertOk("SELECT cat_name AS name, c FROM facet_cat ORDER BY c DESC NULLS LAST", which: "sht")
        assertOk("SELECT board_name AS sub, \"type\" AS name, c FROM facet_board_type ORDER BY c DESC NULLS LAST", which: "sht")
        assertOk("SELECT c FROM forum_stats WHERE k = ?", which: "sht")
        assertOk("SELECT host, recipe_version, recipe_json FROM img_download_recipe", which: "sht")
    }

    func testLikeAndShtListAndSemantic() {
        assertOk("SELECT m.id, m.number, m.title FROM movies m WHERE m.title ILIKE ? ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?")
        assertOk("SELECT t.tid, t.title, t.post_date, t.board_name FROM threads t WHERE (t.title ILIKE ? OR t.\"type\" ILIKE ? OR t.board_name ILIKE ?) ORDER BY t.post_date DESC NULLS LAST, t.tid DESC NULLS LAST LIMIT ? OFFSET ?", which: "sht")
        assertOk("SELECT * FROM threads WHERE tid = ?", which: "sht")
        let q = "[" + Array(repeating: "0.125", count: 384).joined(separator: ",") + "]"
        let sem = Q.shtSemanticQuery(cols: "tid, title, type", threadsTable: "threads", embsTable: "thread_embs", main: "", cat: "", type: "", hasMagnet: true, vectorText: q, threshold: 0.1, cand: 3000, per: 20, page: 1)
        assertOk(sem.sql, which: "sht", "halfvec HNSW")
        XCTAssertTrue(sem.sql.contains("::halfvec(384)"))
        XCTAssertTrue(sem.sql.contains("<=>"))
    }

    func testRejectsLegacyMysqlAndOldEmbQueries() {
        assertRejected("SELECT m.id FROM movies m WHERE MATCH(m.title) AGAINST (? IN BOOLEAN MODE)")
        assertRejected("SELECT TABLE_ROWS FROM information_schema.TABLES")
        assertRejected("SELECT tid, emb FROM sht_thread_embs WHERE tid IN (?)", which: "sht")
    }
}
