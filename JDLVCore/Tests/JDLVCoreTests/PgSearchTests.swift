import Foundation
import XCTest
@testable import JDLVCore

/// T06 纯函数单测：LIKE/ILIKE 转义、布尔词项清洗/标题 AND 子句、编号前缀模板、SqlPolicy 匹配。
final class PgSearchTests: XCTestCase {

    func testPgLikeEscapeSpecialCharacters() {
        XCTAssertEqual(PgLike.escape("abc"), "abc")
        XCTAssertEqual(PgLike.escape("100%"), "100\\%")
        XCTAssertEqual(PgLike.escape("a_b"), "a\\_b")
        XCTAssertEqual(PgLike.escape("a\\b"), "a\\\\b")
        XCTAssertEqual(PgLike.escape("%_\\"), "\\%\\_\\\\")
        XCTAssertEqual(PgLike.contains("a%b_c"), "%a\\%b\\_c%")
        XCTAssertEqual(PgLike.prefix("abp"), "abp%")
        // SQL 不使用 ESCAPE 子句
        XCTAssertFalse(PgLike.escape("x%").contains("ESCAPE"))
    }

    func testTitleClauseTermsAreSafeAndAndConnected() {
        let (clause, params) = JdbSearch.pgTitleClause(["+SSIS", "OR", "a-b"])
        // safeTerms removes + and -, keeps alnum; "OR" is kept as ordinary keyword (no boolean operator injection)
        XCTAssertEqual(clause, "(m.title ILIKE ? OR m.origin_title ILIKE ?) AND (m.title ILIKE ? OR m.origin_title ILIKE ?) AND (m.title ILIKE ? OR m.origin_title ILIKE ?)")
        XCTAssertEqual(params.count, 6)
        XCTAssertEqual(params[0] as? SQLValue, .string("%SSIS%"))
        XCTAssertEqual(params[2] as? SQLValue, .string("%OR%"))
        XCTAssertEqual(params[4] as? SQLValue, .string("%ab%"))
        XCTAssertFalse(clause.contains("MATCH"))
        XCTAssertFalse(clause.contains("AGAINST"))
        XCTAssertFalse(clause.contains("ESCAPE"))
    }

    func testTitleClauseEmptyOrPunctuationOnlyIsNoMatch() {
        let (c1, p1) = JdbSearch.pgTitleClause([])
        XCTAssertEqual(c1, "1=0")
        XCTAssertTrue(p1.isEmpty)
        let (c2, p2) = JdbSearch.pgTitleClause(["%", "_", "!!!", "+"])
        XCTAssertEqual(c2, "1=0")
        XCTAssertTrue(p2.isEmpty)
    }

    func testTitleClauseEscapesWildcardCharacters() {
        // safeTerms strips non-letter/number (MySQL-style word cleaning); wildcard escaping itself is covered by PgLike tests
        let (clause, params) = JdbSearch.pgTitleClause(["50%_off"])
        XCTAssertTrue(clause.contains("m.title ILIKE ?"))
        XCTAssertEqual(params[0] as? SQLValue, .string("%50off%"))
        XCTAssertEqual(params[1] as? SQLValue, .string("%50off%"))
    }

    func testUnionAllUsesPgIlikeAndEscapesPrefix() {
        let (sql, params) = JdbSearch.unionAll(q: "ab%_")
        XCTAssertFalse(sql.uppercased().contains("MATCH"))
        XCTAssertFalse(sql.uppercased().contains("AGAINST"))
        XCTAssertFalse(sql.contains("ESCAPE"))
        XCTAssertTrue(sql.contains("m.number_norm LIKE upper(replace(?, '-', '')) || '%'"))
        XCTAssertTrue(sql.contains("m.title ILIKE ?"))
        // ab%_ after sanitize safeTerms: ab (wildcards stripped in title terms), while number prefix keeps escaped wildcards
        XCTAssertTrue(sql.contains("(m.title ILIKE ? OR m.origin_title ILIKE ?)"))
        XCTAssertEqual(params.first as? SQLValue, .string("ab\\%\\_%"))
        XCTAssertTrue((params.last as? SQLValue).map { if case .string(let s) = $0 { return s == "ab\\%\\_%" } else { return false } } ?? false)
    }

    func testSqlPolicyAcceptsNewPgSearchForms() {
        // number scope
        let n = "SELECT m.id FROM movies m WHERE m.number_norm LIKE upper(replace(?, '-', '')) || '%' ORDER BY m.number ASC NULLS LAST, m.id ASC NULLS LAST LIMIT ? OFFSET ?"
        XCTAssertNil(SqlPolicy.check("jdb", n))
        // title multi-term AND ILIKE
        let t = "SELECT m.id FROM movies m WHERE (m.title ILIKE ? OR m.origin_title ILIKE ?) AND (m.title ILIKE ? OR m.origin_title ILIKE ?) ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?"
        XCTAssertNil(SqlPolicy.check("jdb", t))
        // actor prefix ILIKE
        let a = "SELECT id FROM actors WHERE name ILIKE ? OR aliases ILIKE ? OR other_name ILIKE ? LIMIT 50"
        XCTAssertNil(SqlPolicy.check("jdb", a))
        // sht list ILIKE composite
        let s = "SELECT t.tid, t.title FROM threads t WHERE (t.title ILIKE ? OR t.\"type\" ILIKE ? OR t.board_name ILIKE ?) ORDER BY t.post_date DESC NULLS LAST, t.tid DESC NULLS LAST LIMIT ? OFFSET ?"
        XCTAssertNil(SqlPolicy.check("sht", s))
        // images ordinal limit
        let img = "SELECT url FROM thread_images WHERE tid = ? ORDER BY ordinal ASC NULLS LAST LIMIT 200"
        XCTAssertNil(SqlPolicy.check("sht", img))
    }
}
