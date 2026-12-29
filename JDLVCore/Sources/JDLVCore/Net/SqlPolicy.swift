import Foundation

/// 远程 SQL 准入（对齐 Android core/net/SqlPolicy.kt）。
/// 所有发往远程 MySQL 的 SQL 必须能匹配到登记模板（首个完全匹配生效）。
/// 归一化：空白折叠 → trim → 小写；模板按小写书写；整串完全匹配。
public enum SqlPolicy {
    public static let TAG = "jdlv-sqlwarn"

    /// 未登记 SQL 拒绝执行（与 Android 一致：enforce 恒为 true，无 debug/release 分支）。
    /// R9/R7：收为私有常量 + 仅测试注入点 —— 运行期不可被随意改写（生产 SQL 准入不可绕过）。
    private static var _enforce = true

    /// 只读视图（guard_/check 使用）
    public static var enforce: Bool { _enforce }

    /// 仅测试可见注入点（Core 集成测试基建用例 / App 冒烟 fixture 准备）；
    /// Release 构建为 no-op，生产 SQL 准入恒开启。
    public static func setEnforceForTesting(_ v: Bool) {
        #if DEBUG
        _enforce = v
        #else
        _ = v
        #endif
    }

    public struct SqlPolicyViolation: Error, CustomStringConvertible {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    struct Entry {
        let id: String
        let pattern: NSRegularExpression
        let kind: String
        let note: String
    }

    static var entries: [Entry] = { build() }()

    private static let warnLock = NSLock()
    private static var lastWarn: [String: Int64] = [:]
    static let WARN_INTERVAL_MS: Int64 = 30_000

    /// 可注入日志（App 层用 os.Logger；Core 保持 Foundation-only）
    public static var logSink: ((String) -> Void)?

    /// Perf.sql 协议：空白折叠（不 trim 不转小写），超 120 字符截断 + "…"
    public static func perfSql(_ sql: String) -> String {
        let collapsed = sql.replacingOccurrences(
            of: "\\s+", with: " ", options: .regularExpression)
        if collapsed.count > 120 {
            return String(collapsed.prefix(120)) + "…"
        }
        return collapsed
    }

    /// 校验一条即将执行的远程 SQL。
    /// 返回 nil = 合规；否则违规原因（enforce 时同时抛出）。
    public static func check(_ which: String, _ sql: String) -> String? {
        let s = sql
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        for e in entries {
            let range = NSRange(s.startIndex..., in: s)
            if e.pattern.firstMatch(in: s, options: [], range: range) != nil {
                return e.kind == "legacy" ? "legacy·\(e.id): \(e.note)" : nil
            }
        }
        return "未登记 (未匹配任何模板)"
    }

    /// 执行前调用：违规 → 打 jdlv-sqlwarn（30s 去重）；enforce=true → 拒绝执行
    public static func guard_(_ which: String, _ sql: String) throws {
        guard let v = check(which, sql) else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let key = "\(which):\(v)"
        var shouldLog = false
        warnLock.lock()
        let last = lastWarn[key]
        if last == nil || now - last! > WARN_INTERVAL_MS {
            lastWarn[key] = now
            shouldLog = true
        }
        warnLock.unlock()
        if shouldLog {
            logSink?("[\(which)] \(v) :: \(perfSql(sql))")
        }
        if enforce {
            throw SqlPolicyViolation("[\(which)] \(v)")
        }
    }

    // MARK: - 模板编译

    private static func reg(_ id: String, _ pattern: String, _ kind: String, _ note: String)
        -> Entry {
        let anchored = "^(" + pattern + ")$"
        let re = try! NSRegularExpression(
            pattern: anchored,
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        return Entry(id: id, pattern: re, kind: kind, note: note)
    }

    private static func build() -> [Entry] {
        [
            // admin / probe
            reg("admin.ping", #"select 1"#, "probe", "连接探测"),
            reg("admin.schema", #"select relname as t from pg_class c join pg_namespace n on n\.oid = c\.relnamespace where n\.nspname = current_schema\(\) and c\.relkind in \('r','p','v','m'\) order by relname"#, "probe", "结构探测 (含物化视图)"),
            reg("admin.columns", #"select column_name as name from information_schema\.columns where table_schema = current_schema\(\) and table_name = \? order by ordinal_position"#, "probe", "列探测 (绑定表名)"),
            reg("admin.explain", #"explain select .*"#, "probe", "执行计划估算"),
            reg("admin.tablerows", #"select reltuples::bigint as table_rows from pg_class where relname = ('[^']*'|\?)"#, "probe", "PG 规划器行数估算 (随 ANALYZE 更新)"),
            reg("probe.shtimg", #"select url from (sht_)?thread_images where url like 'http%' limit 5"#, "probe", "镜像嗅探 (启动期一次, LIMIT 5)"),
            // jdb 首页
            reg("jdb.home.recent", #"select .* from movies m order by release_date desc limit 12"#, "idx", "idx_release"),
            reg("jdb.home.hot", #"select .* from movies m order by want_watch_count desc limit 12"#, "idx", "idx_want"),
            reg("jdb.home.top", #"select .* from rankings_top250 r join movies m on m\.id = r\.movie_id order by r\."rank" nulls last limit 12"#, "small", "top250 小表关联"),
            reg("jdb.home.recent2", #"select .* from movies m order by release_date desc limit \?"#, "idx", "首页最近更新 (per 参数化)"),
            reg("jdb.home.hot2", #"select .* from movies m order by want_watch_count desc limit \?"#, "idx", "首页最多想看 (per 参数化)"),
            reg("jdb.home.top2", #"select .* from rankings_top250 r join movies m on m\.id = r\.movie_id order by r\."rank" nulls last limit \?"#, "small", "首页 TOP250 (per 参数化)"),
            reg("jdb.top250.page", #"select .* from rankings_top250 r join movies m on m\.id = r\.movie_id( where m\.year = \?)? order by r\."rank" nulls last limit \? offset \?"#, "small", "TOP250 完整页 (年份筛选)"),
            reg("jdb.top250.count", #"select count\(\*\) c from rankings_top250 r join movies m on m\.id = r\.movie_id( where m\.year = \?)?"#, "small", "TOP250 计数 (年份筛选)"),
            reg("jdb.top250.years", #"select m\.year, count\(\*\) c from rankings_top250 r join movies m on m\.id = r\.movie_id group by m\.year order by m\.year desc nulls last"#, "small", "TOP250 年份分布"),
            // jdb 搜索
            reg("jdb.search.number", #"select .* from movies m where m\.number_norm like upper\(replace\(\?, '-', ''\)\) \|\| '%' order by m\.number asc nulls last(, m\.id asc nulls last)? limit \? offset \?"#, "idx", "T06: number_norm 前缀 (number_norm 生成列)"),
            // ★ R8: 新库 FTS 索引 ft_movies_title = (title, origin_title)；旧 (title, number) 已不存在 (1191)
            reg("jdb.search.fts", #"select .* from movies m where (m\.title ilike \? or m\.origin_title ilike \?)( and \(m\.title ilike \? or m\.origin_title ilike \?\))* order by .* limit \? offset \?"#, "idx", "T06: PG 默认标题多词 AND ILIKE (替代 FTS)"),
            reg("jdb.search.derived", #"select .* from \(select id from movies order by release_date desc nulls last(, id desc nulls last)? limit \d+\) k join movies m on m\.id = k\.id( where .*)? order by .* limit \? offset \?"#, "derived", "最近 N 部派生表内二次运算"),
            reg("jdb.search.actor.ids", #"select id from actors where name ilike \? or aliases ilike \? or other_name ilike \? limit \d+"#, "prefix", "T06: 女优名前缀 ILIKE（≤50 人）"),
            reg("jdb.search.actor.movies", #"select .* from movies m where m\.id in \(select movie_id from movie_actors where actor_id in \(.+\)\) order by .* limit \? offset \?"#, "idx", "idx_actor IN + PK 回表"),
            reg("jdb.search.tag.movies", #"select .* from movies m where m\.id in \(select movie_id from movie_tags where tag_id = \?\) order by .* limit \? offset \?"#, "idx", "idx_tag IN + PK 回表"),
            reg("jdb.search.all.union", #"select .* from \(\(select m\.id from movies m where m\.number_norm like upper\(replace\(\?, '-', ''\)\) \|\| '%' order by m\.number asc nulls last limit \d+\) union distinct \(select m\.id from movies m where .*\) union distinct \(select m\.id from movies m join movie_actors ma on ma\.movie_id = m\.id join actors a on a\.id = ma\.actor_id where a\.name ilike \? or a\.aliases ilike \? or a\.other_name ilike \? limit \d+\)\) u( order by id.*)?( limit \d+)?"#, "derived", "T06: 三路 UNION（番号前缀/标题 ILIKE/女优 ILIKE）"),
            reg("jdb.search.byids", #"select .* from movies m where m\.id in \(.+\) order by .* limit \? offset \?"#, "pk", "PK IN (≤1600) + 小集合排序"),
            // jdb 搜索/浏览 异步计数
            reg("jdb.count.number", #"select count\(\*\) from movies m where m\.number_norm like upper\(replace\(\?, '-', ''\)\) \|\| '%'"#, "count", "T06: 编号前缀计数（number_norm）"),
            reg("jdb.count.fts", #"select count\(\*\) from movies m where (m\.title ilike \? or m\.origin_title ilike \?)( and \(m\.title ilike \? or m\.origin_title ilike \?\))*"#, "count", "T06: PG 标题多词 AND ILIKE 计数"),
            reg("jdb.count.actor", #"select count\(\*\) from movies m where m\.id in \(select movie_id from movie_actors where actor_id in \(.+\)\)"#, "count", "idx_actor 计数"),
            reg("jdb.count.tag", #"select count\(\*\) from movies m where m\.id in \(select movie_id from movie_tags where tag_id = \?\)"#, "count", "idx_tag 计数"),
            reg("jdb.count.union", #"select count\(\*\) from \(.*union distinct.*\) u"#, "count", "UNION 归并计数"),
            reg("jdb.count.derived", #"with k as materialized \(select id from movies order by release_date desc nulls last(, id desc nulls last)? limit \d+\) select count\(\*\) from k join movies m on m\.id = k\.id( where .*)?"#, "count", "派生表内计数"),
            reg("jdb.count.month.derived", #"with k as materialized \(select id from movies order by release_date desc nulls last(, id desc nulls last)? limit \d+\) select count\(\*\) from k join movies m on m\.id = k\.id where .*substr\(m\.release_date, 6, 2\) = \?"#, "derived", "仅月计数与列表同派生窗口"),
            reg("jdb.count.filtered", #"select count\(\*\) from movies m where .*"#, "count", "异步计数 (走索引筛选; magnet 等无索引列可接受, 已延后)"),
            // jdb 浏览
            reg("jdb.browse.list", #"select .* from movies m( where .*)? order by (m\.release_date desc nulls last, m\.id desc nulls last|m\.want_watch_count desc nulls last, m\.id desc nulls last|m\.number asc nulls last, m\.id asc nulls last) limit \? offset \?"#, "idx", "索引列排序 + keyset/OFFSET≤5000"),
            reg("jdb.browse.derived", #"with k as materialized \(select id from movies order by release_date desc nulls last(, id desc nulls last)? limit \d+\) select .* from k join movies m on m\.id = k\.id( where .*)? order by .* limit \? offset \?"#, "derived", "无索引排序 → 派生表截断 5000"),
            reg("jdb.browse.list2", #"select .* from movies m( where .*)? order by (m\.(release_date|updated_at|score|want_watch_count|id)( asc| desc)?( nulls last)?(, m\.(reviews_count|id)( asc| desc)?( nulls last)?)*)+ limit \? offset \?"#, "idx", "白名单排序 × 正倒序 + keyset/OFFSET≤5000"),
            reg("jdb.browse.single.tagids", #"select .* from movies m where m\.id in \(select movie_id from movie_tags where tag_id in \(\?.*\)\) order by .* limit \? offset \?"#, "idx", "单体 tag_id IN (idx_tag)"),
            reg("jdb.browse.tagjoin", #"select .* from movie_tags t1( join movie_tags t[2-9] on t[2-9]\.movie_id = t1\.movie_id and t[2-9]\.tag_id = \?)* join movies m on m\.id = t1\.movie_id where .* order by .* limit \? offset \?"#, "idx", "T05: 仅标签筛选走 movie_tags t JOIN movies（多标签 t1/t2 自连接）"),
            reg("jdb.browse.withtags", #"select .* from movies m join movie_tags t1 on t1\.movie_id = m\.id( join movie_tags t[2-9] on t[2-9]\.movie_id = m\.id and t[2-9]\.tag_id = \?)* where .* order by .* limit \? offset \?"#, "idx", "T05: 标签+其它筛选普通 JOIN"),
            reg("jdb.actor.movies.rel", #"select .* from movie_actors a join movies m on m\.id = a\.movie_id where a\.actor_id = \? order by .* limit \? offset \?"#, "idx", "T05: 女优单独走 movie_actors a JOIN movies"),
            reg("jdb.actor.movies.sort", #"select .* from (movie_actors a join movies m on m\.id = a\.movie_id|movies m) where .* order by (m\.(release_date|updated_at|score|id|want_watch_count)( asc| desc)?( nulls last)?(, m\.(reviews_count|id)( asc| desc)?( nulls last)?)*)+ limit \? offset \?"#, "idx", "女优影片排序 × 正倒序 (含标签子查询)"),
            reg("jdb.actor.tags", #"select tag_id id, max\(tag_name\) name, count\(\*\) c from movie_tags where movie_id in \(select movie_id from movie_actors where actor_id = \?\) group by tag_id order by c desc nulls last, tag_id asc nulls last limit \d+"#, "idx", "女优影片标签聚合 (按 tag_id 去重)"),
            reg("jdb.actor.tags.page", #"select tag_id id, max\(tag_name\) name, count\(\*\) c from movie_tags where movie_id in \(select movie_id from movie_actors where actor_id = \?\) group by tag_id order by c desc nulls last, tag_id asc nulls last limit \? offset \?"#, "idx", "女优标签聚合分页 (按 tag_id 去重)"),
            reg("jdb.actor.tags.count", #"select count\(distinct tag_id\) c from movie_tags where movie_id in \(select movie_id from movie_actors where actor_id = \?\)"#, "idx", "女优标签总数 (DISTINCT idx_actor 路径)"),
            // 影子库预热
            reg("shadow.warm.jdb", #"select id, number, title, release_date, score, magnets_count, want_watch_count, cover_url, year, number_letter from movies m order by release_date desc nulls last, id desc nulls last limit \? offset \?"#, "idx", "idx_release 分批预热"),
            reg("shadow.warm.sht", #"select .* from (sht_)?threads order by tid desc nulls last limit \? offset \?"#, "idx", "PK 分批预热"),
            reg("shadow.warm.jdb2", #"select id, number, title, release_date, year, score, want_watch_count, magnets_count, number_letter from movies m order by release_date desc nulls last, id desc nulls last limit \? offset \?"#, "idx", "索引预热 (无 cover_url)"),
            // 预热引擎 v2
            reg("shadow.warm.movies.head", #"select .* from movies m order by m\.release_date desc nulls last, m\.id desc nulls last limit \d+"#, "idx", "v2 头部增量 1000 行 (idx_release)"),
            reg("shadow.warm.movies.tail", #"select .* from movies m where m\.release_date < \? order by m\.release_date desc nulls last, m\.id desc nulls last limit \?"#, "idx", "v2 尾段 keyset (idx_release)"),
            reg("shadow.warm.movies.same", #"select .* from movies m where m\.release_date = \? and m\.id < \? order by m\.id desc nulls last limit \?"#, "idx", "v2 同日余量 (同日最多 1392 部)"),
            reg("shadow.warm.movies.null.first", #"select .* from movies m where \(m\.release_date is null or m\.release_date = ''\) order by m\.id desc nulls last limit \?"#, "idx", "v2 无日期尾段首次 (id 序)"),
            reg("shadow.warm.movies.null.tail", #"select .* from movies m where \(m\.release_date is null or m\.release_date = ''\) and m\.id < \? order by m\.id desc nulls last limit \?"#, "idx", "v2 无日期尾段 keyset"),
            reg("shadow.warm.threads.first", #"select .* from (sht_)?threads order by tid desc nulls last limit \?"#, "idx", "v2 98t 首批 (PK 序)"),
            reg("shadow.warm.threads", #"select .* from (sht_)?threads where tid < \? order by tid desc nulls last limit \?"#, "idx", "v2 98t keyset (PK)"),
            reg("shadow.warm.actors", #"select .* from actors( where id < \?)? order by id desc nulls last limit \?"#, "idx", "v2 女优 keyset (PK)"),
            reg("shadow.warm.links", #"select movie_id, actor_id from movie_actors where movie_id in \(.+\)"#, "idx", "v2 出演关系批量 (PK 前缀 IN ≤500)"),
            reg("shadow.warm.tags", #"select movie_id, tag_id from movie_tags where movie_id in \(.+\)"#, "idx", "v3 标签关系批量 (PK 前缀 IN ≤500)"),
            // jdb 筛选数据
            reg("jdb.filters.years", #"select year, c from facet_year order by year desc nulls last limit \d+"#, "idx", "物化视图 facet_year (滞后到 refresh_facets)"),
            reg("jdb.filters.letters", #"select letter, c from facet_letter order by c desc nulls last limit \d+"#, "idx", "物化视图 facet_letter (滞后到 refresh_facets)"),
            reg("jdb.filters.makers", #"select maker_id as id, maker_name as name, c from facet_maker order by c desc nulls last limit \d+"#, "idx", "物化视图 facet_maker (滞后到 refresh_facets)"),
            // jdb 详情
            reg("jdb.movie.main", #"select .* from movies where id = \?"#, "pk", "movies PK"),
            reg("jdb.movie.tags", #"select tag_id, tag_name from movie_tags where movie_id = \?"#, "idx", "PK(movie_id,tag_id) 前缀"),
            reg("jdb.movie.actors", #"select actor_id, actor_name from movie_actors where movie_id = \?"#, "idx", "PK(movie_id,actor_id) 前缀"),
            reg("jdb.movie.magnets", #"select hash, name, size, cnsub, hd, files_count, created_at from magnets where movie_id = \?"#, "idx", "idx_mmovie"),
            reg("jdb.movie.previews", #"select url from movie_images where movie_id = \? and kind='preview'"#, "idx", "uq_mi 前缀"),
            // jdb 女优
            reg("jdb.actors.page", #"select .* from actors( where .*)? order by .* limit \? offset \?"#, "sort", "10 万行 filesort ~1.3s (已登记临时态, S3 影子库消除)"),
            reg("jdb.actors.count", #"select count\(\*\) from actors( where .*)?"#, "count", "异步计数 (merged_into 过滤 ~100ms)"),
            reg("jdb.actor.main", #"select \* from actors where id = \?"#, "pk", "actors PK"),
            reg("jdb.actor.count", #"select count\(\*\) from movie_actors where actor_id = \?"#, "idx", "idx_actor"),
            reg("jdb.actor.count.tagged", #"select count\(\*\) from movie_actors ma join movies m on m\.id = ma\.movie_id where ma\.actor_id = \? and m\.id in \(select movie_id from movie_tags where tag_id = \?\)"#, "idx", "女优影片计数 (含标签子查询)"),
            reg("jdb.actor.movies", #"select .* from movies m join movie_actors ma on ma\.movie_id = m\.id where ma\.actor_id = \? order by m\.release_date desc nulls last limit \? offset \?"#, "idx", "idx_actor + PK 回表"),
            // jdb 榜单（★ R8: 新库 ranking_lists / ranking_current 榜单族）
            reg("jdb.rank.lists", #"select l\.id, l\.family, l\.label, l\.sort_order, count\(r\.entity_id\) items from ranking_lists l left join ranking_current r on r\.list_id = l\.id where l\.enabled = 1 group by l\.id(, l\.family, l\.sort_order(, l\.label)?)? order by l\.sort_order"#, "small", "榜单目录 (46 行小表 + items 计数)"),
            reg("jdb.rank.items.movies", #"select r\."rank", .+ from ranking_current r (left join|join) movies m on m\.id = r\.entity_id where r\.list_id = \? order by r\."rank" nulls last(, m\.id desc nulls last)? limit \? offset \?"#, "small", "榜单影片条目 (denormalized number/title 兜底)"),
            reg("jdb.rank.items.actors", #"select r\."rank", .+ from ranking_current r join actors a on a\.id = r\.entity_id where r\.list_id = \? order by r\."rank" nulls last(, a\.id desc nulls last)? limit \? offset \?"#, "small", "榜单女优条目"),
            reg("jdb.rank.count", #"select count\(\*\) c from ranking_current where list_id = \?"#, "count", "榜单条目计数"),
            // sht 分类聚合
            reg("sht.cat.subs", #"select board as main, board_name as name, c from facet_board order by c desc nulls last"#, "idx", "物化视图 facet_board (滞后到 refresh_facets)"),
            reg("sht.cat.cats", #"select cat_name as name, c from facet_cat order by c desc nulls last"#, "idx", "物化视图 facet_cat (滞后到 refresh_facets)"),
            reg("sht.cat.types", #"select board_name as sub, \"type\" as name, c from facet_board_type order by c desc nulls last"#, "idx", "物化视图 facet_board_type (滞后到 refresh_facets)"),
            reg("sht.cat.total", #"select c from forum_stats where k = \?"#, "idx", "物化视图 forum_stats (threads/magnet 计数)"),
            // sht 列表/搜索
            reg("sht.list.page", #"select .* from (sht_)?threads t( where .*)? order by (t\.)?(post_date|last_checked) desc nulls last(, (t\.)?tid desc nulls last)? limit \? offset \?"#, "idx", "idx_date 索引序扫描+过滤 / FTS 后过滤"),
            reg("sht.list.derived", #"select .* from \(select tid from (sht_)?threads order by tid desc nulls last limit \d+\) k join (sht_)?threads t on t\.tid = k\.tid( where .*)? order by .* limit \? offset \?"#, "derived", "updated 排序/单字 → 最近 2 万帖窗口"),
            reg("sht.count.page", #"select count\(\*\) from (sht_)?threads t( where .*)?"#, "count", "异步计数"),
            reg("sht.count.derived", #"select count\(\*\) from \(select tid from (sht_)?threads order by tid desc nulls last limit \d+\) k join (sht_)?threads t on t\.tid = k\.tid( where .*)?"#, "count", "派生表内计数"),
            reg("sht.detail.main", #"select \* from (sht_)?threads where tid = \?"#, "pk", "threads PK"),
            // ★ R8: 新库 sht magnets 无 name/size 列 (hash,tid,first_seen,link)
            reg("sht.detail.magnets", #"select hash, first_seen, link from (sht_)?magnets where tid = \?"#, "idx", "magnets PK(tid) (R8 无 name/size)"),
            reg("sht.detail.ed2k", #"select url, name, size, first_seen from (sht_)?thread_ed2k where tid = \?"#, "idx", "ed2k PK(tid,url) 前缀"),
            reg("sht.detail.images", #"select url from (sht_)?thread_images where tid = \? order by ordinal asc nulls last limit \d+"#, "idx", "T06: images 按 ordinal 排序 LIMIT 200"),
            reg("sht.detail.videos", #"select url from (sht_)?thread_videos where tid = \?"#, "idx", "videos PK(tid,url) 前缀"),
            reg("sht.covers", #"select tid, min\(url\) url from (sht_)?thread_images where tid in \(.+\) group by tid"#, "idx", "PK(tid,url) 前缀 IN"),
            // sht 语义（T12: PG thread_embs.vec::halfvec(384) HNSW 直查；不再有旧本地 int8 两段式 SQL）
            reg("sht.sem.hnsw", #"with nearest as materialized \(select t\..+, .+ from (sht_)?thread_embs e join (sht_)?threads t on t\.tid = e\.tid( where .+)? order by e\.vec::halfvec\(384\) <=> cast\(\? as halfvec\(384\)\) asc limit \?\) select \*, score as sim, count\(\*\) over\(\) as total_hits from nearest where score >= \? order by distance asc, tid desc nulls last limit \? offset \?"#, "hnsw", "T12: pgvector halfvec HNSW 语义检索（当前查询向量嵌入）"),
            // ★ R9: 98t 图片下载配方快照（引擎 img_download_recipe 镜像, ≤2k 行）
            reg("sht.img.recipes", #"select host, recipe_version, recipe_json from img_download_recipe"#, "probe", "图片下载配方快照 (R9 引擎移植)"),
            // sht 导出
            reg("sht.export.page", #"select t\.tid, t\.title, t\.post_date, t\.board_name from (sht_)?threads t( where .*)? order by t\.post_date desc nulls last(, t\.tid desc nulls last)? limit \? offset \?"#, "idx", "MATCH/索引筛选 + LIMIT 分批"),
            reg("sht.export.magnets", #"select tid, hash from (sht_)?magnets where tid in \(.+\)"#, "idx", "PK(tid) IN (R8 无 size)"),
            reg("sht.export.ed2k", #"select tid, url, size from (sht_)?thread_ed2k where tid in \(.+\)"#, "idx", "PK 前缀 IN"),
            reg("sht.export.videos", #"select tid, url from (sht_)?thread_videos where tid in \(.+\)"#, "idx", "PK 前缀 IN"),
            // jdb 资讯/热评（小表）
            reg("jdb.articles.count", #"select count\(\*\) c from articles( where .*)?"#, "small", "articles ≈362 行"),
            reg("jdb.articles.page", #"select .* from articles( where .*)? order by released_at desc nulls last(, id desc nulls last)? limit \? offset \?"#, "small", "小表"),
            reg("jdb.article.main", #"select .* from articles where id = \?"#, "pk", "articles PK"),
            reg("jdb.article.cats", #"select category_id, category_name, count\(\*\) n from articles where category_id is not null group by category_id(, category_name)? order by n desc nulls last"#, "small", "小表聚合"),
            reg("jdb.article.movies", #"select am\.movie_id, .* from article_movies am where am\.article_id = \? order by am\.position"#, "small", "关联小表"),
            reg("jdb.article.ofmovie", #"select a\.id, .* from article_movies am join articles a on a\.id = am\.article_id where am\.movie_id = \? order by a\.released_at desc nulls last"#, "small", "关联小表"),
            reg("jdb.hotreview.keys", #"select period_key from hot_reviews where period = \? group by period_key order by period_key desc nulls last"#, "small", "hot_reviews ≈4.7k 行"),
            reg("jdb.hotreview.count", #"select count\(\*\) c from hot_reviews where period = \? and period_key = \?"#, "small", "小表"),
            reg("jdb.hotreview.page", #"select rid, "rank", .* from hot_reviews where period = \? and period_key = \? order by "rank" nulls last(, rid desc nulls last)? limit \? offset \?"#, "small", "小表"),
            // taxonomy
            reg("jdb.tax.makers", #"select (maker_id as id, maker_name as name, c from facet_maker|id, name, videos_count as c from makers) order by (c|videos_count) desc nulls last limit \d+"#, "small", "T04: facet_maker（or 回退 makers 索引表）"),
            reg("jdb.tax.codes", #"(select id, name, videos_count as c from letters order by videos_count desc nulls last limit \d+|select letter, c from facet_letter order by c desc nulls last limit \d+)"#, "small", "T04: letters 字头表（回退 facet_letter）"),
            reg("jdb.tax.tags", #"select tag_id as id, tag_name as name, c from facet_tag order by c desc nulls last limit \d+"#, "idx", "T04: 物化视图 facet_tag (滞后到 refresh_facets)"),
            reg("jdb.movie.covers", #"select id, cover_url from movies where id in \(.+\)"#, "pk", "PK IN 批量取封面 (影子库回填, ≤1000)"),
            // 图床自检取样
            reg("img.selftest.movie", #"select id, cover_url from movies order by release_date desc limit \d+"#, "probe", "图床自检取样 (索引序 30 条)"),
            reg("img.selftest.thread", #"select tid, url from (sht_)?thread_images order by tid desc limit \d+"#, "probe", "98t 图床自检取样 (PK 序 20 条)"),
            reg("img.selftest.article", #"select content_html from articles order by released_at desc limit \d+"#, "probe", "资讯正文图取样 (小表 5 条)"),
            reg("img.selftest.avatar", #"select id, avatar_url from actors order by videos_count desc limit \d+"#, "probe", "女优头像自检取样 (videos_count 序 30 条)"),
            // P5 精确搜索 / 女优性别 / 番号直达
            reg("jdb.search.exact.number", #"select .* from movies m where \(m\.number_norm = upper\(replace\(\?, '-', ''\)\) or m\.number_norm like upper\(replace\(\?, '-', ''\)\) \|\| '%'\) order by m\.release_date desc nulls last(, m\.id desc nulls last)? limit \? offset \?"#, "idx", "T06: number_norm 精确/前缀"),
            reg("jdb.actors.ids", #"select id, name(, gender)? from actors where id in \(.+\)"#, "pk", "PK IN 批量取女优 (性别)"),
            reg("jdb.actors.exact", #"select id from actors where name = \? limit \d+"#, "pk", "女优名精确匹配 (≤50 人)"),
            reg("jdb.movie.bynumber", #"select id, number(, title)? from movies where number = \? limit 1"#, "idx", "idx_movies_number 精确 (资讯正文番号直达)"),
        ]
    }
}
