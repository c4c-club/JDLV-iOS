import Foundation

/// 女优×标签筛选的 SQL 口径（count 与 items 完全同口径）。
public enum ActorTagSql {
    public static let COUNT_PLAIN =
        "SELECT COUNT(*) FROM movie_actors WHERE actor_id = ?"

    public static let COUNT_TAGGED =
        "SELECT COUNT(*) FROM movie_actors ma " +
        "JOIN movies m ON m.id = ma.movie_id " +
        "WHERE ma.actor_id = ? AND m.id IN " +
        "(SELECT movie_id FROM movie_tags WHERE tag_id = ?)"

    /// 远程标签聚合固定 tiebreaker：按 tag_id 唯一分组后升序（tag_name 有历史变体，不能作分组键）。
    public static let REMOTE_TAG_ORDER = "ORDER BY c DESC NULLS LAST, tag_id ASC NULLS LAST"

    public static func remoteCount(tagged: Bool) -> String {
        tagged ? COUNT_TAGGED : COUNT_PLAIN
    }

    public static func remoteParams(_ mainId: String, _ tagId: String) -> [String] {
        tagId.isEmpty ? [mainId] : [mainId, tagId]
    }
}
