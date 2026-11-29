import Foundation
import XCTest
@testable import JDLVCore

/// ★ R8 新库适配回归：所有改动后/新增的远程 SQL 形态必须命中已登记模板（check == nil）。
/// SqlPolicy enforce 恒 true —— 这里任何一个断言失败都意味着运行时该 SQL 会被拒绝执行。
/// SQL 文本逐字取自调用点（JdbSearch / Q / ShtSearch / SemanticEngine），改 SQL 必同步改这里。
final class SqlPolicyFormsTests: XCTestCase {

    private func assertOk(_ sql: String, which: String = "jdb", _ note: String = "",
                          file: StaticString = #filePath, line: UInt = #line) {
        let v = SqlPolicy.check(which, sql)
        let detail = note.isEmpty ? "" : "\(note) :: "
        XCTAssertNil(v, "\(detail)SQL 未命中模板: \(v ?? "") :: \(sql)", file: file, line: line)
    }

    private func assertRejected(_ sql: String, which: String = "jdb", _ note: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        let v = SqlPolicy.check(which, sql)
        let detail = note.isEmpty ? "" : "\(note) :: "
        XCTAssertNotNil(v, "\(detail)旧形态应已被模板淘汰却仍合规 :: \(sql)", file: file, line: line)
    }

    // MARK: - R8 改动形态（新库）

    /// jdb.search.fts：新 FTS 列 (title, origin_title)（JdbSearch.titleSearch L476 逐字）。
    /// 注：旧 (title, number) 形态会被既有白名单 jdb.browse.list2（where .*）放行 ——
    /// 与 Android 基线一致，准入层不校验 WHERE 内列清单；防护在 DB 侧（新库 1191 → 兜底）。
    func testR8_jdbSearchFts_newColumnSet() {
        assertOk("SELECT m.id, m.number, m.title, m.release_date, m.score, m.duration, " +
            "m.magnets_count, m.want_watch_count, m.cover_url FROM movies m " +
            "WHERE MATCH(m.title, m.origin_title) AGAINST (? IN BOOLEAN MODE) " +
            "ORDER BY m.release_date DESC, m.id DESC LIMIT ? OFFSET ?")
    }

    /// jdb.count.fts（JdbSearch.count L624 逐字；旧形态由 jdb.count.filtered 吞掉，不做负例）
    func testR8_jdbCountFts_newColumnSet() {
        assertOk("SELECT COUNT(*) FROM movies m WHERE MATCH(m.title, m.origin_title) " +
            "AGAINST (? IN BOOLEAN MODE)")
    }

    /// jdb.search.all.union（JdbSearch.unionAll L552 逐字；LIMIT 字面量）
    func testR8_jdbSearchAllUnion_newColumnSet() {
        assertOk("SELECT id FROM ((SELECT m.id FROM movies m WHERE m.number LIKE ? " +
            "ORDER BY m.number LIMIT 400) UNION DISTINCT " +
            "(SELECT m.id FROM movies m WHERE MATCH(m.title, m.origin_title) " +
            "AGAINST (? IN BOOLEAN MODE) ORDER BY m.release_date DESC LIMIT 400) " +
            "UNION DISTINCT (SELECT m.id FROM movies m JOIN movie_actors ma ON ma.movie_id = m.id " +
            "JOIN actors a ON a.id = ma.actor_id WHERE a.name LIKE ? LIMIT 400)) u ORDER BY id LIMIT 1600")
        assertRejected("SELECT id FROM ((SELECT m.id FROM movies m WHERE m.number LIKE ? " +
            "ORDER BY m.number LIMIT 400) UNION DISTINCT (SELECT m.id FROM movies m " +
            "WHERE MATCH(m.title, m.number) AGAINST (? IN BOOLEAN MODE) ORDER BY m.release_date DESC " +
            "LIMIT 400) UNION DISTINCT (SELECT m.id FROM movies m JOIN movie_actors ma " +
            "ON ma.movie_id = m.id JOIN actors a ON a.id = ma.actor_id WHERE a.name LIKE ? " +
            "LIMIT 400)) u ORDER BY id LIMIT 1600", "旧列清单 UNION 已淘汰")
    }

    /// sht.detail.magnets：新库 magnets 无 name/size（Q.shtThreadRemote L1187 逐字，$tt 插值）
    func testR8_shtDetailMagnets_noNameSize() {
        assertOk("SELECT hash, first_seen, link FROM sht_magnets WHERE tid = ?", which: "sht")
        assertOk("SELECT hash, first_seen, link FROM magnets WHERE tid = ?", which: "sht")
        assertRejected("SELECT hash, name, size, first_seen, link FROM sht_magnets WHERE tid = ?",
                       which: "sht", "旧 name/size 形态已淘汰")
    }

    /// sht.export.magnets（Q.shtExport L1302 逐字；IN (?,?,...)）
    func testR8_shtExportMagnets_noSize() {
        assertOk("SELECT tid, hash FROM sht_magnets WHERE tid IN (?,?,?,?)", which: "sht")
        assertRejected("SELECT tid, hash, size FROM sht_magnets WHERE tid IN (?,?)",
                       which: "sht", "旧 size 形态已淘汰")
    }

    /// sht FTS 复合列（ShtSearch.list L167 / Q.shtExport L1269 逐字）。
    /// 注：sht.list.page/export.page 的 where .* 不校验 MATCH 列清单（与 Android 基线一致），
    /// 单列旧形态的防护在 DB 侧（新库报 1191 → ftsQueryOrNull 兜底），准入层不做负例。
    func testR8_shtFtsComposite() {
        assertOk("SELECT t.tid, t.title, t.post_date, t.board_name FROM sht_threads t " +
            "WHERE MATCH(t.title, t.`type`, t.board_name) AGAINST (? IN NATURAL LANGUAGE MODE) " +
            "ORDER BY t.post_date DESC LIMIT ? OFFSET ?", which: "sht")
        assertOk("SELECT tid, title, cat_name, board, board_name, type, post_date, " +
            "last_checked, magnet_count, article_words, paywalled, author FROM sht_threads t " +
            "WHERE MATCH(t.title, t.`type`, t.board_name) AGAINST (? IN NATURAL LANGUAGE MODE) " +
            "ORDER BY t.post_date DESC, t.tid DESC LIMIT ? OFFSET ?", which: "sht")
        assertOk("SELECT COUNT(*) FROM sht_threads t WHERE MATCH(t.title, t.`type`, t.board_name) " +
            "AGAINST (? IN NATURAL LANGUAGE MODE)", which: "sht")
        // ShtSearch.count() 独立 WHERE（无 t. 前缀风格，CI 实证过的漏改点）
        assertOk("SELECT COUNT(*) FROM sht_threads t WHERE (title LIKE ? OR `type` LIKE ?) " +
            "AND MATCH(title, `type`, board_name) AGAINST (? IN NATURAL LANGUAGE MODE)", which: "sht")
    }

    // MARK: - R8 新增榜单模板

    /// jdb.rank.lists（Q.rankLists 逐字）
    func testR8_rankLists() {
        assertOk("SELECT l.id, l.family, l.label, l.sort_order, COUNT(r.entity_id) items " +
            "FROM ranking_lists l LEFT JOIN ranking_current r ON r.list_id = l.id " +
            "WHERE l.enabled = 1 GROUP BY l.id, l.family, l.sort_order, l.label " +
            "ORDER BY l.sort_order")
    }

    /// jdb.rank.items.movies（Q.rankItems 影片分支逐字；cols 为 movieCols 运行时产物）
    func testR8_rankItemsMovies() {
        assertOk("SELECT r.`rank`, r.number AS r_number, r.title AS r_title, " +
            "m.id, m.number, m.title, m.release_date, m.score, m.duration, " +
            "m.magnets_count, m.want_watch_count, m.cover_url " +
            "FROM ranking_current r LEFT JOIN movies m ON m.id = r.entity_id " +
            "WHERE r.list_id = ? ORDER BY r.`rank` LIMIT ? OFFSET ?")
        assertOk("SELECT r.`rank`, r.number AS r_number, r.title AS r_title, " +
            "m.id, m.number, m.title FROM ranking_current r JOIN movies m ON m.id = r.entity_id " +
            "WHERE r.list_id = ? ORDER BY r.`rank` LIMIT ? OFFSET ?")
    }

    /// jdb.rank.items.actors（Q.rankItems 女优分支逐字）
    func testR8_rankItemsActors() {
        assertOk("SELECT r.`rank`, a.id, a.name, a.avatar_url, a.videos_count, a.name_zht, a.gender " +
            "FROM ranking_current r JOIN actors a ON a.id = r.entity_id " +
            "WHERE r.list_id = ? ORDER BY r.`rank` LIMIT ? OFFSET ?")
    }

    /// jdb.rank.count（Q.rankCount 逐字）
    func testR8_rankCount() {
        assertOk("SELECT COUNT(*) c FROM ranking_current WHERE list_id = ?")
    }

    /// sht.img.recipes（★ R9: ShtImgRecipes 加载器逐字）
    func testR9_shtImgRecipes() {
        assertOk("SELECT host, recipe_version, recipe_json FROM img_download_recipe", which: "sht")
    }

    // MARK: - 未受改动影响的代表形态（回归哨兵：改动不得误伤既有模板）

    func testR8_unchangedFormsStillPass() {
        // jdb 首页/浏览/详情（probe D1-D5 已实测新库可用）
        assertOk("SELECT m.id, m.title FROM movies m ORDER BY release_date DESC LIMIT ?")
        assertOk("SELECT m.id, m.title FROM movies m ORDER BY m.release_date DESC, m.id DESC " +
            "LIMIT ? OFFSET ?")
        assertOk("SELECT m.id, r.`rank` FROM rankings_top250 r JOIN movies m ON m.id = r.movie_id " +
            "ORDER BY r.`rank` LIMIT ?")
        assertOk("SELECT rid, `rank`, movie_id, number, movie_title, movie_score, " +
            "movie_thumb_url, user_name, score, likes_count, content, created_at " +
            "FROM hot_reviews WHERE period = ? AND period_key = ? ORDER BY `rank` LIMIT ? OFFSET ?")
        assertOk("SELECT id, name, avatar_url, videos_count FROM actors " +
            "WHERE (merged_into IS NULL OR merged_into = '') AND gender <> 1 " +
            "ORDER BY videos_count DESC LIMIT ? OFFSET ?")
        assertOk("SELECT hash, name, size, cnsub, hd, files_count, created_at " +
            "FROM magnets WHERE movie_id = ?", "jdb magnets 仍有 name/size（与 sht 不同）")
        // sht 详情主表/ed2k（name/size 仍在 thread_ed2k）
        assertOk("SELECT url, name, size, first_seen FROM sht_thread_ed2k WHERE tid = ?", which: "sht")
        assertOk("SELECT * FROM sht_threads WHERE tid = ?", which: "sht")
    }
}
