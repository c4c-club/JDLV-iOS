import Foundation

// Taxonomy / 分类聚合 / 标签索引（对齐 Android data/Q.kt 的 taxonomy()/filters()/
// tagsCategories 与标签索引状态字段）。
//
// T04：面板/分类/标签数据源改为 PG 索引表与物化视图（facet_year / facet_letter /
// facet_maker / facet_tag / letters），不再读取 assets tags_index.json（旧
// tagsIndexDataProvider 从未赋值，保留属性仅兼容旧调用方）。
// 物化视图数字滞后到下一次 refresh_facets()（approx 语义）。

extension Q {

    // MARK: - 标签索引状态（Android Q @Volatile 字段对位）

    private static let tagLock = NSLock()
    private static var tagIndexValue: TagIndex = .EMPTY
    private static var assetsTagIndexValue: TagIndex = .EMPTY
    private static var assetsLoaded = false
    private static var remoteTagCacheTs: Int64 = 0
    private static var remoteTagCacheValue: TagIndex = .EMPTY

    /// 旧 assets tags_index.json 注入点（T04 起不再读取；标签分类/标签列表改读 PG facet_tag）。
    /// 保留属性仅为兼容旧调用方（如集成测试置 nil），nil 与否不影响结果。
    public static var tagsIndexDataProvider: (() -> Data?)? = nil

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: - B.2 tagIdByName / tagNameOf（标签索引，无 SQL）

    /// 标签名 → tag_id（assets + 24h 内远程 taxonomy 叠加，远程优先）。
    /// 映射不到返回 nil（调用方不得退化为 tag_name=? 全表扫）。
    public static func tagIdByName(_ name: String) -> String? {
        ensureTagIndex()
        return tagIndexValue.idOf(name)
    }

    /// tag_id → 标签名（查不到返回 nil，UI 显示 #id）。
    public static func tagNameOf(_ id: String) -> String? {
        ensureTagIndex()
        return tagIndexValue.nameOf(id)
    }

    /// remoteTagCache 非空且 24h 内才有效。
    private static func validRemoteTagIndex() -> Bool {
        !remoteTagCacheValue.isEmpty() && nowMs() - remoteTagCacheTs < 24 * 3600 * 1000
    }

    /// assets tags_index.json 至少加载一次（解析失败 → EMPTY，assetsLoaded 仍置 true）；
    /// 随后叠加 24h 内的远程 taxonomy（TagIndex.merge(assets, remote)，远程优先）。
    private static func ensureTagIndex() {
        tagLock.lock()
        defer { tagLock.unlock() }
        if !assetsLoaded {
            assetsLoaded = true
            // T04：不再读取 assets tags_index.json（从未赋值且已废弃）；只保留远程 facet_tag 索引
            assetsTagIndexValue = .EMPTY
        }
        tagIndexValue = TagIndex.merge(
            assetsTagIndexValue,
            validRemoteTagIndex() ? remoteTagCacheValue : nil)
    }

    /// taxonomy 的 tags 行进远程标签缓存（Android rememberRemoteTags 对位）。
    static func rememberRemoteTags(_ tags: [Row]) {
        let pairs = tags
            .map { ($0.s("id"), $0.s("name")) }
            .filter { !$0.0.isEmpty && !$0.1.isEmpty }
        tagLock.lock()
        remoteTagCacheTs = nowMs()
        remoteTagCacheValue = TagIndex.of(pairs)
        tagLock.unlock()
        ensureTagIndex()
    }

    /// tags_index.json（[{category, tags:[{id,name}]}]）→ (id, name) 对。
    private static func parseTagsIndex(_ data: Data) -> [(String, String)]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        var pairs: [(String, String)] = []
        for cat in root {
            guard let tags = cat["tags"] as? [[String: Any]] else { continue }
            for t in tags {
                let id = jstr(t["id"])
                let nm = jstr(t["name"])
                if !id.isEmpty && !nm.isEmpty { pairs.append((id, nm)) }
            }
        }
        return pairs
    }

    /// org.json optString 语义对位（非空标量 → 字符串，null/缺列 → ""）。
    private static func jstr(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let b = v as? Bool { return b ? "true" : "false" }
        if let n = v as? NSNumber { return n.stringValue }
        if let i = v as? Int { return String(i) }
        if let d = v as? Double { return String(d) }
        return ""
    }

    // MARK: - B.3 taxonomy〔公开〕（jdb）
    // T04 模板：jdb.tax.makers（facet_maker）、jdb.tax.codes（letters）、jdb.tax.tags（facet_tag）、
    // jdb.filters.years（facet_year）；回退 makers 用旧 makers 索引表（同模板族），回退 codes 用 facet_letter。

    public static func taxonomy() async -> [String: Any] {
        // T04：面板改读 PG 索引表/物化视图（facet_year/facet_maker/facet_tag/facet_letter/letters），
        // 不再对 movies 做 20000 部派生窗口实时聚合。物化视图数字滞后到下一次 refresh_facets()；
        // 每段独立容错，吞一切异常（Android 局部 q(sql) 对位）；物化视图走 background lane（并发 1）。
        func q(_ sql: String) async -> [Row] {
            do { return try await Db.query("jdb", sql, lane: .background) } catch { return [] }
        }
        // 四段并行
        async let makers0 = q("SELECT maker_id AS id, maker_name AS name, c FROM facet_maker ORDER BY c DESC NULLS LAST LIMIT 500")
        async let codes0 = q("SELECT id, name, videos_count AS c FROM letters ORDER BY videos_count DESC NULLS LAST LIMIT 3000")
        async let tagsF = q("SELECT tag_id AS id, tag_name AS name, c FROM facet_tag ORDER BY c DESC NULLS LAST LIMIT 500")
        async let yearsF = q("SELECT year, c FROM facet_year ORDER BY year DESC NULLS LAST LIMIT 40")

        var makers = await makers0
        var codes = await codes0
        var fallback = false
        if makers.isEmpty {
            fallback = true
            // 回退 makers：物化视图未填充/为空时，退化为索引表 makers（若存在）
            makers = await q("SELECT id, name, videos_count AS c FROM makers ORDER BY videos_count DESC NULLS LAST LIMIT 500")
        }
        if codes.isEmpty {
            fallback = true
            // 回退 codes：letters 为空时退化为 facet_letter（letter 为字头，c 为计数）
            let letterRows = await q("SELECT letter, c FROM facet_letter ORDER BY c DESC NULLS LAST LIMIT 3000")
            codes = letterRows.map {
                Row(["id": .string($0.s("letter")), "name": .string($0.s("letter")), "c": .int($0.i("c"))])
            }
        }
        let tags = await tagsF
        let years = await yearsF
        rememberRemoteTags(tags)
        return [
            "makers": makers, "codes": codes, "tags": tags,
            "years": years, "fallback": fallback, "ts": nowMs(),
        ]
    }

    // MARK: - B.15 filters〔公开〕（jdb）
    // T04 模板：years → jdb.filters.years；letters → jdb.filters.letters；
    // makers → jdb.filters.makers；tags → jdb.tax.tags（facet_tag 拍平）。

    public static func filters() async -> [String: Any] {
        // T04：全部改读 PG 物化视图/索引表（facet_year / facet_letter / facet_maker / facet_tag），
        // 不再依赖从未赋值的 tagsIndexDataProvider（旧 assets tags_index.json）。
        func q(_ sql: String) async -> [Row] {
            do { return try await Db.query("jdb", sql) } catch { return [] }
        }
        let years = await q("SELECT year, c FROM facet_year ORDER BY year DESC NULLS LAST LIMIT 40")
        let letterRows = await q("SELECT letter, c FROM facet_letter ORDER BY c DESC NULLS LAST LIMIT 60")
        // 对外保持 letters 行键 letter/c（BrowseVM.bundleFromFilters 消费 letter/c）
        let letters: [Row] = letterRows
        let makers = await q("SELECT maker_id AS id, maker_name AS name, c FROM facet_maker ORDER BY c DESC NULLS LAST LIMIT 60")
        // 标签：facet_tag 拍平为 {id,name,c}（原 filters() 返回的 tags 为 [[String:Any]]）
        let tagRows = await q("SELECT tag_id AS id, tag_name AS name, c FROM facet_tag ORDER BY c DESC NULLS LAST LIMIT 500")
        var flat: [[String: Any]] = []
        var seen = Set<String>()
        for r in tagRows {
            let id = r.s("id")
            let nm = r.s("name")
            if id.isEmpty || nm.isEmpty || seen.contains(id) { continue }
            seen.insert(id)
            flat.append(["id": id, "name": nm, "c": r.i("c")])
        }
        // categories：保留旧结构 [{key,name,tags:[{id,name}]}]（供向后兼容），由 facet_tag 全量行派生
        // 无远端分类归组 → 不虚构假分类，返回空数组；tags 平铺列表已提供同一份数据。
        let cats: [[String: Any]] = []
        return [
            "years": years, "months": Array(1...12), "letters": letters,
            "makers": makers, "categories": cats, "tags": flat,
        ]
    }

}
