import Foundation

//
//  ShtRecipe.swift —— 98t 图片下载配方（★ R9: 引擎 sht 模块 repo/recipe.rs 逐字移植）。
//
//  来源：远程 sehuatang.img_download_recipe（引擎 db_push 镜像；app 只读账号直读同一张表）。
//  行语义（SnapshotBuilder.push 逐字）：
//    - v0 = 终结标记（status dead/invalid）→ disabled 集；同 host 后到覆盖先到；
//    - v1 = 生效配方：与 v0 冲突时 v0 胜；同 host 重复 v1 保持第一行；
//    - 其他版本忽略；无效 JSON/校验失败行跳过（绝不阻塞其余行）。
//  请求语义（client.rs get_bytes_with_recipe）：无 cookie；默认 UA + Accept-Language +
//  站点 Referer，配方 headers（白名单）覆盖，Referer 模板渲染后再覆盖；URL 改写仅限
//  同注册域 host 替换。cf 挑战（challenge="cf"）app 无解，照常尝试但失败走冷却。
//

// MARK: - 模型

public struct ShtRewriteRule: Equatable {
    public let fromHost: String
    public let toHost: String
    public let reason: String

    public init(fromHost: String, toHost: String, reason: String) {
        self.fromHost = fromHost
        self.toHost = toHost
        self.reason = reason
    }
}

public struct ShtImgRecipe: Equatable {

    public static let headerWhitelist: [String] = [
        "Referer", "User-Agent", "Accept", "Accept-Language",
        "Origin", "Sec-Fetch-Dest", "Sec-Fetch-Mode", "Sec-Fetch-Site",
    ]

    /// 引擎 contains_forbidden_material 逐字（配方头/模板里出现即拒收）
    static let forbiddenNeedles: [String] = [
        "cookie", "authorization", "cf_clearance", "clearance", "token",
        "proof", "report_id", "run_id", "working_url", "attempts",
    ]

    public let recipeVersion: Int
    public let host: String
    /// 白名单头（键已规范化为白名单拼写）
    public let headers: [String: String]
    public let refererTemplate: String?
    /// none / same_registrable_domain
    public let urlRewriteMode: String
    public let rewriteRules: [ShtRewriteRule]
    public let retryAfterSeconds: Int
    /// 1...4
    public let maxConcurrency: Int
    /// nil / "cf"
    public let challenge: String?

    // MARK: 解析（parse_v1_recipe 语义：JSON 解析失败/校验失败 → nil，调用方跳过该行）

    public static func parse(host: String, version: Int, json: String) -> ShtImgRecipe? {
        guard version == 1 else { return nil }
        let key = normalizeHostKey(host)
        guard !key.isEmpty else { return nil }
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
        else { return nil }
        // 局部收集（属性全 let；校验失败一律 return nil，末尾一次性构造）
        var headers: [String: String] = [:]
        var refererTemplate: String? = nil
        var urlRewriteMode = "none"
        var rewriteRules: [ShtRewriteRule] = []
        var retryAfterSeconds = 0
        var maxConcurrency = 2
        var challenge: String? = nil
        // headers（白名单 + 去重 + 禁用词 + CR/LF）
        if let hs = obj["headers"] as? [String: Any] {
            for (name, value) in hs {
                guard let v = value as? String else { return nil }
                guard let canonical = canonicalHeaderName(name) else { return nil }
                if headers[canonical] != nil { return nil }          // 规范化后重复
                if v.contains("\r") || v.contains("\n") { return nil }
                if containsForbiddenMaterial(name) || containsForbiddenMaterial(v) { return nil }
                if canonical == "Referer", !isValidHttpUrl(v) { return nil }
                headers[canonical] = v
            }
        }
        // referer_template
        if let tpl = obj["referer_template"] as? String {
            guard isValidRefererTemplate(tpl) else { return nil }
            refererTemplate = tpl
        }
        // egress（模式合法性；profile 语义 app 不消费）
        if let egress = obj["egress"] as? [String: Any],
           let mode = egress["mode"] as? String,
           !["direct", "proxy", "clash"].contains(mode) {
            return nil
        }
        // url_rewrite
        if let rw = obj["url_rewrite"] as? [String: Any] {
            let mode = (rw["mode"] as? String) ?? "none"
            let rulesRaw = (rw["rules"] as? [[String: Any]]) ?? []
            switch mode {
            case "none":
                if !rulesRaw.isEmpty { return nil }
            case "same_registrable_domain":
                for raw in rulesRaw {
                    guard let from = raw["from_host"] as? String,
                          let to = raw["to_host"] as? String,
                          let reason = raw["reason"] as? String,
                          let f = normalizedHost(from), let t = normalizedHost(to)
                    else { return nil }
                    if reason.contains("\r") || reason.contains("\n") { return nil }
                    guard registrableDomain(f) == registrableDomain(t) else { return nil }
                    rewriteRules.append(ShtRewriteRule(fromHost: f, toHost: t, reason: reason))
                }
                urlRewriteMode = mode
            default:
                return nil
            }
        }
        // limits
        if let lim = obj["limits"] as? [String: Any] {
            if let ra = lim["retry_after_seconds"] as? Int {
                guard ra >= 0, ra <= 86_400 else { return nil }
                retryAfterSeconds = ra
            } else if let ra = lim["retry_after_seconds"] as? Int64 {
                guard ra >= 0, ra <= 86_400 else { return nil }
                retryAfterSeconds = Int(ra)
            }
            if let mc = lim["max_concurrency"] as? Int {
                guard mc >= 1, mc <= 4 else { return nil }
                maxConcurrency = mc
            }
        }
        // challenge
        if let ch = obj["challenge"] as? String {
            guard ch == "cf" else { return nil }
            challenge = ch
        }
        return ShtImgRecipe(
            recipeVersion: 1, host: key, headers: headers,
            refererTemplate: refererTemplate,
            urlRewriteMode: urlRewriteMode, rewriteRules: rewriteRules,
            retryAfterSeconds: retryAfterSeconds, maxConcurrency: maxConcurrency,
            challenge: challenge)
    }

    // MARK: Referer 模板渲染（render_referer 对位；app 侧 threadUrl/tid 必需，
    //       {image_url} 占位符存在但未提供时才拒绝渲染 —— 引擎恒三参齐传）

    /// threadUrl/tid 缺省 → 不渲染（nil），调用方回退站点 Referer。
    public func renderReferer(threadUrl: String?, tid: Int64?, imageUrl: String?) -> String? {
        guard let template = refererTemplate else { return nil }
        guard let threadUrl, let tid else { return nil }
        if template.contains("{image_url}") && imageUrl == nil { return nil }
        let rendered = template
            .replacingOccurrences(of: "{thread_url}", with: threadUrl)
            .replacingOccurrences(of: "{tid}", with: String(tid))
            .replacingOccurrences(of: "{image_url}", with: imageUrl ?? "")
        return Self.isValidHttpUrl(rendered) ? rendered : nil
    }

    // MARK: URL 改写（rewrite_url 逐字：host 全字或子域命中 → 换 host，路径原样）

    /// 返回 nil = 改写被拒（调用方回退原 URL）；mode=none 恒原样。
    public func rewriteUrl(_ url: String) -> String? {
        if urlRewriteMode == "none" { return url }
        guard let parsed = URL(string: url), let host = parsed.host else { return nil }
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard let rule = rewriteRules.first(where: { rule in
            let from = rule.fromHost.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return h == from || h.hasSuffix("." + from)
        }) else {
            return url
        }
        // 换 host 保 scheme/路径/查询（引擎 set_host 语义）
        var comps = URLComponents(url: parsed, resolvingAgainstBaseURL: false)
        comps?.host = rule.toHost
        return comps?.url?.absoluteString
    }

    // MARK: - 校验辅助（逐字移植）

    public static func canonicalHeaderName(_ name: String) -> String? {
        let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        return headerWhitelist.first { $0.lowercased() == lower }
    }

    static func containsForbiddenMaterial(_ value: String) -> Bool {
        let lower = value.lowercased()
        return forbiddenNeedles.contains { lower.contains($0) }
    }

    static func isValidHttpUrl(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && u.host != nil
    }

    /// validate_referer_template 逐字：占位符替换示例值后不得再含 {}，且必须可解析为 http(s) URL
    static func isValidRefererTemplate(_ template: String) -> Bool {
        if template.trimmingCharacters(in: .whitespaces).isEmpty || containsForbiddenMaterial(template) {
            return false
        }
        var rendered = template
        for placeholder in ["{thread_url}", "{tid}", "{image_url}"] {
            rendered = rendered.replacingOccurrences(of: placeholder, with: "https://example.com/thread/1")
        }
        if rendered.contains("{") || rendered.contains("}") { return false }
        return isValidHttpUrl(rendered)
    }

    /// normalized_host 逐字：无端口/路径/查询的纯 host
    static func normalizedHost(_ host: String) -> String? {
        let trimmed = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        if trimmed.isEmpty || trimmed.contains("/") || trimmed.contains(" ") { return nil }
        guard isValidHttpUrl("https://\(trimmed)"),
              let u = URL(string: "https://\(trimmed)"),
              u.port == nil, u.query == nil,
              u.path.isEmpty || u.path == "/"
        else { return nil }
        return u.host?.lowercased()
    }

    /// registrable_domain 逐字（引擎简化版：末两段；非完整 PSL）
    static func registrableDomain(_ host: String) -> String {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let labels = h.split(separator: ".").filter { !$0.isEmpty }
        if labels.count <= 2 { return h }
        return labels.suffix(2).joined(separator: ".")
    }

    static func normalizeHostKey(_ host: String) -> String {
        host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    }
}

// MARK: - 快照（SnapshotBuilder.push 语义）

public struct ShtRecipeSnapshot: Equatable {
    /// v1 生效配方，键 = 规范化小写 host
    public let recipes: [String: ShtImgRecipe]
    /// v0 终结标记，键 = host，值 = status（dead/invalid）
    public let disabled: [String: String]

    public static let empty = ShtRecipeSnapshot(recipes: [:], disabled: [:])

    public func recipe(forHost host: String) -> ShtImgRecipe? {
        recipes[ShtImgRecipe.normalizeHostKey(host)]
    }

    public func isDisabled(_ host: String) -> Bool {
        disabled[ShtImgRecipe.normalizeHostKey(host)] != nil
    }
}

public enum ShtRecipeSnapshotBuilder {

    /// 行语义逐字：v0 后到覆盖先到（并撤销该 host 之前的 v1）；v1 与 v0 冲突 → v0 胜；
    /// 同 host 重复 v1 → 保持第一行；其余版本/无效行跳过。
    public static func build(from rows: [Row]) -> ShtRecipeSnapshot {
        var recipes: [String: ShtImgRecipe] = [:]
        var disabled: [String: String] = [:]
        var seen: [String: Int] = [:]   // 0 = v0 已见, 1 = v1 已见
        for r in rows {
            let key = ShtImgRecipe.normalizeHostKey(r.s("host"))
            if key.isEmpty { continue }
            let version = Int(r.i("recipe_version"))
            let json = r.s("recipe_json")
            switch version {
            case 0:
                // 终结标记：JSON 里读 status，dead/invalid 才入 disabled
                guard let data = json.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
                      let status = obj["status"] as? String,
                      status == "dead" || status == "invalid"
                else { continue }
                if seen[key] != nil {
                    recipes.removeValue(forKey: key)
                    disabled.removeValue(forKey: key)
                }
                seen[key] = 0
                disabled[key] = status
            case 1:
                if seen[key] == 0 { continue }          // v0 胜
                if seen[key] == 1 { continue }          // 首 v1 胜
                guard let recipe = ShtImgRecipe.parse(host: key, version: 1, json: json)
                else { continue }
                seen[key] = 1
                recipes[key] = recipe
            default:
                continue
            }
        }
        return ShtRecipeSnapshot(recipes: recipes, disabled: disabled)
    }
}
