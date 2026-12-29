import UIKit
import CryptoKit
import JDLVCore

/// 图片加载协议（P7 图片管线入口; kind 决定桶与头）
/// R4 P4：maxPixel = 解码像素上限（最长边像素，0 = 不限全尺寸；灯箱/全屏用 0）。
/// AspectImage/PosterImage 按实际 frame×scale 计算 maxPixel 传入。
protocol ImageLoading {
    func image(url: String, kind: CdnKind, half: Int, maxPixel: Int) async -> UIImage?
}

extension ImageLoading {
    /// 兼容旧调用点（未关心像素上限的调用 → 全尺寸单次解码）
    func image(url: String, kind: CdnKind, half: Int) async -> UIImage? {
        await image(url: url, kind: kind, half: half, maxPixel: 0)
    }
}

/// 拉取失败（对齐 Android 拦截器链的失败分支: shell(code,msg) / IOException）
struct FetchFailure: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// 传输层失败（超时/DNS/连接重置等网络层错误; 404 等 HTTP 状态不算）——
/// verifiedJdbFetch 据此触发备用图床重试（R7-P5 A2）
struct TransportFailure: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// R7-P5 A3 负缓存: 失败 URL 30s 内直接拦下不再发请求 —— 熔断要连败 3 次才冷却,
/// 滚动中首败后的逐帧重试仍会拖慢页面（任务 06 步骤 3）; 手动重试 clear 后放行。
final class FailedURLCache {
    static let TTL: TimeInterval = 30
    private var map: [String: Date] = [:]
    private let lock = NSLock()

    func mark(_ u: String, at: Date = Date()) {
        lock.lock(); map[u] = at; lock.unlock()
    }

    /// now 可注入（测试用）; 过期条目惰性清除
    func isBlocked(_ u: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = map[u] else { return false }
        if now.timeIntervalSince(t) >= Self.TTL {
            map.removeValue(forKey: u)
            return false
        }
        return true
    }

    func clear(_ u: String) {
        lock.lock(); map.removeValue(forKey: u); lock.unlock()
    }
}

/**
 * 图片管线（对齐 Android CdnRewrite.client 拦截器链 + Coil 磁盘缓存）:
 *  ① 直连失败自动代理回退（ProxyFallbackInterceptor 语义: IOException / 403+5xx
 *     → 代理重试一次; 成功后 10 分钟"优先代理"窗口; 代理也不通 → 2 分钟静音,
 *     仅图片加载 respectMute=true, 嗅探不静音）;
 *  ② 每个请求注入 DESKTOP_UA + refererFor(url)（UA+Referer 拦截器）;
 *  ③ jdb 图床: deobfuscateAuto + isImageMagic + 备用图床重试（DecodeVerifyInterceptor
 *     语义; 回退/早退路径的响应同样过解码/魔数验证 —— ★ S10-P0b 头像 31 连挂根因）;
 *  98t 图床: CdnRewrite.rewrite() 用嗅探到的 shtHost 做 withHost 替换（仅换 host）。
 *
 * 缓存: 内存 NSCache（≤100MB）+ 磁盘 LRU（Caches/jdlv_img/, imageCacheMb 默认
 * 128MB / imageCacheDays 默认 30 天, 0=不过期）; 同 URL 去重（in-flight Task 复用）;
 * 滚动取消 cancel(for:)。
 *
 * ★ iOS 简化（已记录移植报告）:
 *  1. DoH 解析结果暂不接入 URLSession（自定义 SNI/证书校验需 session delegate,
 *     本期不做）—— 请求走系统 DNS; DoHResolver 已实现并导出 resolve(host)。
 *  2. 代理回退路径的 404/502: Android 早退路径直接 fallbackOrThrow 抛错（无备用
 *     图床重试）; iOS 统一返回响应由 404/410→备用图床重试路径处理（与直连路径一致）。
 *  3. Android 解码替换 body 后移除 Content-Length/ETag/Last-Modified/Content-Encoding
 *     四头 —— iOS 侧 URLSession 缓存整体禁用（urlCache=nil + reloadIgnoringLocalCacheData）,
 *     磁盘缓存只存解码后字节, 不存在 304 复用错版本/头不匹配问题。
 */
final class ImagePipeline: ImageLoading {
    static let shared = ImagePipeline()

    // MARK: - 缓存

    /// 内存 NSCache（R4 P4：128MB / countLimit 200; cost = 位图字节 w*h*4；内存告警全清）
    private let memCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 128 * 1024 * 1024
        c.countLimit = 200
        return c
    }()

    /// 内存告警 observer token（deinit 移除；singleton 常驻，防御性清理）
    private var memWarnToken: NSObjectProtocol?

    private let diskLock = NSLock()
    private var lastCleanupAt: Int64 = 0
    private static let CLEANUP_INTERVAL_MS: Int64 = 5 * 60_000

    private var cacheDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("jdlv_img", isDirectory: true)
    }

    // MARK: - in-flight 去重（R5 P2：确定性移除）

    private let inflightGate = InflightGate<String, Data>()
    /// R7-P5 A3: 失败 URL 负缓存（TTL 30s; 手动重试 clear）
    private let negativeCache = FailedURLCache()

    // MARK: - URLSession 池（jdb/98t 各自代理开关; 关闭直连）

    private let sessionLock = NSLock()
    private var sessions: [String: URLSession] = [:]

    /// 网络抓取并发上限（R4 P4：AsyncSemaphore(4)；含磁盘读以外的全部网络等待）
    private static let fetchGate = AsyncSemaphore(4)

    private init() {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        cleanupDiskIfNeeded()
        // R4 P4：系统内存告警 → 全清内存缓存（§6.3）
        memWarnToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.memCache.removeAllObjects()
            }
    }

    deinit {
        if let t = memWarnToken {
            NotificationCenter.default.removeObserver(t)
        }
    }

    // MARK: - 入口（协议方法）

    /// 图片加载: kind 决定桶与头; half = coverHalf 模式（0 右半 / 1 左半 / 2 整张）。
    /// R4 P4：maxPixel = 降采样上限（最长边像素；0 = 不限）。磁盘读与解码全部在后台线程，
    /// 单次降采样解码（CGImageSourceCreateThumbnailAtIndex），不再全尺寸 UIImage(data:)。
    /// 冷却判定用**重写后的最终 URL**（Android Img.url 语义）。
    /// R6 PHASE2：maxPixel 按 256px 档位量化（微几何变化不换缓存键）；ticket = 视图
    /// 身份票（同 URL 多视图各持一票，onDisappear 撤销自己的票，绝不波及他视图）。
    /// 协议 witness（4 参）：Swift 协议符合不允许默认参数参位 —— ticket 版另载。
    func image(url: String, kind: CdnKind, half: Int, maxPixel: Int) async -> UIImage? {
        await image(url: url, kind: kind, half: half, maxPixel: maxPixel, ticket: nil, ctx: nil)
    }

    func image(url: String, kind: CdnKind, half: Int, maxPixel: Int,
               ticket: UUID?) async -> UIImage? {
        await image(url: url, kind: kind, half: half, maxPixel: maxPixel, ticket: ticket, ctx: nil)
    }

    /// ★ R9: ctx = 98t 图片线程上下文（Referer 模板渲染用；jdb 图片位恒 nil）
    func image(url: String, kind: CdnKind, half: Int, maxPixel: Int,
               ticket: UUID?, ctx: ImgThreadCtx?) async -> UIImage? {
        #if DEBUG
        if TestImages.enabled() { return TestImages.testImage(for: url) }
        #endif
        let maxPixel = Self.quantizeMaxPixel(maxPixel)
        // guarded: 无效 URL 不发请求（绝不把裸 id 当 URL）
        guard let g = ImgBreaker.guarded(url) else { return nil }
        let u = CdnRewrite.rewrite(g)
        if u.isEmpty { return nil }
        if ImgBreaker.shared.isBucketCooling(kind.bucket) { return nil }
        if ImgBreaker.shared.isUrlCooling(u) { return nil }
        // R7-P5 A3: 负缓存命中直接失败（键 = 重写后 URL, 与熔断冷却同键）
        if negativeCache.isBlocked(u) { return nil }
        // R4 P4：变体缓存键 u|maxPixel|half —— 命中即最终图（含半图裁切，免重复裁）
        let mkey = Self.memKey(u, maxPixel, half)
        if let hit = memCache.object(forKey: mkey as NSString) {
            return hit
        }
        // R4 P4：磁盘读 + 降采样解码都在 utility 后台（绝不主线程 Data(contentsOf:)/解码）
        if let img = await loadFromDisk(u, maxPixel: maxPixel) {
            return cacheVariant(mkey, img, half: half)
        }
        let entry = inflightGate.entry(u, interest: ticket) { [weak self] in
            guard let self else { throw FetchFailure("pipeline deallocated") }
            // R4 P4：网络抓取并发上限 4（等待者不占许可；被取消的任务恢复后立即释放）
            await Self.fetchGate.acquire()
            defer { Self.fetchGate.release() }
            if Task.isCancelled { throw CancellationError() }
            return try await self.loadNetwork(u, kind, ctx: ctx, original: g)
        }
        // R6 PHASE2：本视图 await 结束（成功/失败/取消，函数退出路径全覆盖）即撤销自己的兴趣票
        defer { if let t = ticket { inflightGate.leave(u, interest: t) } }
        do {
            let data = try await entry.value
            guard let img = await decodeDetached(data, maxPixel: maxPixel) else {
                ImgBreaker.shared.recordFailure(u, error: "ImageDataInvalid")
                negativeCache.mark(u)
                return nil
            }
            ImgBreaker.shared.recordSuccess(u)
            negativeCache.clear(u)
            return cacheVariant(mkey, img, half: half)
        } catch is CancellationError {
            return nil
        } catch {
            // 取消不算失败（Android Coil 取消不进 onError）
            if Task.isCancelled { return nil }
            ImgBreaker.shared.recordFailure(u, error: String(describing: type(of: error)))
            negativeCache.mark(u)
            return nil
        }
    }

    // MARK: - R4 P4 降采样辅助

    /// 内存缓存键：URL|最大像素|半图模式（§6.3 缓存键 u|maxPixel|half）
    private static func memKey(_ u: String, _ maxPixel: Int, _ half: Int) -> String {
        "\(u)|\(maxPixel)|\(half)"
    }

    /// R6 PHASE2：解码上限按 256px 档位向上量化（0 = 不限，保持不变）。
    /// 亚像素/布局微抖不再生成新缓存键；同档位共享内存缓存与一次降采样解码。
    static func quantizeMaxPixel(_ v: Int) -> Int {
        guard v > 0 else { return 0 }
        return ((v + 255) / 256) * 256
    }

    /// 半图裁切（对降采样后的缩略图裁，绝不对原图）+ 写入变体缓存
    private func cacheVariant(_ mkey: String, _ decoded: UIImage, half: Int) -> UIImage {
        let final = applyHalf(decoded, half)
        memCache.setObject(final, forKey: mkey as NSString, cost: pixelCost(final))
        return final
    }

    /// 磁盘读 + 降采样解码（Task.detached utility；磁盘 I/O 与解码都离主线程）。
    /// 坏缓存（可读但解码失败）删除文件后返回 nil → 调用方继续走网络（原语义保留）。
    private func loadFromDisk(_ u: String, maxPixel: Int) async -> UIImage? {
        await Task.detached(priority: .utility) { [weak self] in
            guard let self, let data = self.diskRead(u) else { return nil }
            if let img = ImageDecoder.downsample(data, maxPixel: maxPixel) { return img }
            try? FileManager.default.removeItem(at: self.diskURL(u))   // 坏缓存清除
            return nil
        }.value
    }

    /// 网络字节 → 降采样位图（Task.detached；解码不占主线程）
    private func decodeDetached(_ data: Data, maxPixel: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            ImageDecoder.downsample(data, maxPixel: maxPixel)
        }.value
    }

    /// 滚动取消（R6 PHASE2 重写）：撤销该视图 ticket 的一票兴趣；同 URL 其他等待方
    /// 各持独立票不受影响；全部兴趣离开才取消共享任务（修 R4 版「取消波及全部
    /// 等待方」的互杀缺陷 —— 滚动时同图不再互相打失败态）。
    func cancel(for url: String, ticket: UUID) {
        guard let g = ImgBreaker.guarded(url) else { return }
        let key = CdnRewrite.rewrite(g)
        inflightGate.leave(key, interest: ticket)
    }

    /// 手动重试绕过负缓存（R7-P5: PosterImage/AspectImage/ZoomableImage retryKey 侧调用;
    /// 键与 image() 一致 —— 重写后 URL）
    func clearNegativeCache(for url: String) {
        guard let g = ImgBreaker.guarded(url) else { return }
        negativeCache.clear(CdnRewrite.rewrite(g))
    }

    // MARK: - 网络层（含解码/验证/备用图床）

    /// in-flight 任务体: 拉取 + (jdb) 解码/魔数验证/备用图床重试; 成功即写两级缓存。
    /// ★ R9: 98t/外部图床先查配方（disabled/冷却跳过；URL 改写；headers 注入）。
    /// original = CdnRewrite.rewrite 之前的原始 URL（★ R9: 配方按原 host 查找 ——
    /// shtHost 嗅探会把 98t 图床 host 换成镜像，换后 host 会全部脱靶；配方命中时
    /// 以原 URL 为基做配方改写并注入配方头，未命中保持既有嗅探/直连行为）
    private func loadNetwork(_ u: String, _ kind: CdnKind, ctx: ImgThreadCtx? = nil,
                             original: String? = nil) async throws -> Data {
        // 解码归属按单一分类判定（★ S12-P2 硬规则: 解码看字节不看域名 + kindOf 判定;
        // SHT/EXTERNAL 绝不解码、绝不重写）
        if CdnRewrite.isJdbImgUrl(u) {
            let data = try await verifiedJdbFetch(u, kind)
            cacheWrite(u, data)
            return data
        }
        // ★ R9: 引擎图片配方路径（per-host headers/Referer 模板/同域改写）
        let lookup = original ?? u
        let host = CdnRewrite.hostOnly(lookup).lowercased()
        var target = u
        var headers: [String: String]? = nil
        if !host.isEmpty {
            await ShtImgRecipes.shared.ensureLoaded()
            if ShtImgRecipes.shared.isDisabled(host) {
                throw FetchFailure("sht host disabled: \(host)")
            }
            if ShtImgRecipes.shared.isCooling(host) {
                throw FetchFailure("sht host cooling: \(host)")
            }
            if let recipe = ShtImgRecipes.shared.recipe(forHost: host) {
                if let rewritten = recipe.rewriteUrl(lookup) { target = rewritten }
                headers = ShtImgRecipes.shared.requestHeaders(
                    for: recipe, ctx: ctx, fallbackReferer: CdnRewrite.refererFor(target))
            }
        }
        do {
            let (data, code) = try await fetchRaw(url: target, kind: kind, headers: headers)
            guard (200..<300).contains(code) else {
                if !host.isEmpty { ShtImgRecipes.shared.markFailure(host: host, code: code) }
                throw FetchFailure("HTTP \(code)")
            }
            // T09 可选加固：非 jdb 图片成功响应写缓存前也要过图片魔数，避免 HTML 防盗链页污染图片磁盘负缓存。
            // 放到最外层非 jdb 路径：不改变请求/改写/头/lookup 行为，只拦截非图片内容。
            guard CdnRewrite.isImageMagic(data) else {
                throw FetchFailure("non-image response body")
            }
            if !host.isEmpty { ShtImgRecipes.shared.markSuccess(host: host) }
            cacheWrite(u, data)
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 传输层失败（fetchRaw 已做过代理回退）→ host 冷却 10min
            if !host.isEmpty { ShtImgRecipes.shared.markFailure(host: host, code: nil, transport: true) }
            throw error
        }
    }

    /// jdb 图片: 404/410 → 备用图床; 解码/魔数不过 → 备用图床重试一次;
    /// 传输失败（超时/DNS/重置）→ 备用图床重试一次（R7-P5 A2: 原直接上抛,
    /// 无代理时 c0 头像全灭而封面不受影响 —— 传输层错误同样该换图床）
    private func verifiedJdbFetch(_ u: String, _ kind: CdnKind) async throws -> Data {
        do {
            return try await jdbVerifyCore(u, kind)
        } catch let e as TransportFailure {
            guard let altUrl = CdnRewrite.altJdbImgUrl(u) else {
                altMark(false, "transport no-alt", url: u)
                throw e
            }
            if let (d, _) = try? await fetchRaw(url: altUrl, kind: kind),
               let dec = verifiedData(d) {
                altMark(true, "transport", url: u)
                return dec
            }
            altMark(false, "transport alt-fail", url: u)
            throw e
        }
    }

    /// 主体: 一次 fetchRaw + 404/410 换床 + 解码失败换床（transport 由外层捕获）
    private func jdbVerifyCore(_ u: String, _ kind: CdnKind) async throws -> Data {
        let (data, code) = try await fetchRaw(url: u, kind: kind)
        if code == 404 || code == 410 {
            guard let altUrl = CdnRewrite.altJdbImgUrl(u) else {
                altMark(false, "alt unreachable (code=\(code))", url: u)
                throw FetchFailure("alt unreachable (code=\(code))")
            }
            if let (d, _) = try? await fetchRaw(url: altUrl, kind: kind),
               let dec = verifiedData(d) {
                altMark(true, "code=\(code)", url: u)
                return dec
            }
            altMark(false, "alt unreachable (code=\(code))", url: u)
            throw FetchFailure("alt unreachable (code=\(code))")
        }
        let dec = CdnRewrite.deobfuscateAuto(data)
        if CdnRewrite.isImageMagic(dec) { return dec }
        // 解码/验证失败 → 备用图床重试一次（独立新请求, 重试结果同样过校验）
        guard let altUrl = CdnRewrite.altJdbImgUrl(u) else {
            altMark(false, "no alt cdn", url: u)
            throw FetchFailure("no alt cdn (code=\(code))")
        }
        if let (d, _) = try? await fetchRaw(url: altUrl, kind: kind),
           let dec2 = verifiedData(d) {
            altMark(true, "decode fail", url: u)
            return dec2
        }
        altMark(false, "alt verify failed", url: u)
        throw FetchFailure("alt verify failed")
    }

    /// 读 body → 自适应解码 → 魔数验证; 不过关返回 nil（Android verified()）
    private func verifiedData(_ data: Data) -> Data? {
        let dec = CdnRewrite.deobfuscateAuto(data)
        return CdnRewrite.isImageMagic(dec) ? dec : nil
    }

    /// 备用图床打点: 区分"主图床 404/解码失败但备用成功"与"彻底失败"（★ S12-P2, 载荷逐字）
    private func altMark(_ ok: Bool, _ why: String, url: String) {
        let altKind = url.lowercased().contains("spfcas") ? "web" : "app"
        Perf.mark("img.err",
                  "alt=\(altKind) ok=\(ok ? 1 : 0) why=\(why) host=\(CdnRewrite.hostOnly(url))")
    }

    // MARK: - 直连失败自动代理回退（ProxyFallbackInterceptor 语义）

    private enum AttemptResult {
        case response(Data, Int)
        case transport(String)
    }

    /// 单次尝试（transport 错误折叠为 .transport, 取消原样上抛）
    /// ★ R9: headers = 配方头（UA/Accept-Language/Referer 覆盖 + 白名单头注入）
    private func attempt(_ url: String, kind: CdnKind, proxied: Bool,
                         timeout: TimeInterval = 12,
                         headers: [String: String]? = nil) async throws -> AttemptResult {
        guard let req = Self.makeRequest(url, timeout: timeout, extraHeaders: headers) else {
            return .transport("bad url")
        }
        let session = self.session(forKind: kind, proxied: proxied)
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return .response(data, code)
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let name = String(describing: type(of: error))
            return .transport("\(name): \(error.localizedDescription.prefix(80))")
        }
    }

    /**
     * 带代理回退的原始拉取（不解码）:
     * ① 代理窗口早退: now < preferProxyUntil 且 wantProxy(url) → 直接走代理
     *    （★ S11-P7: 早退路径同样按图床开关取用 —— 对应开关已关 → 不走代理, 落直连）;
     * ② 直连: 403/5xx → 关闭并回退; 回退不通 → 空体响应形态返回（绝不二次 proceed）;
     * ③ 直连传输失败 → 回退一次; 无代理或代理也不通 → 原样抛出（不吞）。
     */
    func fetchRaw(url: String, kind: CdnKind, respectMute: Bool = true,
                  headers: [String: String]? = nil) async throws -> (Data, Int) {
        // ① 代理窗口早退
        if Perf.nowMs() < CdnRewrite.preferProxyUntil, CdnRewrite.wantProxy(url) {
            if case .response(let data, let code) = try await attempt(url, kind: kind, proxied: true, headers: headers) {
                return (data, code)
            }
            // 早退代理失败 → 落直连
        }
        // ② 直连
        switch try await attempt(url, kind: kind, proxied: false, headers: headers) {
        case .response(let data, let code):
            if code == 403 || code >= 500 {
                if let fb = try await fallback(url: url, kind: kind, respectMute: respectMute, headers: headers) {
                    return fb
                }
                // 空体响应形态返回（对齐 Android: resp.newBuilder().body(空体).build()）
                return (Data(), code)
            }
            return (data, code)
        case .transport(let msg):
            // ③ 直连网络层失败 → 代理回退; 无代理或代理也不通 → 原样抛出
            if let fb = try await fallback(url: url, kind: kind, respectMute: respectMute, headers: headers) {
                return fb
            }
            // R7-P5: 抛 TransportFailure —— verifiedJdbFetch 据此换备用图床
            throw TransportFailure(msg)
        }
    }

    /// 代理回退一次（Android ProxyFallbackInterceptor.fallback）:
    /// - 开关关闭 → 直接不做代理回退;
    /// - respectMute 且静音期内 → null（图片加载静音; 嗅探 respectMute=false 每次都尽力）;
    /// - 成功 → preferProxyUntil = now + 10 分钟; 404/502 或失败 → 静音 2 分钟。
    private func fallback(url: String, kind: CdnKind, respectMute: Bool,
                          headers: [String: String]? = nil) async throws -> (Data, Int)? {
        guard CdnRewrite.wantProxy(url) else { return nil }
        if respectMute && Perf.nowMs() < CdnRewrite.fallbackBlockedUntil { return nil }
        if case .response(let data, let code) = try await attempt(url, kind: kind, proxied: true, timeout: 10, headers: headers) {
            if (200..<300).contains(code) {
                CdnRewrite.preferProxyUntil = Perf.nowMs() + 10 * 60_000
                return (data, code)
            }
        }
        CdnRewrite.fallbackBlockedUntil = Perf.nowMs() + 2 * 60_000
        return nil
    }

    // MARK: - 请求构造（UA + Referer 拦截器语义）

    /// 每个请求注入 DESKTOP_UA + refererFor(url)（值逐字; cookie 供嗅探 _safe 流程）
    static func makeRequest(_ url: String, timeout: TimeInterval = 12,
                            cookie: String? = nil,
                            extraHeaders: [String: String]? = nil) -> URLRequest? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = timeout
        req.setValue(CdnRewrite.DESKTOP_UA, forHTTPHeaderField: "User-Agent")
        req.setValue(CdnRewrite.refererFor(url), forHTTPHeaderField: "Referer")
        if let cookie { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        // ★ R9: 配方头覆盖默认值（UA/Referer/白名单头）
        for (name, value) in (extraHeaders ?? [:]) {
            req.setValue(value, forHTTPHeaderField: name)
        }
        return req
    }

    // MARK: - URLSession 池

    /// 按 URL 取会话（嗅探用; 8s 单次调用超时对齐 Android sniffClient callTimeout）
    func session(forURL url: String, sniff: Bool = false) -> URLSession {
        let kind = CdnRewrite.kindOf(url)
        let proxied = CdnRewrite.wantProxy(url)
        return session(forKind: kind, proxied: proxied, sniff: sniff)
    }

    /// 会话按 (图床组, 是否代理, 是否嗅探) 缓存; 代理开关注入
    /// connectionProxyDictionary（jdb → proxyCdnJdb / sht → proxyCdnSht, 关闭直连;
    /// 设置热生效经 CdnRewrite.invalidate() → evictSessions 重建）。
    /// 超时对齐 Android 主 client: connect 12s / read 30s。
    func session(forKind kind: CdnKind, proxied: Bool, sniff: Bool = false) -> URLSession {
        let group = kind.isJdb ? "jdb" : (kind == .sht ? "sht" : "ext")
        let key = "\(group)|\(proxied ? 1 : 0)|\(sniff ? 1 : 0)"
        sessionLock.lock()
        if let s = sessions[key] {
            sessionLock.unlock()
            return s
        }
        sessionLock.unlock()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil                       // 自管磁盘缓存; 杜绝 304 复用错版本
        cfg.timeoutIntervalForRequest = sniff ? 8 : 12
        cfg.timeoutIntervalForResource = 30
        if proxied, let pa = CdnRewrite.proxyAddr() {
            // CFNetwork 代理键的字符串字面量（iOS 未导出 HTTPS 常量, 用原始键名）
            cfg.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": pa.host,
                "HTTPPort": pa.port,
                "HTTPSEnable": 1,
                "HTTPSProxy": pa.host,
                "HTTPSPort": pa.port,
            ]
        }
        let s = URLSession(configuration: cfg)
        sessionLock.lock()
        if let existing = sessions[key] {        // 双检（并发创建时复用先到者）
            sessionLock.unlock()
            s.invalidateAndCancel()
            return existing
        }
        sessions[key] = s
        sessionLock.unlock()
        return s
    }

    /// 旧代理连接全部作废（Android connectionPool.evictAll 对位; iOS 无 evictAll,
    /// 按"当前任务继续完成 + 新请求走新会话"处理）
    func evictSessions() {
        sessionLock.lock()
        let old = Array(sessions.values)
        sessions.removeAll()
        sessionLock.unlock()
        for s in old { s.finishTasksAndInvalidate() }
    }

    // MARK: - 缓存读写

    /// R4 P4：只落磁盘（原始字节共享给所有 maxPixel 变体）；内存缓存由调用方按
    /// 变体键（降采样+半图后）写入，不再在此处全尺寸解码。
    private func cacheWrite(_ u: String, _ data: Data) {
        diskWrite(u, data)
    }

    /// R4 P4：cost = 位图字节 w*h*4（§6.3）
    private func pixelCost(_ img: UIImage) -> Int {
        guard let cg = img.cgImage else { return 1 }
        return cg.width * cg.height * 4
    }

    private func diskURL(_ key: String) -> URL {
        cacheDir.appendingPathComponent(sha256Hex(key))
    }

    private func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func diskRead(_ key: String) -> Data? {
        let url = diskURL(key)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mod = attrs[.modificationDate] as? Date else { return nil }
        // imageCacheDays: 按文件时间过期; 0 = 不过期（Android 注释逐字）
        let days = CdnRewrite.settings().imageCacheDays
        if days > 0 && Date().timeIntervalSince(mod) > Double(days) * 86400 {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return try? Data(contentsOf: url)
    }

    private func diskWrite(_ key: String, _ data: Data) {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? data.write(to: diskURL(key), options: .atomic)
        cleanupDiskIfNeeded()
    }

    /// LRU/过期清理: imageCacheMb 超限按修改时间最旧先删; imageCacheDays 过期删除
    /// （0 = 不过期）。每次写入至多触发一次（5 分钟节流）。
    private func cleanupDiskIfNeeded() {
        diskLock.lock()
        let now = Perf.nowMs()
        if now - lastCleanupAt < Self.CLEANUP_INTERVAL_MS {
            diskLock.unlock()
            return
        }
        lastCleanupAt = now
        diskLock.unlock()
        let dir = cacheDir
        DispatchQueue.global(qos: .utility).async {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
            else { return }
            var items: [(url: URL, size: Int, mod: Date)] = []
            for f in files {
                guard let vals = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                else { continue }
                items.append((f, vals.fileSize ?? 0, vals.contentModificationDate ?? Date()))
            }
            let days = CdnRewrite.settings().imageCacheDays
            if days > 0 {
                let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
                for it in items where it.mod < cutoff {
                    try? FileManager.default.removeItem(at: it.url)
                }
                items.removeAll { $0.mod < cutoff }
            }
            let mb = CdnRewrite.settings().imageCacheMb
            guard mb > 0 else { return }   // 0 = 不限
            let limit = Int64(mb) * 1024 * 1024
            var total = items.reduce(Int64(0)) { $0 + Int64($1.size) }
            guard total > limit else { return }
            for it in items.sorted(by: { $0.mod < $1.mod }) {   // LRU: 最旧先删
                try? FileManager.default.removeItem(at: it.url)
                total -= Int64(it.size)
                if total <= limit { break }
            }
        }
    }

    // MARK: - 半图裁切（CoverHalf 消费）

    /// mode: 0 右半 / 1 左半 / 2 整张; 条件/异常回原图（Android CoverHalf.transform 语义）
    private func applyHalf(_ img: UIImage, _ half: Int) -> UIImage {
        guard let cg = img.cgImage,
              let rect = CoverHalf.cropRect(cw: cg.width, ch: cg.height, mode: half),
              let cut = cg.cropping(to: rect) else { return img }
        return UIImage(cgImage: cut, scale: img.scale, orientation: img.imageOrientation)
    }
}

// MARK: - InflightGate（R5 P2：in-flight 去重门，泛型抽出可独立单测）

/// 同键并发 → 复用同一 Task；任务体退出（成功/失败/取消）时在同一 Task 内
/// 确定性移除条目（defer 先于任何等待者恢复）—— 杜绝 R4 版「观察者 Task 与
/// finishInflight 竞态 → 已完成条目残留（Task 持有结果 = 内存泄漏）」。
///
/// 等待者语义（R6 PHASE2 重写）：多等待方共享同一 Task，各持一张兴趣票
/// （interest UUID，视图身份）；撤销自己的一票绝不波及他方，全部兴趣离开才
/// 取消共享任务。条目移除后同键新请求起新任务（成功后由磁盘缓存承接，不重发网络请求）。
final class InflightGate<Key: Hashable, Value: Sendable>: @unchecked Sendable {

    /// 字典条目：身份用于移除比对（Task 不可 == 比较）；onExit 必须先于 Task 创建
    /// 装配（R6 CI 实证：极速 body 可在装配完成前退出，迟到装配的钩子永不触发 →
    /// 条目泄漏），bodyExited 标记让插入方在锁内复查补删。
    private final class Entry: @unchecked Sendable {
        var task: Task<Value, Error>!
        var onExit: (@Sendable () -> Void)?
        /// R6 PHASE2：等待方兴趣集合（每视图一张票；Set 语义幂等，重复登记/撤销无害）
        var interests: Set<UUID> = []
        /// 任务体已退出（defer 触发过；装配期间即退出时由插入方补删）
        private(set) var bodyExited = false
        /// 任务体退出时（defer；先于等待者恢复）调用，恰好一次
        func bodyDidExit() {
            bodyExited = true
            onExit?()
        }
    }

    private let lock = NSLock()
    private var inflight: [Key: Entry] = [:]

    /// 取条目：同键在飞 → 复用其 Task 并登记兴趣；否则用 body 新建（interest 非空时
    /// 作为初始兴趣）。body 退出时自动移除本条目（确定性路径），调用方无需手工 finish。
    /// interest = 视图身份票（R6 PHASE2）；nil = 旧语义（无兴趣记账，仅共享任务）。
    func entry(_ key: Key, interest: UUID? = nil,
               body: @escaping @Sendable () async throws -> Value) -> Task<Value, Error> {
        lock.lock()
        if let e = inflight[key] {
            if let i = interest { e.interests.insert(i) }
            let t = e.task!   // 装配不变量：入字典前 task 已赋值
            lock.unlock()
            return t
        }
        // 锁内装配新条目并立即入字典：R6 CI 实证「锁外 makeEntry + 双检」的窗口内
        // 多个未命中者各自起任务，输者虽被 cancel 但任务体不感知取消照样执行
        // （InflightGateTests 计数 2≠1）。Task 体在独立执行器上运行，装配期间持锁
        // 不构成死锁（极速退出的 body 会在本线程放锁后完成 removeEntry）。
        let e = makeEntry(key: key, body: body, interest: interest)
        inflight[key] = e
        // 极速 body 可能在本调用持锁期间就完成退出（onExit 因身份比对失败为 no-op）
        // → 入字典后立刻复查退出标记补删，绝不让已完成的条目残留在字典里。
        if e.bodyExited {
            inflight.removeValue(forKey: key)
        }
        lock.unlock()
        return e.task!
    }

    private func makeEntry(key: Key, body: @escaping @Sendable () async throws -> Value,
                           interest: UUID?) -> Entry {
        let e = Entry()
        if let i = interest { e.interests.insert(i) }
        // R6：退出钩子先于 Task 创建装配 —— body 完成与装配完成可并发，
        // 迟到装配的钩子会漏删条目（InflightGateTests:110 has==true 证据）。
        e.onExit = { [weak self] in self?.removeEntry(key, entry: e) }
        let task = Task<Value, Error> { [weak self, weak e] in
            defer { e?.bodyDidExit() }
            guard let self else {
                throw NSError(domain: "InflightGate", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "gate deallocated"])
            }
            return try await body()
        }
        e.task = task
        return e
    }

    /// R6 PHASE2：撤销一张兴趣票（幂等；onDisappear 与 await 结束路径都会调用）。
    /// 仅当兴趣集合清空（无人再关心结果）才取消共享任务并移除条目。
    func leave(_ key: Key, interest: UUID) {
        lock.lock()
        guard let e = inflight[key], e.interests.remove(interest) != nil else {
            lock.unlock()
            return
        }
        let abandoned = e.interests.isEmpty
        if abandoned { inflight.removeValue(forKey: key) }
        lock.unlock()
        if abandoned { e.task!.cancel() }
    }

    /// 取消同键在飞任务：立即移除条目（新请求不再复用被取消的任务）并取消。
    /// 任务体退出路径的 removeEntry 因身份比对失败而为 no-op。
    func cancel(_ key: Key) {
        lock.lock()
        let e = inflight.removeValue(forKey: key)
        lock.unlock()
        e?.task!.cancel()
    }

    /// 测试/诊断：键当前是否在飞（含已退出但未移除的残留条目 —— 恒应为 false）
    func has(_ key: Key) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inflight[key] != nil
    }

    private func removeEntry(_ key: Key, entry: Entry) {
        lock.lock()
        if let cur = inflight[key], cur === entry {
            inflight.removeValue(forKey: key)
        }
        lock.unlock()
    }
}
