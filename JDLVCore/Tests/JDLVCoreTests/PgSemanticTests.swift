import XCTest
@testable import JDLVCore

/// T12：PG halfvec(384) HNSW 语义 SQL 构建与准入（纯函数；不连库）。
final class PgSemanticTests: XCTestCase {
    func testSqlHasHalfvecOnBothSidesAndPolicyAllows() {
        let q = "[" + Array(repeating: "0.125", count: 384).joined(separator: ",") + "]"
        let (sql, params) = Q.shtSemanticQuery(
            cols: "tid, title, post_date, board_name, type, magnet_count",
            threadsTable: "threads", embsTable: "thread_embs",
            main: "主版", cat: "副版", type: "类型", hasMagnet: true,
            vectorText: q, threshold: 0.1, cand: 3000, per: 20, page: 2)
        XCTAssertTrue(sql.contains("e.vec::halfvec(384) <=> CAST(? AS halfvec(384))"))
        XCTAssertTrue(sql.contains("ORDER BY e.vec::halfvec(384) <=> CAST(? AS halfvec(384)) ASC"))
        XCTAssertTrue(sql.contains("CAST(? AS halfvec(384))"))
        XCTAssertTrue(sql.contains("LIMIT ? OFFSET ?"))
        XCTAssertNil(SqlPolicy.check("sht", sql), "T12 semantic SQL 必须被 SqlPolicy 登记")
        // 参数顺序：score 的向量、nearest 的向量、main/cat/type、ORDER BY 向量、cand、threshold、per、offset
        XCTAssertEqual(params.count, 10)
        let qStringCount = params.reduce(0) { acc, v in
            if case .string(let s)? = v, s == q { return acc + 1 }
            return acc
        }
        XCTAssertEqual(qStringCount, 3)
    }

    func testSqlPolicyRejectsOldEmbTable() {
        XCTAssertNotNil(SqlPolicy.check("sht", "SELECT tid, emb FROM sht_thread_embs WHERE tid IN (?)"))
    }
}
