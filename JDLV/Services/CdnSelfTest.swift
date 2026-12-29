import Foundation
import JDLVCore

/// 图床自检结果（对齐 Android CdnSelfTest.ProbeResult; kind/success/host/detail
/// 为任务要求的出口形态, 其余字段与 Android 逐字一致）
struct SelfTestResult {
    let kind: String      // app / web / sht / ext
    let url: String
    let code: Int         // 0 = 网络/异常 (err 说明)
    let bytes: Int
    let decoded: Bool
    let ms: Int64
    let err: String       // 空 = 成功

    var success: Bool { err.isEmpty }
    var host: String { url.isEmpty ? "" : CdnRewrite.hostOnly(url) }
    /// 设置页展示用一行明细
    var detail: String {
        err.isEmpty
            ? "HTTP \(code) · \(bytes)B · \(decoded ? "已解码" : "未解码") · \(ms)ms"
            : err
    }
}

/**
 * 图床自检（T10）—— 设置页探测 jdb 当前 base_url + 98t + 外链，以及头像/封面连通性。
 * 取样规则: 远程库索引序取一小批在内存里挑（禁止前导通配 LIKE）:
 *   jdb  → movies 最近 30 条挑含 "/covers/" 的 cover_url，无则内置样例；
 *   sht  → thread_images PK 序 20 条挑 http 开头；
 *   ext  → articles 最近正文抽第一个 kindOf 为 external 的 <img src>；
 * SQL 均已登记 SqlPolicy（img.selftest.*）。
 */
enum CdnSelfTest {
    /// jdb 类内置兜底样例路径（由当前 base_url 拼装，T10）
    static let FALLBACK_SAMPLE_PATH = "/covers/z4/z49rR4.jpg"
    static var fallbackSampleURL: String { CdnRewrite.activeImageBaseURL() + FALLBACK_SAMPLE_PATH }

    /// 响应体上限 2MB
    static let BODY_LIMIT = 2 * 1024 * 1024

    static let EXT_IMG_RE = try! NSRegularExpression(
        pattern: "<img[^>]+src=[\"']([^\"']+)[\"']", options: [.caseInsensitive])

    /// 三类各取 1 条实测; 顺序 jdb → sht → ext（单条失败不拖垮其它类）
    static func run() async -> [SelfTestResult] {
        var out: [SelfTestResult] = []
        let jdbUrl = await sampleJdbCover()
        out.append(await probe("jdb", jdbUrl, decode: true))
        let shtUrl = await sampleShtImage()
        if let shtUrl {
            out.append(await probe("sht", shtUrl, decode: false))
        } else {
            out.append(SelfTestResult(kind: "sht", url: "", code: 0, bytes: 0,
                                      decoded: false, ms: 0, err: "库内暂无样例"))
        }
        let extUrl = await sampleExternal()
        if let extUrl {
            out.append(await probe("ext", extUrl, decode: false))
        } else {
            out.append(SelfTestResult(kind: "ext", url: "", code: 0, bytes: 0,
                                      decoded: false, ms: 0, err: "库内暂无样例"))
        }
        return out
    }

    /// 单条探测: GET 全 body → (解码) → 魔数验证; 异常一律转 err 文本, 不抛
    static func probe(_ kind: String, _ url: String, decode: Bool) async -> SelfTestResult {
        if url.isEmpty {
            return SelfTestResult(kind: kind, url: url, code: 0, bytes: 0,
                                  decoded: false, ms: 0, err: "无样例")
        }
        let t0 = Perf.nowMs()
        do {
            let (data, code) = try await ImagePipeline.shared.fetchRaw(
                url: url, kind: cdnKind(kind))
            let ms = Perf.nowMs() - t0
            if !(200..<300).contains(code) {
                return SelfTestResult(kind: kind, url: url, code: code, bytes: 0,
                                      decoded: false, ms: ms, err: "HTTP \(code)")
            }
            if data.isEmpty {
                return SelfTestResult(kind: kind, url: url, code: code, bytes: 0,
                                      decoded: false, ms: ms, err: "空响应体")
            }
            if data.count > BODY_LIMIT {
                return SelfTestResult(kind: kind, url: url, code: code, bytes: data.count,
                                      decoded: false, ms: ms, err: "响应超 2MB")
            }
            let decoded = decode
                ? CdnRewrite.isImageMagic(CdnRewrite.deobfuscateAuto(data))
                : CdnRewrite.isImageMagic(data)
            return SelfTestResult(kind: kind, url: url, code: code, bytes: data.count,
                                  decoded: decoded, ms: ms,
                                  err: decoded ? "" : "非图片 (魔数不符)")
        } catch {
            let ms = Perf.nowMs() - t0
            let name = String(describing: type(of: error))
            let msg = (error as? CustomStringConvertible)?.description
                ?? error.localizedDescription
            return SelfTestResult(kind: kind, url: url, code: 0, bytes: 0,
                                  decoded: false, ms: ms,
                                  err: "\(name): \(String(msg.prefix(60)))")
        }
    }

    // MARK: - R7-P5 头像/封面连通性自检

    /// 头像自检单条结果: host + 路径段, 不含完整 URL 与查询串（任务 06 步骤 4）
    struct AvatarProbeResult {
        let isAvatar: Bool     // true=avatar_url / false=cover
        let host: String
        let pathSeg: String    // /avatars / /covers / other
        let code: Int          // 0 = 传输层异常
        let ms: Int64
        let altUsed: Bool      // 兼容保留字段：T10 起恒为 false（无备用域名切换）
        let ok: Bool
        let err: String

        var line: String {
            let tag = isAvatar ? "avatar" : "cover"
            let altText = altUsed ? " · alt=1" : ""
            return ok
                ? "\(tag) \(host)\(pathSeg) HTTP \(code)\(altText) · \(ms)ms OK"
                : "\(tag) \(host)\(pathSeg) code=\(code == 0 ? "ERR" : String(code)) · \(err)"
        }
    }

    /// 女优头像样例: videos_count 序 30 条, 内存挑非空 avatar_url 前 3
    /// （img.selftest.avatar; 异常 → 空）
    private static func sampleAvatars() async -> [String] {
        do {
            let rows = try await Db.query(
                "jdb", "SELECT id, avatar_url FROM actors ORDER BY videos_count DESC LIMIT 30")
            return rows.map { $0.s("avatar_url") }.filter { !$0.isEmpty }.prefix(3).map { $0 }
        } catch {
            return []
        }
    }

    /// jdb 封面样例: 索引序取 30 条, 内存挑含 /covers/ 的前 n 条（img.selftest.movie; 异常 → 当前 base_url 兜底样例）
    private static func sampleJdbCovers(_ n: Int) async -> [String] {
        do {
            let rows = try await Db.query(
                "jdb", "SELECT id, cover_url FROM movies ORDER BY release_date DESC LIMIT 30")
            let hits = rows.map { $0.s("cover_url") }.filter { $0.contains("/covers/") }
            if hits.count >= n { return Array(hits.prefix(n)) }
            return hits + Array(repeating: CdnSelfTest.fallbackSampleURL, count: n - hits.count)
        } catch {
            return Array(repeating: CdnSelfTest.fallbackSampleURL, count: n)
        }
    }

    /// 头像/封面探测（T10）：按当前 base_url 重写后 GET 一次；失败不再切换硬编码备用域名。
    static func probeImage(_ raw: String, isAvatar: Bool) async -> AvatarProbeResult {
        let u = CdnRewrite.jdbImgUrl(raw)
        let host = CdnRewrite.hostOnly(u)
        let segs = CdnRewrite.imgPathOf(u)?.split(separator: "/") ?? []
        let pathSeg = "/\(segs.first.map(String.init) ?? "other")"
        let t0 = Perf.nowMs()
        do {
            let (data, code) = try await ImagePipeline.shared.fetchRaw(url: u, kind: CdnRewrite.kindOf(u))
            let ms = Perf.nowMs() - t0
            let ok = (200..<300).contains(code)
                && CdnRewrite.isImageMagic(CdnRewrite.deobfuscateAuto(data))
            return AvatarProbeResult(isAvatar: isAvatar, host: host, pathSeg: pathSeg,
                                     code: code, ms: ms, altUsed: false, ok: ok,
                                     err: ok ? "" : (code == 0 ? "transport" : "HTTP \(code)"))
        } catch {
            let ms = Perf.nowMs() - t0
            return AvatarProbeResult(isAvatar: isAvatar, host: host, pathSeg: pathSeg,
                                     code: 0, ms: ms, altUsed: false, ok: false,
                                     err: String(describing: type(of: error)))
        }
    }

    /// R7-P5 头像自检: 库内 3 个 avatar_url + 3 个 cover, 逐个 GET,
    /// 输出 host 维度结果（不含完整 URL；T10 不再走备用图床）
    static func runAvatarCheck() async -> [AvatarProbeResult] {
        var out: [AvatarProbeResult] = []
        for a in await sampleAvatars() {
            out.append(await probeImage(a, isAvatar: true))
        }
        for c in await sampleJdbCovers(3) {
            out.append(await probeImage(c, isAvatar: false))
        }
        return out
    }

    /// "jdb"/"sht"/"ext" → CdnKind（jdb 自检用当前 base_url 分类）
    private static func cdnKind(_ kind: String) -> CdnKind {
        switch kind {
        case "sht": return .sht
        case "ext": return .external
        default: return CdnRewrite.kindOf(CdnRewrite.activeImageBaseURL() + "/covers/z4/z49rR4.jpg")
        }
    }

    /// jdb 样例: 索引序取 30 条, 内存挑第一个 /covers/（img.selftest.movie; 异常 → 内置兜底样例）
    private static func sampleJdbCover() async -> String {
        do {
            let rows = try await Db.query(
                "jdb", "SELECT id, cover_url FROM movies ORDER BY release_date DESC LIMIT 30")
            return rows.map { $0.s("cover_url") }
                .first { $0.contains("/covers/") } ?? CdnSelfTest.fallbackSampleURL
        } catch {
            return CdnSelfTest.fallbackSampleURL
        }
    }

    /// 98t 样例: PK 序取 20 条, 挑第一个 http 开头（img.selftest.thread; 异常 → nil）
    private static func sampleShtImage() async -> String? {
        do {
            let ti = await Db.tableOf("sht", "thread_images")
            let rows = try await Db.query(
                "sht", "SELECT tid, url FROM \(ti) ORDER BY tid DESC LIMIT 20")
            return rows.map { $0.s("url") }.first { $0.hasPrefix("http") }
        } catch {
            return nil
        }
    }

    /// 外链样例: 最近 5 篇正文抽第一个非 jdb 图床 host 的 <img src>
    /// （img.selftest.article; 异常 → nil）
    private static func sampleExternal() async -> String? {
        do {
            let rows = try await Db.query(
                "jdb", "SELECT content_html FROM articles ORDER BY released_at DESC LIMIT 5")
            for r in rows {
                let html = r.s("content_html")
                if html.isEmpty { continue }
                let ns = html as NSString
                var found: String?
                EXT_IMG_RE.enumerateMatches(
                    in: html, options: [],
                    range: NSRange(location: 0, length: ns.length)) { m, _, stop in
                    guard let m, m.numberOfRanges > 1,
                          m.range(at: 1).location != NSNotFound,
                          let rg = Range(m.range(at: 1), in: html) else { return }
                    let u = String(html[rg])
                    let low = u.lowercased()
                    if low.hasPrefix("http"), CdnRewrite.kindOf(u) == .external {
                        found = u
                        stop.pointee = true
                    }
                }
                if let found { return found }
            }
            return nil
        } catch {
            return nil
        }
    }
}
