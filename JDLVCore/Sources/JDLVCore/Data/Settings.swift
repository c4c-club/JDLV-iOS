//
//  Settings.swift
//  JDLVCore
//
//  对齐 Android data/Prefs.kt 的 AppSettings 数据类（docs/_extract/13_theme_prefs_models.md §B）。
//  72 键 = String 30 + Int 24 + Boolean 18；另有 6 个派生 getter（host/port/user/pass/jdbDb/shtDb）
//  与 setupRequired，不落盘。
//
//  口径（B.5 逐条复刻）：
//  1. query_timeout 档位 {4,8,15,30}，档位外归一 8；
//  2. home_per 档位 {12,18,24,36}，档位外归一 24；
//  3. 上限哨兵 ≥ Int32.max/2 → 0（0 = 不限，LimitMath.normalizeStored）；
//  4. view_mode 未落盘时按旧 big 布尔换算（big=true→1，false→0；big 键保留不删）；
//  5. proxy_cdn_jdb / proxy_cdn_sht 未落盘时沿用旧 proxy_cdn；
//  6. rd_line_height / rd_paragraph 实际为 Float，落盘 ×10 的 Int（读 i(...)/10f）；
//  7. taxonomy_ts 落盘秒级 Int（写时 clamp [0, Int32.max]，上层读为 Int64）。
//
//  存储简化（iOS 侧刻意差异，见任务 P6）：Android DataStore 每键一条 → iOS 用
//  JSONSerialization 把 toStorage() 的 [String: Any] 编码为单个 UserDefaults 键
//  `jdlv_settings_v1`（JSONRepresentation）。口令键（remote_pass/lock_secret）
//  由 Store 落盘前剔除、走 Keychain；Core 只提供剔除后的存储视图。
//
//  纯 Foundation（禁 UIKit 等其它框架），Linux 可跑单测。
//

import Foundation

public struct AppSettings: Equatable {

    // MARK: - String 键（33，KS 表；键名与字段名一一对应）

    public var remoteHost: String = ""           // R4：默认空，用户在设置里填写；不预置任何内网地址
    public var remotePort: String = "5432"       // PG 默认 5432
    public var remoteUser: String = ""
    public var remotePass: String = ""           // 口令：Store 层走 Keychain
    public var remoteJdb: String = "javdb"
    public var remoteSht: String = "sehuatang"
    public var themeName: String = "dark"        // dark / light / sepia / system
    public var themeAccent: String = "紫"         // 未命中 ACCENTS → 紫
    public var jdbSort: String = "release_date"
    public var actorSort: String = "videos"
    public var actorGender: String = "f"
    public var rdFontFamily: String = ""         // 阅读器字体（空=默认）
    public var rdBgColor: String = ""            // 阅读器背景色（空=默认）
    public var rdFgColor: String = ""            // 阅读器前景色（空=默认）
    public var rdAltA: String = ""               // 阅读器替换色 A
    public var rdAltB: String = "#9aa0ad"        // 阅读器替换色 B
    public var proxyHost: String = ""
    public var proxyPort: String = "7890"
    public var jdbImgHost: String = ""           // T10：完整 base_url；空 = 默认（CdnRewrite.DEFAULT_IMAGE_BASE_URL）
    public var shtMirror: String = ""            // 98t 论坛主站地址（嗅探）
    public var shtMirrorHost: String = ""
    public var lockType: String = "none"         // none / pin / pattern / biometric
    public var lockSecret: String = ""           // 哈希后的凭据：Store 层走 Keychain
    public var shtMain: String = ""              // R7-P6：98t 主版筛选记忆（空 = 全部）
    public var shtCat: String = ""               // R7-P6：98t 副版筛选记忆
    public var shtType: String = ""              // R7-P6：98t 分类筛选记忆

    // MARK: - Int 键（24，KI 表）

    public var perPage: Int = 40
    public var shtPer: Int = 20
    public var rdFontPt: Int = 16
    /// 阅读器行高（Float 2.0；落盘 ×10 存 Int 20）
    public var rdLineHeight: Float = 2.0
    /// 阅读器段距（Float 1.0；落盘 ×10 存 Int 10）
    public var rdParagraph: Float = 1.0
    public var homeTtl: Int = 10                 // 首页缓存 TTL（分钟）
    public var catTtl: Int = 10
    public var filterTtl: Int = 60
    public var imageCacheMb: Int = 128           // S6：旧 256 → 128MB
    public var imageCacheDays: Int = 30          // 0 = 不过期
    public var semCand: Int = 3000               // A-21：旧硬编码 10000
    public var connectTimeout: Int = 8           // A-23：旧死字段已接进持久化；A10/R9：默认对齐 UI 档位 {4,8,15,30}
    public var queryTimeout: Int = 8             // S1：档位 {4,8,15,30}，档位外归一 8
    public var semThreshold: Int = 10            // 语义阈值 ×100（0.10f）
    public var viewMode: Int = 0                 // P4：0=小图 1=大图 2=列表；迁移源 big
    public var coverHalf: Int = 0                // 0=右半 1=左半 2=整张
    public var lookupScope: Int = 0              // P8：0=最近 2 万部内 1=全库
    public var searchMode: Int = 1               // P5：0=精确 1=模糊
    /// 远程筛选 taxonomy 最后更新（秒；落盘 Int，上层读 Int64）
    public var taxonomyTs: Int64 = 0
    public var homePer: Int = 24                 // S12-P0：档位 {12,18,24,36}，档位外归一 24

    // MARK: - Boolean 键（18，KB 表）

    public var big: Bool = false                 // 旧版大图开关：仅作 view_mode 迁移源，键保留不删
    public var shtBig: Bool = false
    public var shtHasMagnet: Bool = false
    public var rdAlt: Bool = false
    public var proxyDb: Bool = false             // 数据库 (SOCKS) 代理
    public var proxyCdn: Bool = false            // 图片 CDN (HTTP) 代理；新键迁移源，键保留不删
    public var lockEnabled: Bool = false         // 启动锁总开关
    public var dbSsl: Bool = false               // T08：PG 默认不启用 TLS（启用时由 Core 全验证）
    public var newPipeline: Bool = true          // S1：新数据管线总开关
    public var jdbSortAsc: Bool = false          // S11-P2：false=倒序；不纳入 autoSave dbChanged
    public var proxyCdnJdb: Bool = false         // S11-P7：未落盘沿用旧 proxy_cdn
    public var proxyCdnSht: Bool = false         // S11-P7：同上
    public var testImgMode: Bool = false         // S11-P8：测试图片模式（仅 debug 暴露）
    public var allowInsecureHTTP: Bool = false   // R4 S1：明文 HTTP 镜像显式开关（默认 false；开启仅在设置页有红色警告）

    public init() {}
}

// MARK: - 键名常量表（DataStore 键名逐字，顺序即 B 表 1..75）

public extension AppSettings {
    /// String 键（33）
    static let KS: [String] = [
        
        "remote_host", "remote_port", "remote_user",
        "remote_pass", "remote_jdb", "remote_sht", "theme_name", "theme_accent",
        "jdb_sort", "actor_sort", "actor_gender", "rd_font_family", "rd_bg_color",
        "rd_fg_color", "rd_alt_a", "rd_alt_b", "proxy_host", "proxy_port",
        "jdb_img_host", "sht_mirror", "sht_mirror_host", "lock_type", "lock_secret",
        "sht_main", "sht_cat", "sht_type",
    ]
    /// Int 键（24）
    static let KI: [String] = [
        "per_page", "sht_per", "rd_font_pt", "rd_line_height", "rd_paragraph",
        "home_ttl", "cat_ttl", "filter_ttl", "image_cache_mb", "image_cache_days",
        "sem_cand", "connect_timeout", "query_timeout", "shadow_limit_jdb",
        "sem_threshold", "view_mode",
        "cover_half", "lookup_scope", "search_mode", "taxonomy_ts", "shadow_mode",
        "home_per",
    ]
    /// Boolean 键（19）
    static let KB: [String] = [
        "big", "sht_big", "sht_has_magnet", "rd_alt", "proxy_db", "proxy_cdn",
        "lock_enabled", "db_ssl", "new_pipeline", "shadow_enabled", "shadow_prefer",
        "jdb_sort_asc", "proxy_cdn_jdb", "proxy_cdn_sht", "test_img_mode",
        "allow_insecure_http",
        "shadow_actor_index", "shadow_actor_links", "shadow_tag_index",
    ]

    /// 口令键（Store 落盘 UserDefaults 前剔除；remote_pass/local_pass 经 Keychain，
    /// lock_secret 存 Keychain 的是 PBKDF2 哈希）
    static let secretStorageKeys: Set<String> = ["remote_pass", "local_pass", "lock_secret"]

    /// 档位表（B.5 规则 1/2 + A10/R9 connect_timeout 对齐 UI chips [4,8,15,30]）
    static let QUERY_TIMEOUT_OPTS: Set<Int> = [4, 8, 15, 30]
    static let CONNECT_TIMEOUT_OPTS: Set<Int> = [4, 8, 15, 30]
    static let HOME_PER_OPTS: Set<Int> = [12, 18, 24, 36]
}

// MARK: - 派生 getter（T08：仅远程字段；不再按 dbSrc 切换本地/远程）

public extension AppSettings {
    var host: String { remoteHost }
    var port: String { remotePort }
    var user: String { remoteUser }
    var pass: String { remotePass }
    var jdbDb: String { remoteJdb }
    var shtDb: String { remoteSht }

    /// 首启引导判定：远程 host/port/jdb/sht/user/pass 合法。
    var setupRequired: Bool {
        remoteUser.isEmpty || remotePass.isEmpty
            || remoteHost.isEmpty || remoteJdb.isEmpty || remoteSht.isEmpty
            || !Self.portValid(remotePort)
    }

    private static func portValid(_ p: String) -> Bool {
        guard let n = Int(p), n > 0, n <= 65535 else { return false }
        return true
    }
}

// MARK: - 归一化（B.5 规则 1/2/3，flow 读取处）

public extension AppSettings {
    /// 读取归一：query_timeout/connect_timeout 档位外回默认 8；home_per 档位外回默认；
    /// 上限旧哨兵 ≥ Int32.max/2 → 0（=不限）
    func normalized() -> AppSettings {
        var s = self
        if !Self.QUERY_TIMEOUT_OPTS.contains(s.queryTimeout) { s.queryTimeout = 8 }
        if !Self.CONNECT_TIMEOUT_OPTS.contains(s.connectTimeout) { s.connectTimeout = 8 }
        if !Self.HOME_PER_OPTS.contains(s.homePer) { s.homePer = 24 }
        return s
    }
}

// MARK: - 存储编解码（fromStorage 迁移 + toStorage 全量 72 键 + JSON 单键视图）

public extension AppSettings {
    /// 行取值助手：String（缺省回默认；非字符串宽松转描述，等价 Q.s 的宽容语义）
    private static func readS(_ d: [String: Any], _ k: String, _ def: String) -> String {
        switch d[k] {
        case let v as String: return v
        case let v as CustomStringConvertible: return String(describing: v)
        default: return def
        }
    }

    /// 行取值助手：Int（Number 优先按数值转，否则字符串解析，兜底默认；等价 Q.i）。
    /// NSNumber 分支兜住 JSON 往返（Darwin 走桥接在前几支命中，Linux corelibs 走本支）。
    private static func readI(_ d: [String: Any], _ k: String, _ def: Int) -> Int {
        switch d[k] {
        case let v as Int: return v
        case let v as Int64: return Int(truncatingIfNeeded: v)
        case let v as Double: return Int(v)
        case let v as NSNumber: return v.intValue
        case let v as Bool: return v ? 1 : 0
        case let v as String: return Int(v) ?? def
        default: return def
        }
    }

    /// 行取值助手：Bool（Boolean 原样；Number 判 ==1；String 判 "1"/忽略大小写 "true"；等价 Q.b）
    private static func readB(_ d: [String: Any], _ k: String, _ def: Bool) -> Bool {
        switch d[k] {
        case let v as Bool: return v
        case let v as NSNumber: return v.intValue == 1
        case let v as Int: return v == 1
        case let v as Int64: return v == 1
        case let v as Double: return v == 1
        case let v as String: return v == "1" || v.lowercased() == "true"
        default: return def
        }
    }

    /// 从存储字典构建（含迁移与归一，对齐 Prefs flow 读取处）。
    /// `d` 的值域：String / Int / Int64 / Double / Bool / NSNumber / NSNull（JSON 往返安全）。
    static func fromStorage(_ d: [String: Any]) -> AppSettings {
        var s = AppSettings()

        // 30 KS
        s.remoteHost = readS(d, "remote_host", s.remoteHost)
        // T08：旧默认 3306 的配置自动升级至 PG 默认 5432；其它手填端口保留。
        let storedPort = readS(d, "remote_port", s.remotePort)
        s.remotePort = storedPort == "3306" ? "5432" : storedPort
        s.remoteUser = readS(d, "remote_user", s.remoteUser)
        s.remotePass = readS(d, "remote_pass", s.remotePass)
        s.remoteJdb = readS(d, "remote_jdb", s.remoteJdb)
        s.remoteSht = readS(d, "remote_sht", s.remoteSht)
        s.themeName = readS(d, "theme_name", s.themeName)
        s.themeAccent = readS(d, "theme_accent", s.themeAccent)
        s.jdbSort = readS(d, "jdb_sort", s.jdbSort)
        s.actorSort = readS(d, "actor_sort", s.actorSort)
        s.actorGender = readS(d, "actor_gender", s.actorGender)
        s.rdFontFamily = readS(d, "rd_font_family", s.rdFontFamily)
        s.rdBgColor = readS(d, "rd_bg_color", s.rdBgColor)
        s.rdFgColor = readS(d, "rd_fg_color", s.rdFgColor)
        s.rdAltA = readS(d, "rd_alt_a", s.rdAltA)
        s.rdAltB = readS(d, "rd_alt_b", s.rdAltB)
        s.proxyHost = readS(d, "proxy_host", s.proxyHost)
        s.proxyPort = readS(d, "proxy_port", s.proxyPort)
        let storedImgHost = readS(d, "jdb_img_host", s.jdbImgHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if storedImgHost == "app" || storedImgHost.isEmpty {
            // T10 一次性迁移：旧值/空 → 默认 base_url 的规范值（空，由 CdnRewrite 唯一默认常量解析）
            s.jdbImgHost = ""
        } else if storedImgHost == "web" {
            // T10 一次性迁移：保留已选 web 图床 → 完整 URL；不再按旧枚举分支拼接
            s.jdbImgHost = "https://c0.jdbstatic.com"
        } else {
            // 已是 http(s)://... 的自定义 URL 原样保留；其它值也原样保留（不反复覆盖用户输入）
            s.jdbImgHost = storedImgHost
        }
        s.shtMirror = readS(d, "sht_mirror", s.shtMirror)
        s.shtMirrorHost = readS(d, "sht_mirror_host", s.shtMirrorHost)
        s.lockType = readS(d, "lock_type", s.lockType)
        s.lockSecret = readS(d, "lock_secret", s.lockSecret)
        s.shtMain = readS(d, "sht_main", s.shtMain)
        s.shtCat = readS(d, "sht_cat", s.shtCat)
        s.shtType = readS(d, "sht_type", s.shtType)

        // 24 KI（rd_line_height / rd_paragraph 为 ×10 的 Int；taxonomy_ts 秒级 Int → Int64）
        s.perPage = readI(d, "per_page", s.perPage)
        s.shtPer = readI(d, "sht_per", s.shtPer)
        s.rdFontPt = readI(d, "rd_font_pt", s.rdFontPt)
        s.rdLineHeight = Float(readI(d, "rd_line_height", Int(s.rdLineHeight * 10))) / 10.0
        s.rdParagraph = Float(readI(d, "rd_paragraph", Int(s.rdParagraph * 10))) / 10.0
        s.homeTtl = readI(d, "home_ttl", s.homeTtl)
        s.catTtl = readI(d, "cat_ttl", s.catTtl)
        s.filterTtl = readI(d, "filter_ttl", s.filterTtl)
        s.imageCacheMb = readI(d, "image_cache_mb", s.imageCacheMb)
        s.imageCacheDays = readI(d, "image_cache_days", s.imageCacheDays)
        s.semCand = readI(d, "sem_cand", s.semCand)
        s.connectTimeout = readI(d, "connect_timeout", s.connectTimeout)
        s.queryTimeout = readI(d, "query_timeout", s.queryTimeout)
        s.semThreshold = readI(d, "sem_threshold", s.semThreshold)
        s.coverHalf = readI(d, "cover_half", s.coverHalf)
        s.lookupScope = readI(d, "lookup_scope", s.lookupScope)
        s.searchMode = readI(d, "search_mode", s.searchMode)
        s.taxonomyTs = Int64(readI(d, "taxonomy_ts", Int(s.taxonomyTs)))
        s.homePer = readI(d, "home_per", s.homePer)

        // 18 KB + 迁移（B.5 规则 4/5）
        s.big = readB(d, "big", s.big)
        s.shtBig = readB(d, "sht_big", s.shtBig)
        s.shtHasMagnet = readB(d, "sht_has_magnet", s.shtHasMagnet)
        s.rdAlt = readB(d, "rd_alt", s.rdAlt)
        s.proxyDb = readB(d, "proxy_db", s.proxyDb)
        s.proxyCdn = readB(d, "proxy_cdn", s.proxyCdn)
        s.lockEnabled = readB(d, "lock_enabled", s.lockEnabled)
        s.dbSsl = readB(d, "db_ssl", s.dbSsl)
        s.newPipeline = readB(d, "new_pipeline", s.newPipeline)
        s.jdbSortAsc = readB(d, "jdb_sort_asc", s.jdbSortAsc)
        s.testImgMode = readB(d, "test_img_mode", s.testImgMode)
        s.allowInsecureHTTP = readB(d, "allow_insecure_http", s.allowInsecureHTTP)
        // view_mode：未落盘（旧版）按旧 big 布尔换算：big=true → 1（大图），false → 0（小图）
        let rawViewMode = readI(d, "view_mode", -1)
        s.viewMode = rawViewMode >= 0 ? rawViewMode : (s.big ? 1 : 0)
        // proxy_cdn_jdb / proxy_cdn_sht：新键未落盘时沿用旧 proxy_cdn（旧用户无感）
        s.proxyCdnJdb = readB(d, "proxy_cdn_jdb", readB(d, "proxy_cdn", s.proxyCdn))
        s.proxyCdnSht = readB(d, "proxy_cdn_sht", readB(d, "proxy_cdn", s.proxyCdn))

        return s.normalized()
    }

    /// 全量 75 键输出（键名 snake_case 逐字）。口令键由 Store 落盘前剔除（storageWithoutSecrets）。
    func toStorage() -> [String: Any] {
        var d: [String: Any] = [:]
        // 30 KS
        d["remote_host"] = remoteHost
        d["remote_port"] = remotePort
        d["remote_user"] = remoteUser
        d["remote_pass"] = remotePass
        d["remote_jdb"] = remoteJdb
        d["remote_sht"] = remoteSht
        d["theme_name"] = themeName
        d["theme_accent"] = themeAccent
        d["jdb_sort"] = jdbSort
        d["actor_sort"] = actorSort
        d["actor_gender"] = actorGender
        d["rd_font_family"] = rdFontFamily
        d["rd_bg_color"] = rdBgColor
        d["rd_fg_color"] = rdFgColor
        d["rd_alt_a"] = rdAltA
        d["rd_alt_b"] = rdAltB
        d["proxy_host"] = proxyHost
        d["proxy_port"] = proxyPort
        d["jdb_img_host"] = jdbImgHost
        d["sht_mirror"] = shtMirror
        d["sht_mirror_host"] = shtMirrorHost
        d["lock_type"] = lockType
        d["lock_secret"] = lockSecret
        d["sht_main"] = shtMain
        d["sht_cat"] = shtCat
        d["sht_type"] = shtType
        // 24 KI
        d["per_page"] = perPage
        d["sht_per"] = shtPer
        d["rd_font_pt"] = rdFontPt
        d["rd_line_height"] = Int(rdLineHeight * 10)              // Float×10 存 Int
        d["rd_paragraph"] = Int(rdParagraph * 10)                 // 同上
        d["home_ttl"] = homeTtl
        d["cat_ttl"] = catTtl
        d["filter_ttl"] = filterTtl
        d["image_cache_mb"] = imageCacheMb
        d["image_cache_days"] = imageCacheDays
        d["sem_cand"] = semCand
        d["connect_timeout"] = connectTimeout
        d["query_timeout"] = queryTimeout
        d["sem_threshold"] = semThreshold
        d["view_mode"] = viewMode
        d["cover_half"] = coverHalf
        d["lookup_scope"] = lookupScope
        d["search_mode"] = searchMode
        d["taxonomy_ts"] = Int(min(max(taxonomyTs, 0), Int64(Int32.max)))  // 秒级 Int，clamp [0, Int32.max]
        d["home_per"] = homePer
        // 18 KB
        d["big"] = big
        d["sht_big"] = shtBig
        d["sht_has_magnet"] = shtHasMagnet
        d["rd_alt"] = rdAlt
        d["proxy_db"] = proxyDb
        d["proxy_cdn"] = proxyCdn
        d["lock_enabled"] = lockEnabled
        d["db_ssl"] = dbSsl
        d["new_pipeline"] = newPipeline
        d["jdb_sort_asc"] = jdbSortAsc
        d["proxy_cdn_jdb"] = proxyCdnJdb
        d["proxy_cdn_sht"] = proxyCdnSht
        d["test_img_mode"] = testImgMode
        d["allow_insecure_http"] = allowInsecureHTTP
        return d
    }

    /// Store 落盘视图：剔除口令键（口令走 Keychain，绝不进 UserDefaults）
    var storageWithoutSecrets: [String: Any] {
        var d = toStorage()
        for k in Self.secretStorageKeys { d.removeValue(forKey: k) }
        return d
    }
}

// MARK: - JSONRepresentation（iOS 刻意简化：所有值 JSON 编码后存 UserDefaults 单键）

public extension AppSettings {
    /// UserDefaults 单键（对齐 Android DataStore 文件名 `jdlv_settings` 的版本化变体）
    static let storageDefaultsKey = "jdlv_settings_v1"

    /// [String: Any] → JSON Data（值域 String/Int/Bool，恒可序列化；失败返回 nil）
    static func encodeStorageJSON(_ storage: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: storage, options: [.sortedKeys])
    }

    /// JSON Data → [String: Any]
    static func decodeStorageJSON(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
    }

    /// 从 JSON Data 构建（含口令键缺失容错：fromStorage 对缺键回默认）
    static func fromStorageJSON(_ data: Data) -> AppSettings {
        guard let d = decodeStorageJSON(data) else { return AppSettings() }
        return fromStorage(d)
    }
}
