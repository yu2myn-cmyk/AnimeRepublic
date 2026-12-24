import Foundation

// MARK: - 模型

struct AnimeChannel: Identifiable, Hashable {
    let id: String
    let name: String
    let types: [String]
    let areas: [String]
    let years: [String]
}

struct AnimeItem: Identifiable, Hashable {
    let id: String
    let name: String
    let pic: String
    var remark: String
    var year: String
    var area: String
    var cid: String = ""
    /// 聚合搜索时记录条目所属的订阅/站点，详情与播放按该源解析
    var siteSubID: String = ""
    var siteKey: String = ""
    var siteName: String = ""
    var score: String = ""
}

struct AnimePart: Hashable {
    let play: String
    let playZh: String
    let episodes: [String]
    var directURLs: [String] = []
}

struct AnimeDetail: Hashable {
    let id: String
    let name: String
    let pic: String
    let year: String
    let area: String
    let remark: String
    let actor: String
    let director: String
    let content: String
    let parts: [AnimePart]
    var score: String = ""
}

struct AnimeQuality: Hashable {
    let label: String
    let title: String
    let url: String
    let codec: String
    let fmt: String
}

/// 一个可播放的线路（已按画质拆分）
struct AnimeSource: Identifiable, Hashable {
    let id: String
    let name: String
    let play: String
    let quality: String
    let episodes: [String]
    var directURLs: [String] = []
    var drpyExt: String = ""
}

struct AnimeFilters {
    var type = ""
    var area = ""
    var year = ""
    var sort = "default"
}

enum AnimeError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

// MARK: - TLS 放行（目标站点证书与域名不匹配，等同 requests verify=False）

final class AnimeSessionDelegate: NSObject, URLSessionDelegate {
    static let shared = AnimeSessionDelegate()

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - AnimeAPI（移植自 Comic City.py：漫国动漫接口）

enum AnimeAPI {
    static let base = "https://bkbfdm.cenmo.fun"
    static let appid = "4150439554430627"
    static let reqVersion = "2024-09-24"
    static let reqKey = "ziISjqkXPsGUMRNGyWigxDGtJbfTdcGv"
    static let reqIV = "WonrnVkxeIxDcFbv"
    static let md5Key = "UY9kxQEtk8Dn08Kr"
    static let md5IV = "J5jQnzGVRfCe4CUk"

    static let playAPI = "http://jxbfdm.cenmo.fun/?md5="
    static let playKey = "EV330AVbUcpZz5csLp6k8g4XYAqlbWG"
    static let playExpire = 600
    static let hAuthKey = "T8qW2mN6rY4pLc9V"
    static let hProofKey = "C6rX9mQ2tV7pLs4N"
    static let hProbe = "522828731F1A016B"
    static let hCheckKey = "522828731F1A016B"

    static let ua = "Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36"
    /// TVBox 客户端常用 UA（很多订阅 / 接口站点会校验 UA，非 TVBox UA 返回空或「非法访问」）
    static let tvboxUA = "okhttp/3.12.0"
    static let tvboxDalvikUA = "Dalvik/2.1.0 (Linux; U; Android 11; MI 9 Build/RKQ1.200826.002)"

    private static let rsaN = Big2048(hex: "bdb1e04c2ec2e43729b1cec63c366d0f967da905e884e6f9743bf2b760319059cc3454ac4c5aefb30ff98e405010da311651c936e0ff9bcb22b4d593f1e08612db4eab0223aa14df2cbd3c692790787c0eb63d61e33b7839a1a9933279552d8c478c016c06ec77dfa2996181be1778b67c641294af31d166f05bb4a2458b52cb36f3a1aca6c5cf4394f4bbec321332fb71f7bda9f1364e5b008d988055ac958828f89ee543d224c4418b873a2abe39f3f56f822ce77aefc91140c8dee0bdfb7133d38c6a2a31a9d588cb570640e6c1ac5eac2566d85be351933ce97b8cf91498b29cff8bace433dfabb99834b1e8b4ab63052ea093d1f63f166f012bcab2791d")
    private static let rsaD = Big2048(hex: "11b2607c7af84f961ddbaab0afb95c1f5228d2f5ec2549ef07baf7ffc7879831e86d116129966a3a48493dce1e2a1450f40619417768213ea8343aa09cb6178bf6cdb602731550f12919566370ff775e0b7950ecaae847650901eaeb908a33bf9c852134d4c886be644aeedfcdbe1ed2d773f68fcc70575ac51da912626e8700a8e68844ff3d4ea3e3c2d8e1a25d1b95a019b819672405d3e2d57c8aff99c83667049173750340e72f3aa548c052caa156cf792541c2972bd285a038cb2f49216b552acb3e58bf9603fed19e0bb8c366b2e67d2ac93973855da1d95d7879c9f90bada851933e625c43f43ea815a6ee0b1ad55142d9df6c590b90d332c630c279")
    private static let mont = MontCtx(modulus: rsaN)

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: AnimeSessionDelegate.shared, delegateQueue: nil)
    }()

    // MARK: 缓存

    private static let lock = NSLock()
    private static var tokenCache = TokenStore()
    private static var addrCache = AddrStore()
    private static var qualCache = QualStore()
    private static var detailCache: [String: AnimeDetail] = [:]

    // MARK: 响应解密

    private static func parseResponse(_ text: String) throws -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        let parts = trimmed.components(separatedBy: ".")
        guard parts.count == 2,
              let cipherData = Data(base64Encoded: parts[0]),
              let aesData = Data(base64Encoded: parts[1]) else {
            throw AnimeError.message("接口返回无效密文")
        }
        let cipher = Big2048(bytes: cipherData)
        let plainBig = mont.pow(cipher, rsaD)
        let raw = [UInt8](plainBig.toBytes())
        var i = 2
        while i + 17 <= raw.count && raw[i] != 0 { i += 1 }
        guard i + 17 <= raw.count else { throw AnimeError.message("会话密钥无效") }
        let key = Data(raw[(i + 1)..<(i + 17)])
        let iv = Data(key.reversed())
        guard let plain = AnimeCrypto.aesCBC(encrypt: false, data: aesData, key: key, iv: iv),
              let obj = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            throw AnimeError.message("响应解密失败")
        }
        return obj
    }

    // MARK: 基础请求

    private static func api(_ path: String, _ params: [String: String] = [:]) async throws -> [String: Any] {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        let query = params.filter { !$0.value.isEmpty }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        guard let url = URL(string: base + path + (query.isEmpty ? "" : "?" + query)) else {
            throw AnimeError.message("接口地址无效")
        }
        let ts = String(Int(Date().timeIntervalSince1970 * 1000))
        let plain = Data(("0.1.0-\(ts)-3-1.0.0-win32").utf8).base64EncodedString()
        guard let auth = AnimeCrypto.aesEncryptBase64(plain, key: reqKey, iv: reqIV) else {
            throw AnimeError.message("鉴权加密失败")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(reqVersion, forHTTPHeaderField: "x-version")
        request.setValue(appid, forHTTPHeaderField: "appid")
        request.setValue("3", forHTTPHeaderField: "system")
        request.setValue(base, forHTTPHeaderField: "requrl")
        request.setValue(ts, forHTTPHeaderField: "ts")
        request.setValue(auth, forHTTPHeaderField: "authentication")
        request.setValue(ua, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AnimeError.message("网络错误：\(error.localizedDescription)")
        }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw AnimeError.message("接口返回 HTTP \(http.statusCode)")
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AnimeError.message("接口返回为空")
        }
        return try parseResponse(text)
    }

    // MARK: 公共解析辅助

    private static func clean(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func str(_ any: Any?) -> String {
        if let s = any as? String { return s }
        if let n = any as? NSNumber { return n.stringValue }
        return ""
    }

    private static func int(_ any: Any?) -> Int {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) ?? 0 }
        return 0
    }

    private static func parseItems(_ list: [[String: Any]]) -> [AnimeItem] {
        list.compactMap { row -> AnimeItem? in
            let id = str(row["id"])
            guard !id.isEmpty else { return nil }
            return AnimeItem(id: id,
                             name: str(row["name"]),
                             pic: str(row["pic"]),
                             remark: str(row["continu"]),
                             year: str(row["year"]),
                             area: str(row["area"]),
                             cid: str(row["cid"]))
        }
    }

    // MARK: 接口

    /// 首页分类：/pc/channel?top-level=true
    static func channels() async throws -> [AnimeChannel] {
        let obj = try await api("/pc/channel", ["top-level": "true"])
        let rows = (obj["data"] as? [[String: Any]]) ?? (obj["list"] as? [[String: Any]]) ?? []
        return rows.compactMap { row in
            let cid = str(row["id"])
            let name = str(row["name"])
            guard !cid.isEmpty, !name.isEmpty else { return nil }
            let types = (row["types"] as? [Any])?.map { "\($0)" } ?? []
            let areas = (row["areas"] as? [Any])?.map { "\($0)" } ?? []
            let years = (row["years"] as? [Any])?.map { "\($0)" } ?? []
            return AnimeChannel(id: cid, name: name, types: types, areas: areas, years: years)
        }
    }

    /// 视频列表：/pc/video/list
    static func videos(channel: String, page: Int, limit: Int = 24, filters: AnimeFilters) async throws -> (items: [AnimeItem], total: Int) {
        let obj = try await api("/pc/video/list", [
            "channel": channel,
            "page": String(page),
            "limit": String(limit),
            "type": filters.type,
            "area": filters.area,
            "year": filters.year,
            "sort": filters.sort.isEmpty ? "default" : filters.sort
        ])
        let data = obj["data"] as? [String: Any] ?? [:]
        let items = parseItems((data["items"] as? [[String: Any]]) ?? [])
        let total = int(data["total"])
        return (items, total > 0 ? total : items.count)
    }

    /// 最新视频：/pc/video/list?page=1&limit=24&sort=time
    static func latest(page: Int, limit: Int = 24) async throws -> [AnimeItem] {
        let obj = try await api("/pc/video/list", ["page": String(page), "limit": String(limit), "sort": "time"])
        let data = obj["data"] as? [String: Any] ?? [:]
        return parseItems((data["items"] as? [[String: Any]]) ?? [])
    }

    /// 搜索：/pc/video/search
    static func search(key: String, page: Int = 1, limit: Int = 20) async throws -> [AnimeItem] {
        let obj = try await api("/pc/video/search", ["key": key, "page": String(page), "limit": String(limit)])
        let data = obj["data"] as? [String: Any] ?? [:]
        let items = (data["items"] as? [[String: Any]]) ?? (data["list"] as? [[String: Any]]) ?? []
        return parseItems(items)
    }

    /// 详情：/pc/video/detail
    static func detail(id: String) async throws -> AnimeDetail {
        lock.lock()
        if let hit = detailCache[id] { lock.unlock(); return hit }
        lock.unlock()

        let obj = try await api("/pc/video/detail", ["id": id])
        let data = obj["data"] as? [String: Any] ?? [:]
        guard !data.isEmpty else { throw AnimeError.message("没有找到这部动漫") }
        let partRows = (data["parts"] as? [[String: Any]]) ?? []
        var parts: [AnimePart] = []
        for p in partRows {
            let play = str(p["play"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let zh = str(p["play_zh"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let eps = (p["part"] as? [Any])?.map { "\($0)" }.filter { !$0.isEmpty } ?? []
            guard !play.isEmpty, !eps.isEmpty else { continue }
            parts.append(AnimePart(play: play, playZh: zh.isEmpty ? play : zh, episodes: eps))
        }
        let detail = AnimeDetail(id: id,
                                 name: str(data["name"]),
                                 pic: str(data["pic"]),
                                 year: str(data["year"]),
                                 area: str(data["area"]),
                                 remark: str(data["continu"]).isEmpty ? str(data["title"]) : str(data["continu"]),
                                 actor: str(data["actor"]),
                                 director: str(data["director"]),
                                 content: clean(str(data["content"])),
                                 parts: parts)
        lock.lock()
        detailCache[id] = detail
        lock.unlock()
        return detail
    }

    /// 单集播放令牌：/pc/video/play → data[0].url
    static func episodeToken(vid: String, play: String, episode: String) async throws -> String {
        let key = "\(vid)|\(play)|\(episode)"
        let now = Date().timeIntervalSince1970
        lock.lock()
        let cached = tokenCache.value(for: key, now: now)
        lock.unlock()
        if let cached { return cached }

        let obj = try await api("/pc/video/play", ["id": vid, "play": play, "part": episode])
        let rows = obj["data"] as? [[String: Any]] ?? []
        guard let url = rows.compactMap({ row -> String? in
            let u = str(row["url"])
            return u.isEmpty ? nil : u
        }).first else {
            throw AnimeError.message("获取播放令牌失败")
        }
        lock.lock()
        tokenCache.set(key: key, value: url, now: now)
        lock.unlock()
        return url
    }

    // MARK: 播放地址（Goepp 鉴权链）

    private static func nonce(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var s = ""
        for _ in 0..<n { s.append(chars[Int.random(in: 0..<chars.count)]) }
        return s
    }

    private static func signParams() -> String {
        let expireAt = Int(Date().timeIntervalSince1970) + playExpire
        let rnd = nonce(16)
        let digest = AnimeCrypto.md5Hex("/-\(expireAt)-\(rnd)-0-\(playKey)")
        return "sign=\(expireAt)-\(rnd)-0-\(digest)"
    }

    private static func clientHeader(ap: String, au: String, key: String, binds: [String] = [], expire: Int? = nil) -> String {
        let n = nonce(20)
        var seed = ["/", ap, au]
        var expireAt: Int? = nil
        if let expire {
            expireAt = Int(Date().timeIntervalSince1970) + expire
            seed.append(String(expireAt!))
        }
        seed.append(contentsOf: binds)
        seed.append(n)
        seed.append(key)
        let digest = AnimeCrypto.md5Hex(seed.joined(separator: "|"))
        if let expireAt {
            return "v1:\(expireAt):\(n):\(digest)"
        }
        return "v1:\(n):\(digest)"
    }

    private static func encryptMd5(_ md5String: String) -> String? {
        let prefix = String(format: "%04d", Int.random(in: 0..<10000))
        let scram = String(md5String.lowercased().reversed())
        let guardPart = String(AnimeCrypto.md5Hex("\(prefix):\(scram):\(md5Key):\(md5IV)").prefix(2))
        let head = String(scram.prefix(16))
        let tail = String(scram.dropFirst(16))
        return AnimeCrypto.aesEncryptBase64("\(prefix)-\(head)\(guardPart)\(tail)", key: md5Key, iv: md5IV)
    }

    static func qualityRank(_ desc: String) -> Int {
        let text = desc.trimmingCharacters(in: .whitespaces).lowercased()
        let table: [(String, Int)] = [("2160", 2160), ("4k", 2160), ("2k", 1440), ("1440", 1440), ("1080", 1080), ("720", 720), ("540", 540), ("480", 480), ("360", 360)]
        for (key, value) in table where text.contains(key) { return value }
        return 0
    }

    /// 编码优先级：同分辨率下 H265(HEVC) 优先，码率更省、暗部更干净
    static func codecRank(_ codec: String) -> Int {
        let c = codec.uppercased().replacingOccurrences(of: "-", with: "")
        if c.contains("265") || c.contains("HEVC") { return 3 }
        if c.contains("264") || c.contains("AVC") { return 1 }
        return 2
    }

    static func qualityName(_ q: AnimeQuality) -> String {
        let name = q.label.isEmpty ? "默认" : q.label
        if q.codec.uppercased() == "H265" && !name.uppercased().contains("265") {
            return "\(name) · H265"
        }
        return name
    }

    /// 令牌 → 画质列表
    static func playAddrs(token: String) async throws -> [AnimeQuality] {
        let now = Date().timeIntervalSince1970
        lock.lock()
        let cached = addrCache.value(for: token, now: now)
        lock.unlock()
        if let cached { return cached }

        let src = token.hasPrefix("new-") ? String(token.dropFirst(4)) : token
        guard !src.isEmpty, let ap = encryptMd5(src) else {
            throw AnimeError.message("播放令牌无效")
        }
        let au = signParams()
        let ha = clientHeader(ap: ap, au: au, key: hAuthKey, expire: playExpire)
        let hp = clientHeader(ap: ap, au: au, key: hProofKey, binds: [ha])
        let hc = clientHeader(ap: ap, au: au, key: hCheckKey, binds: [ha, hp])
        guard let url = URL(string: playAPI + ap + "&" + au) else {
            throw AnimeError.message("播放接口地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        request.setValue(ha, forHTTPHeaderField: "X-Goepp-Client-Auth")
        request.setValue(hp, forHTTPHeaderField: "X-Goepp-Client-Proof")
        request.setValue(hProbe, forHTTPHeaderField: "X-Goepp-Client-Probe")
        request.setValue(hc, forHTTPHeaderField: "X-Goepp-Client-Check")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AnimeError.message("取播放地址失败：\(error.localizedDescription)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = obj["data"] as? [String: Any] else {
            throw AnimeError.message("播放接口返回异常")
        }
        let rows = (body["playAddr"] as? [[String: Any]]) ?? []
        var list: [AnimeQuality] = []
        for row in rows {
            let addrEnc = str(row["addr"])
            let domEnc = str(row["m3u8FileDomain"])
            guard let addr = AnimeCrypto.aesDecryptBase64(addrEnc, key: md5IV, iv: md5Key),
                  let dom = AnimeCrypto.aesDecryptBase64(domEnc, key: md5IV, iv: md5Key) else { continue }
            var full = dom + addr
            full = full.replacingOccurrences(of: "play.ddmm.hzhcbkj.cn", with: "m3bkbfdm.hzhcbkj.cn")
            full = full.replacingOccurrences(of: "new.ddmm.hzhcbkj.cn", with: "m3bkbfdm.hzhcbkj.cn")
            guard full.hasPrefix("http") else { continue }
            let desc = str(row["desc"]).trimmingCharacters(in: .whitespaces)
            let codec = str(row["vcodec"])
            var label = desc.isEmpty ? "默认" : desc
            if codecRank(codec) == 3 && !label.uppercased().contains("265") {
                label += " · H265"
            }
            list.append(AnimeQuality(label: label,
                                     title: str(row["title"]),
                                     url: full,
                                     codec: codec,
                                     fmt: str(row["format"])))
        }
        // 同分辨率下 H265 排前面，默认播放就选到 H265 线路
        list.sort { a, b in
            let ra = qualityRank(a.label)
            let rb = qualityRank(b.label)
            if ra != rb { return ra > rb }
            let ca = codecRank(a.codec)
            let cb = codecRank(b.codec)
            if ca != cb { return ca > cb }
            return false
        }
        lock.lock()
        addrCache.set(key: token, value: list, now: now)
        lock.unlock()
        return list
    }

    /// 探测某条线路有哪些画质（采样首集和末集，合并结果，缓存半小时）
    static func probeQualities(vid: String, play: String, episodes: [String]) async -> [String] {
        let key = "\(vid)|\(play)"
        let now = Date().timeIntervalSince1970
        lock.lock()
        let cached = qualCache.value(for: key, now: now)
        lock.unlock()
        if let cached { return cached }

        var picks: [String] = []
        if let first = episodes.first { picks.append(first) }
        if let last = episodes.last, !picks.contains(last) { picks.append(last) }

        var found: [String: Int] = [:]
        await withTaskGroup(of: [String].self) { group in
            for ep in picks {
                group.addTask {
                    guard let token = try? await episodeToken(vid: vid, play: play, episode: ep),
                          let list = try? await playAddrs(token: token) else { return [] }
                    return list.map { $0.label }
                }
            }
            for await labels in group {
                for l in labels { found[l] = qualityRank(l) }
            }
        }
        let out = found.keys.sorted { (found[$0] ?? 0) > (found[$1] ?? 0) }
        lock.lock()
        qualCache.set(key: key, labels: out, now: now)
        lock.unlock()
        return out
    }

    // MARK: 线路构建 & 解析播放地址

    /// 把详情里的每个 part 按画质拆成独立线路
    static func buildSources(detail: AnimeDetail) async -> [AnimeSource] {
        var sources: [AnimeSource] = []
        for part in detail.parts {
            let quals = await probeQualities(vid: detail.id, play: part.play, episodes: part.episodes)
            if quals.isEmpty {
                sources.append(AnimeSource(id: "\(part.play)|", name: part.playZh, play: part.play, quality: "", episodes: part.episodes))
                continue
            }
            for q in quals {
                // 线路名 = 语种 · 分辨率（不再显示「共和国」字样）
                let name = "\(part.playZh) · \(q)"
                sources.append(AnimeSource(id: "\(part.play)|\(q)", name: name, play: part.play, quality: q, episodes: part.episodes))
            }
        }
        return sources
    }

    /// 单集最终播放地址（按所选画质取不高于该档的最高档，否则回退最高档）
    static func resolvePlayURL(vid: String, play: String, episode: String, quality: String) async throws -> String {
        let token = try await episodeToken(vid: vid, play: play, episode: episode)
        let items = try await playAddrs(token: token)
        guard let first = items.first else { throw AnimeError.message("没有拿到播放地址") }
        var pick = first
        if !quality.isEmpty {
            let wantRank = qualityRank(quality)
            if let hit = items.first(where: { qualityRank($0.label) <= wantRank }) {
                pick = hit
            }
        }
        return pick.url
    }
}

// 画质缓存：30 分钟过期
private struct QualStore {
    var items: [String: (time: Double, labels: [String])] = [:]
    func value(for key: String, now: Double) -> [String]? {
        guard let hit = items[key], now - hit.time < 1800 else { return nil }
        return hit.labels
    }
    mutating func set(key: String, labels: [String], now: Double) {
        items[key] = (now, labels)
    }
}

// token / 播放地址缓存：5 分钟过期（地址带时间戳目录，会失效）
private struct TokenStore {
    var items: [String: (time: Double, value: String)] = [:]
    func value(for key: String, now: Double) -> String? {
        guard let hit = items[key], now - hit.time < 300 else { return nil }
        return hit.value
    }
    mutating func set(key: String, value: String, now: Double) {
        items[key] = (now, value)
    }
}

private struct AddrStore {
    var items: [String: (time: Double, value: [AnimeQuality])] = [:]
    func value(for key: String, now: Double) -> [AnimeQuality]? {
        guard let hit = items[key], now - hit.time < 300 else { return nil }
        return hit.value
    }
    mutating func set(key: String, value: [AnimeQuality], now: Double) {
        items[key] = (now, value)
    }
}
