import Foundation

// JdbSearch —— jdb 搜索路由（移植自 Android JDLV-Mobile）。
//
// Android 源文件: app/src/main/java/com/jdlv/mobile/core/search/JdbSearch.kt（429 行, S2 2026-10-30）
// 提取对照: docs/_extract/03_search_math.md §1（全分支 + SQL 逐字）/ §12（外部依赖签名）/ §13（口径速查）,
//           docs/_extract/02_q_db.md §0（JRow 助手语义）。SQL / 文案 / 常量逐字。
//
// 形态全部走已有索引, 禁止前导通配直发远程:
//  - number / letter → `number LIKE 'abp%'` 前缀 (idx_movies_number), 按 number 序
//    (字头筛选与番号搜索统一到这一条路; letter 不再触碰无索引的 number_letter 列)
//  - title / all ≥2 字词 → MATCH(m.title, m.origin_title) AGAINST(BOOLEAN)
//    (★ R8 新库 ft_movies_title；旧 (title, number) 索引已删);
//    结果为空时兜底"最近 5000 部派生表内 LIKE"(覆盖中文 0 命中的情况)
//  - actor → 先 actors 三列 LIKE 'x%' 前缀 (≤50 人), 再 idx_actor IN 取影片
//  - tag → 仅 tag_id 数字 (idx_tag); 文本 tag 先反查 id, 反查不到返回空
//    (绝不放任 tag_name = ? 全表扫 movie_tags 464 万行)
//  - all → 三路 UNION DISTINCT 归并 (每路 ≤400, 总 ≤1600), SQL 层去重排序
//  - COUNT 不是同步前置 (铁律 6): [search] 只取页数据; [count] 由 VM 在结果渲染后异步调用。
//
// 外部依赖契约（引用其他文件/后续阶段提供的符号, 本文件不定义实现）:
//  - Db.query / Db.scalar               —— Data/Db.swift（async throws）
//  - Q.movieCols(prefix: = "m") async   —— Data/Q.swift（B.1; 非 throws）
//  - Q.tagIdByName(_:) -> String?       —— Data/Taxonomy.swift（extension Q, B.2; 纯本地同步）
//  - T07：本机影子库/本地索引已移除，检索只走 PG 远程查询。
//  - Perf 未落地 → perfSink 注入; tag/note 文案逐字（"db.fts" / "TIMEOUT 3000ms b=…"）。
//
// 与 Data/Q.swift 末尾"搜索委托"块约定的委托签名一致（Kotlin 标签逐参对应）:
//   JdbSearch.search(q:scope:page:per:mode:) async throws -> JdbSearch.Page
//   JdbSearch.count(q:scope:) async throws -> Int64（名义 throws; 内部 catch → -1）
//   JdbSearch.tagId(t:) -> String?（同步）
//   JdbSearch.words(q:) / looksLikeNumber(q:) / normalizeNumber(q:)（同步）

public enum JdbSearch {

    // MARK: - 常量（§1.2 逐项）

    /// 派生表窗口（最近 5000 部）; 同时是跳页 OFFSET 上限
    private static let DERIVED_LIMIT = 5000

    /// 女优 id 命中上限
    private static let ACTOR_IDS_LIMIT = 50

    /// ★ S12-P1: 远程 FTS 统一超时 (超时不再无限等, UI 提示)
    private static let FTS_TIMEOUT_MS: Int64 = 3000

    /// 超时文案原文
    private static let FTS_TIMEOUT_NOTE = "远程检索超时 (3s)"

    /// ★ P5.4 (2026-10-31): 输入是否形如番号 (ABP-123 / abp123 / FC2-PPV-…)。
    /// 归一: 去 -/_ → 小写。精确模式用 `number = ? OR number LIKE 'abp-%'` 前缀形态
    /// (走 idx_movies_number, 绝不 %x%)。
    private static let NUMBER_RE = try! NSRegularExpression(
        pattern: "^[A-Za-z]{2,10}[-_]?[0-9]{2,6}$")

    /// Perf 桥（Android com.jdlv.mobile.core.net.Perf.mark(tag, note);
    /// iOS Perf 未落地, App 层注入 os.Logger 桥; nil = 静默）
    public static var perfSink: ((_ tag: String, _ note: String) -> Void)?

    // MARK: - 结果页

    /// 搜索结果页: total=-1 表示总数未知(由 count() 异步补充)
    /// ★ S14-P9 (B26/L3): served 结构化来源标注 ("local"/"remote") —— UI 不再用
    /// offlineNote 文本匹配判定来源。
    public struct Page {
        public let items: [Row]
        public let page: Int
        /// true: 总数走估算/延后
        public let approx: Bool
        /// 非空: 结果被派生表截断(如"最近 5000 部内"), UI 提示用
        public let derived: String?
        public let served: String

        public init(items: [Row], page: Int, approx: Bool,
                    derived: String? = nil, served: String = "remote") {
            self.items = items
            self.page = page
            self.approx = approx
            self.derived = derived
            self.served = served
        }
    }

    // MARK: - 关键词整形（§1.4 逐字）

    /// 关键词 → 逻辑词列表 (去空格/全角空格, 最多 8 个)
    public static func words(q: String) -> [String] {
        let parts = q
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .components(separatedBy: " ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(parts.prefix(8))
    }

    /// T06：把用户关键词拆为安全词项（只保留字母/ASCII 数字，去掉 MySQL Boolean 的 + - OR 等符号）。
    /// 远程 PG 不使用 MySQL MATCH...BOOLEAN MODE；title/all 默认按 AND 连接各词，每词在 title/origin_title 多列 ILIKE 包含。
    /// ShtSearch.words 已有相同过滤但保留了单字；这里保留多词顺序，最多 8 词。
    private static func safeTerms(_ ws: [String]) -> [String] {
        ws.compactMap { w -> String? in
            let core = w.filter { $0.isLetter || ($0.isASCII && $0.isNumber) }
            return core.isEmpty ? nil : core
        }
    }

    /// T06：title/origin_title 多词 AND ILIKE 子句（统一使用 PgLike.contains 转义 %/_/\，SQL 内不写 ESCAPE）。
    /// 空词列表 → "1=0"（0 命中）。
    static func pgTitleClause(_ terms: [String], prefix: String = "m.") -> (String, [SQLValue?]) {
        let safe = safeTerms(terms)
        if safe.isEmpty { return ("1=0", []) }
        var parts: [String] = []
        var params: [SQLValue?] = []
        for w in safe {
            parts.append("(\(prefix)title ILIKE ? OR \(prefix)origin_title ILIKE ?)")
            let pat = PgLike.contains(w)
            params.append(.string(pat))
            params.append(.string(pat))
        }
        return (parts.joined(separator: " AND "), params)
    }

    /// T06：女优三列前缀 ILIKE 条件及参数（供 search/count 共用）。
    private static func pgActorPrefixClause(_ q: String) -> (String, [SQLValue?]) {
        let p = PgLike.prefix(q)
        return ("name ILIKE ? OR aliases ILIKE ? OR other_name ILIKE ?",
                [.string(p), .string(p), .string(p)])
    }

    /// tag 文本 → tag_id (assets/tags_index.json 反查; 数字原样返回)
    /// 找不到 → nil (调用方返回空, 不扫 movie_tags)
    public static func tagId(t: String) -> String? {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if s.allSatisfy({ $0.isASCII && $0.isNumber }) { return s }
        return Q.tagIdByName(s)
    }

    // MARK: - 番号判定 / 归一（§1.5 逐字）

    public static func looksLikeNumber(q: String) -> Bool {
        let s = q.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(s.startIndex..., in: s)
        return NUMBER_RE.firstMatch(in: s, options: [], range: range) != nil
    }

    public static func normalizeNumber(q: String) -> String {
        q.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .lowercased()
    }

    // MARK: - 搜索路由（§1.9 逐字）

    public static func search(
        q: String, scope: String, page: Int, per: Int, mode: String = "fuzzy"
    ) async throws -> Page {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return Page(items: [], page: page, approx: true)
        }
        let offset = (page - 1) * per
        if offset > DERIVED_LIMIT {
            // 跳页上限与派生表截断同量级, 更深请用连续浏览
            return Page(items: [], page: page, approx: true,
                        derived: "跳页过深 (仅支持前 \(DERIVED_LIMIT / per) 页), 请用滚动加载")
        }
        let cols = await Q.movieCols()
        let lower = query.lowercased()
        let exact = mode == "exact"
        switch scope {
        case "number", "letter":
            // T06：字头/番号统一走生成列 number_norm（PG 大写去连字符）；ILIKE/前缀参数经 PgLike 转义（不写 ESCAPE）
            if exact && looksLikeNumber(q: query) {
                return try await exactNumber(cols, query, page, per, offset)
            }
            let p = PgLike.prefix(lower)
            let rows = try await Db.query(
                "jdb",
                "SELECT \(cols) FROM movies m WHERE m.number_norm LIKE upper(replace(?, '-', '')) || '%' " +
                    "ORDER BY m.number ASC NULLS LAST, m.id ASC NULLS LAST LIMIT ? OFFSET ?",
                [.string(p), .int(Int64(per)), .int(Int64(offset))])
            return Page(items: rows, page: page, approx: true)

        case "title":
            return exact
                ? try await exactTitle(cols, query, page, per, offset)
                : try await titleSearch(cols, words(q: query), page, per, offset)

        case "actor":
            return exact
                ? try await exactActor(cols, query, page, per, offset)
                : try await actorSearch(cols, query, page, per, offset)

        case "tag":
            guard let tid = tagId(t: query) else {
                return Page(items: [], page: page, approx: true)
            }
            let rows = try await Db.query(
                "jdb",
                "SELECT \(cols) FROM movies m WHERE m.id IN " +
                    "(SELECT movie_id FROM movie_tags WHERE tag_id = ?) " +
                    "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
                [.string(tid), .int(Int64(per)), .int(Int64(offset))])
            return Page(items: rows, page: page, approx: true)

        case "series":
            // ★ P5.2
            return try await seriesSearch(cols, query, page, per, offset, exact)

        default:
            return exact
                ? try await exactAll(cols, query, page, per, offset)
                : try await allSearch(cols, query, page, per, offset)
        }
    }

    // MARK: - 精确族（§1.10 逐字）

    /// ★ 精确 + 番号: `number = ? OR number LIKE '字头%'` (idx_movies_number 前缀)。
    /// 归一串作精确值 (兼容两种分隔符存储); LIKE 用"字头%"前缀形态 (abp% 同时命中
    /// abp-123 / abp123 / abp-1…), 保持前缀, 绝不 %x%。
    private static func exactNumber(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        // T06：number_norm（生成列，大写去连字符）精确/前缀；LIKE 输入先经 PgLike.escape 再 upper/replace。
        let raw = q.trimmingCharacters(in: .whitespacesAndNewlines)
        let esc = PgLike.escape(raw)
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM movies m WHERE (m.number_norm = upper(replace(?, '-', '')) OR m.number_norm LIKE upper(replace(?, '-', '')) || '%') " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            [.string(raw), .string(esc), .int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true, derived: "精确匹配 · 番号/前缀")
    }

    /// ★ 精确 + 标题: 派生窗口 (最近 5000 部) 内 `title LIKE '%q%'` (含 % 但窗口内)
    private static func exactTitle(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        // T06：默认路径 PG ILIKE（不用 MySQL FTS）；用户输入转义通配符
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM movies m WHERE m.title ILIKE ? " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            [.string(PgLike.contains(q)), .int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true,
                    derived: "精确匹配 · 标题包含")
    }

    /// ★ 精确 + 女优: `name = ?` 精确 (≤50 人) → idx_actor 回表
    private static func exactActor(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        let rows0 = try await Db.query(
            "jdb", "SELECT id FROM actors WHERE name = ? LIMIT \(ACTOR_IDS_LIMIT)",
            [.string(q)])
        let ids = rows0.compactMap { r -> String? in
            r.isNull("id") ? nil : r.s("id")
        }
        if ids.isEmpty {
            return Page(items: [], page: page, approx: true)
        }
        let ph = ids.map { _ in "?" }.joined(separator: ",")
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM movies m WHERE m.id IN " +
                "(SELECT movie_id FROM movie_actors WHERE actor_id IN (\(ph))) " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            svals(ids) + [.int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true)
    }

    /// ★ 精确 + 综合: 番号形态走番号精确; 否则按 女优精确 → 标题精确 依次尝试
    private static func exactAll(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        if looksLikeNumber(q: q) {
            return try await exactNumber(cols, q, page, per, offset)
        }
        let byActor = try await exactActor(cols, q, page, per, offset)
        if !byActor.items.isEmpty {
            return byActor
        }
        return try await exactTitle(cols, q, page, per, offset)
    }

    // MARK: - 系列（§1.11 ★ P5.2）

    /// ★ 系列 (范围 chips): 无索引列 → 派生窗口内 series_name 匹配 (模板已登记)
    private static func seriesSearch(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int,
        _ exact: Bool
    ) async throws -> Page {
        let cond = exact ? "m.series_name = ?" : "m.series_name ILIKE ?"
        let param = exact ? q : PgLike.contains(q)
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM (SELECT id FROM movies ORDER BY release_date DESC NULLS LAST, id DESC NULLS LAST LIMIT \(DERIVED_LIMIT)) k " +
                "JOIN movies m ON m.id = k.id WHERE \(cond) " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            [.string(param), .int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true,
                    derived: "已限定最近 \(DERIVED_LIMIT) 部内系列匹配")
    }

    // MARK: - FTS 主路 + 派生兜底（§1.12 逐字）

    /// T06：标题搜索改 PG 默认路径 —— 多词 AND，每词在 m.title / m.origin_title 上 ILIKE 包含。
    /// 不再使用 MySQL MATCH...BOOLEAN MODE / FTS 超时竞速；保留原 Page 结构，derived 说明 PG LIKE 路径。
    private static func titleSearch(
        _ cols: String, _ ws: [String], _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        let (clause, params) = pgTitleClause(ws)
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM movies m WHERE \(clause) " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            params + [.int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true)
    }

    // MARK: - 女优（§1.13 逐字）

    /// 女优: name/aliases/other_name 前缀 → idx_actor IN (走 PK 回表)
    private static func actorSearch(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        let (actorWhere, actorParams) = pgActorPrefixClause(q)
        let rows0 = try await Db.query(
            "jdb",
            "SELECT id FROM actors WHERE \(actorWhere) " +
                "LIMIT \(ACTOR_IDS_LIMIT)",
            actorParams)
        let ids = rows0.compactMap { r -> String? in
            r.isNull("id") ? nil : r.s("id")
        }
        if ids.isEmpty {
            return Page(items: [], page: page, approx: true)
        }
        let ph = ids.map { _ in "?" }.joined(separator: ",")
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM movies m WHERE m.id IN " +
                "(SELECT movie_id FROM movie_actors WHERE actor_id IN (\(ph))) " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            svals(ids) + [.int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true)
    }

    // MARK: - 综合（§1.14 三路 UNION 逐字）

    /// T06：综合搜索三路 UNION（PG）：番号前缀（number_norm）、标题多词 AND ILIKE、女优名前缀 ILIKE。
    /// 每路 ≤400，外层去重排序按 id（≤1600）。返回 (SQL, 参数)；参数仅由参数化词项和转义后的前缀组成。
    static func unionAll(q: String) -> (String, [SQLValue?]) {
        let numberPat = PgLike.prefix(q.lowercased())
        let terms = safeTerms(words(q: q))
        var titleParts: [String] = []
        var titleParams: [SQLValue?] = []
        for w in terms {
            titleParts.append("(m.title ILIKE ? OR m.origin_title ILIKE ?)")
            let pat = PgLike.contains(w)
            titleParams.append(.string(pat))
            titleParams.append(.string(pat))
        }
        let titleWhere = titleParts.isEmpty ? "1=0" : titleParts.joined(separator: " AND ")
        let actorPat = PgLike.prefix(q)
        let sql = "(SELECT m.id FROM movies m WHERE m.number_norm LIKE upper(replace(?, '-', '')) || '%' ORDER BY m.number ASC NULLS LAST LIMIT 400) " +
            "UNION DISTINCT " +
            "(SELECT m.id FROM movies m WHERE \(titleWhere) " +
            "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT 400) " +
            "UNION DISTINCT " +
            "(SELECT m.id FROM movies m JOIN movie_actors ma ON ma.movie_id = m.id " +
            "JOIN actors a ON a.id = ma.actor_id WHERE a.name ILIKE ? OR a.aliases ILIKE ? OR a.other_name ILIKE ? LIMIT 400)"
        let params: [SQLValue?] = [.string(numberPat)]
            + titleParams
            + [.string(actorPat), .string(actorPat), .string(actorPat)]
        return (sql, params)
    }

    /// 综合: 三路 UNION DISTINCT 归并 (每路 ≤400), SQL 层去重 + 统一按时间排序。
    private static func allSearch(
        _ cols: String, _ q: String, _ page: Int, _ per: Int, _ offset: Int
    ) async throws -> Page {
        let (union, unionParams) = unionAll(q: q)
        let ids = try await Db.query(
            "jdb",
            "SELECT id FROM (\(union)) u ORDER BY id ASC NULLS LAST LIMIT 1600",
            unionParams)
        if ids.isEmpty {
            return Page(items: [], page: page, approx: true, derived: "无结果")
        }
        let idList = ids.map { $0.s("id") }
        return try await pagedByIds(cols, idList, page, per, offset, nil)
    }

    /// id 集合 → 按时间排序分页 (IN 走 PK; 集合 ≤1600)
    private static func pagedByIds(
        _ cols: String, _ ids: [String], _ page: Int, _ per: Int, _ offset: Int,
        _ derived: String?
    ) async throws -> Page {
        let ph = ids.map { _ in "?" }.joined(separator: ",")
        let rows = try await Db.query(
            "jdb",
            "SELECT \(cols) FROM movies m WHERE m.id IN (\(ph)) " +
                "ORDER BY m.release_date DESC NULLS LAST, m.id DESC NULLS LAST LIMIT ? OFFSET ?",
            svals(ids) + [.int(Int64(per)), .int(Int64(offset))])
        return Page(items: rows, page: page, approx: true, derived: derived)
    }

    // MARK: - 异步计数（§1.15 逐字; VM 渲染结果后调用）

    /// 精确 COUNT, 与 [search] 同构 (UNION/前缀/FTS 全部走索引)。
    /// 失败 -1（计数失败不阻塞, UI 显示"已加载 N 条"）; 空查询 → 0。
    /// throws 为名义声明（对齐 Q.searchCount 委托签名; 实际全部内吞 → -1, 绝不上抛）。
    public static func count(q: String, scope: String) async throws -> Int64 {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return 0 }
        let lower = query.lowercased()
        do {
            switch scope {
            case "number", "letter":
                return try await Db.scalar(
                    "jdb",
                    "SELECT COUNT(*) FROM movies m WHERE m.number_norm LIKE upper(replace(?, '-', '')) || '%'",
                    [.string(PgLike.prefix(lower))])

            case "title":
                let (clause, params) = pgTitleClause(words(q: query))
                return try await Db.scalar(
                    "jdb",
                    "SELECT COUNT(*) FROM movies m WHERE \(clause)",
                    params)

            case "actor":
                let (actorWhere, params) = pgActorPrefixClause(query)
                let rows0 = try await Db.query(
                    "jdb",
                    "SELECT id FROM actors WHERE \(actorWhere) LIMIT \(ACTOR_IDS_LIMIT)",
                    params)
                let ids = rows0.compactMap { r -> String? in
                    r.isNull("id") ? nil : r.s("id")
                }
                if ids.isEmpty { return 0 }
                let ph = ids.map { _ in "?" }.joined(separator: ",")
                return try await Db.scalar(
                    "jdb",
                    "SELECT COUNT(*) FROM movies m WHERE m.id IN " +
                        "(SELECT movie_id FROM movie_actors WHERE actor_id IN (\(ph)))",
                    svals(ids))

            case "tag":
                guard let tid = tagId(t: query) else { return 0 }
                return try await Db.scalar(
                    "jdb",
                    "SELECT COUNT(*) FROM movies m WHERE m.id IN " +
                        "(SELECT movie_id FROM movie_tags WHERE tag_id = ?)",
                    [.string(tid)])

            default:
                let (union, params) = unionAll(q: query)
                return try await Db.scalar(
                    "jdb",
                    "SELECT COUNT(*) FROM (\(union)) u",
                    params)
            }
        } catch {
            return -1   // 计数失败不阻塞, UI 显示"已加载 N 条"
        }
    }

    // MARK: - FTS 3s 超时（withTimeoutOrNull 等价）

    /// FTS 竞速结果
    private enum FtsRaceOutcome {
        case rows([Row])
        case timedOut
    }

    /// Android `kotlinx.coroutines.withTimeoutOrNull(FTS_TIMEOUT_MS) { Db.query(...) }` 等价:
    /// 查询与 3s 定时器竞速（TaskGroup; 参考 MySQLPool 的 OneShot/raceTimeout 语义）。
    /// 超时 → nil（调用方走回退链/超时文案）; 查询异常向上抛（withTimeoutOrNull 只吞超时,
    /// 不吞业务异常）; 父任务取消 → CancellationError 向上传。
    private static func ftsQueryOrNull(
        _ sql: String, _ params: [SQLValue?]
    ) async throws -> [Row]? {
        let ns = UInt64(FTS_TIMEOUT_MS) * 1_000_000
        return try await withThrowingTaskGroup(of: FtsRaceOutcome.self) { group in
            group.addTask { .rows(try await Db.query("jdb", sql, params)) }
            group.addTask {
                try await Task.sleep(nanoseconds: ns)
                return .timedOut
            }
            var winner: FtsRaceOutcome?
            var failure: Error?
            while winner == nil && failure == nil {
                do {
                    if let got = try await group.next() {
                        winner = got
                    } else {
                        break
                    }
                } catch {
                    failure = error
                }
            }
            group.cancelAll()
            _ = try? await group.waitForAll()   // 收尾: 败者/被取消方的错误丢弃
            if let failure {
                throw failure
            }
            switch winner {
            case .rows(let rows): return rows
            case .timedOut, .none: return nil
            }
        }
    }

    // MARK: - 参数小工具

    /// [String] → [SQLValue?]（IN 占位参数, 与 Android 传字符串形态一致）
    private static func svals(_ ss: [String]) -> [SQLValue?] {
        ss.map { s -> SQLValue? in .string(s) }
    }
}
