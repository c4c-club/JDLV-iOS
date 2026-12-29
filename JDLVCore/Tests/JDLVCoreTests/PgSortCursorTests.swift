import Foundation
import XCTest
@testable import JDLVCore

/// T05 纯函数单测：PG NULLS LAST 排序、元组行比较 keyset、女优排序、标签/论坛远程排序常量。
final class PgSortCursorTests: XCTestCase {

    func testOrderOfDescAllKeysHaveNullsLastAndIdTiebreaker() {
        XCTAssertEqual(Q.orderOf("release_date", false), "m.release_date DESC NULLS LAST, m.id DESC NULLS LAST")
        XCTAssertEqual(Q.orderOf("want_watch_count", false), "m.want_watch_count DESC NULLS LAST, m.id DESC NULLS LAST")
        XCTAssertEqual(Q.orderOf("score", false), "m.score DESC NULLS LAST, m.reviews_count DESC NULLS LAST, m.id DESC NULLS LAST")
        XCTAssertEqual(Q.orderOf("id", true), "m.id ASC NULLS LAST")
    }

    func testOrderOfAscHasNullsLastConsistent() {
        XCTAssertEqual(Q.orderOf("release_date", true), "m.release_date ASC NULLS LAST, m.id ASC NULLS LAST")
        XCTAssertEqual(Q.orderOf("score", true), "m.score ASC NULLS LAST, m.reviews_count ASC NULLS LAST, m.id ASC NULLS LAST")
        // 未知 col 回退 release_date
        XCTAssertEqual(Q.orderOf("unknown", false), Q.orderOf("release_date", false))
    }

    func testKeysetRowComparisonDescNoRecursiveOr() {
        let k = Q.keysetClause(["release_date", "id"], false)
        XCTAssertEqual(k, "(m.release_date, m.id) < (?, ?)")
        XCTAssertFalse(k.contains(" OR "))
        XCTAssertEqual(k.components(separatedBy: "?").count - 1, 2, "每个键只绑定 1 次")
    }

    func testKeysetRowComparisonAscAndComposite() {
        XCTAssertEqual(Q.keysetClause(["score", "reviews_count", "id"], true),
                       "(m.score, m.reviews_count, m.id) > (?, ?, ?)")
        XCTAssertEqual(Q.keysetClause(["id"], false), "(m.id) < (?)")
    }

    func testNullAnchorDetection() {
        XCTAssertTrue(Q.isNullAnchor(["", "abc"], keys: ["release_date", "id"]))
        XCTAssertTrue(Q.isNullAnchor(["  ", "abc"], keys: ["release_date", "id"]))
        XCTAssertFalse(Q.isNullAnchor(["2024-01-01", "abc"], keys: ["release_date", "id"]))
        XCTAssertFalse(Q.isNullAnchor(nil, keys: ["release_date", "id"]))
        XCTAssertFalse(Q.isNullAnchor([], keys: ["release_date"]))
    }

    func testActorSortsAllDirectionsHaveNullsLast() {
        let sets: [Set<String>] = [["videos_count", "popularity", "name", "debut", "avg_score_all", "avg_score_solo"]]
        let sorts = Q.actorSorts(sets[0])
        for (k, v) in sorts {
            XCTAssertTrue(v.contains("NULLS LAST"), "actorSorts[\(k)] 须显式 NULLS LAST: \(v)")
        }
        XCTAssertTrue(sorts["videos"]?.contains("videos_count DESC NULLS LAST") ?? false)
        XCTAssertTrue(sorts["name"]?.contains("name ASC NULLS LAST") ?? false)
        XCTAssertTrue(sorts["debut"]?.contains("debut ASC NULLS LAST") ?? false)
        XCTAssertEqual(Q.actorSorts(["name"]).keys.sorted(), ["name", "videos"])
    }

    func testRemoteTagOrderConstants() {
        XCTAssertEqual(ActorTagSql.REMOTE_TAG_ORDER,
                       "ORDER BY c DESC NULLS LAST, tag_id ASC NULLS LAST")
    }
}
