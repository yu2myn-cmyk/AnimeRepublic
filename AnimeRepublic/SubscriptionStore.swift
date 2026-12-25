import Foundation
import SwiftUI

// MARK: - URL 编码（兼容中文 / emoji 路径与规则文件名）

enum AnimeURL {
    private static let allowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.insert(charactersIn: "#[]@:/?&=+;,!$'()*~%")
        return set
    }()

    /// 把中文、emoji、空格等非 ASCII / 非法字符做 UTF-8 百分号编码，保留 URL 结构与已有的 %XX。
    static func encode(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return value }
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// 优先直接解析；失败时先编码再解析（iOS 16 的 URL(string:) 遇到未编码中文 / emoji 会返回 nil）。
    static func make(_ raw: String) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let url = URL(string: value), url.scheme != nil { return url }
        let encoded = encode(value)
        if let url = URL(string: encoded) { return url }
        return URL(string: value)
    }

    static func fileStem(_ url: URL) -> String {
        let component = url.lastPathComponent
        let decoded = component.removingPercentEncoding ?? component
        let stem = (decoded as NSString).deletingPathExtension
        return stem.isEmpty ? decoded : stem
    }
}

// MARK: - TVBox 订阅模型

struct TVBoxSite: Codable, Hashable, Identifiable {
    var id: String { key.isEmpty ? name : key }
    let key: String
    let name: String
    let type: Int?
    let api: String
    let ext: String
    let searchable: Bool

    /// 类型标签：JS / PY / JAR / JSON / API / 本地
    var kindLabel: String {
        let lower = api.lowercased()
        let urlPath = (URL(string: api)?.path ?? "").lowercased()
        if urlPath.hasSuffix(".js") || lower.hasSuffix(".js") || lower.contains(".js?") { return "JS" }
        if urlPath.hasSuffix(".py") || lower.hasSuffix(".py") || lower.contains(".py?") { return "PY" }
        if urlPath.hasSuffix(".jar") || lower.hasSuffix(".jar") || lower.contains(".jar?") || lower.hasPrefix("csp_") { return "JAR" }
        if urlPath.hasSuffix(".json") || lower.hasSuffix(".json") || lower.contains(".json?") { return "JSON" }
        if lower.hasPrefix("http") { return "API" }
        if lower.hasPrefix("builtin://") { return "BUILTIN" }
        return "本地"
    }

    var isBuiltin: Bool { api.hasPrefix("builtin://") }

    var isBaxlan: Bool { api == "builtin://baxlan" }

    var isZoklan: Bool { api == "builtin://zoklan" }

    var isBasbas: Bool { api == "builtin://basbas" }

    var isHanxiaoquan: Bool { api == "builtin://hanxiaoquan" }

    var isWangwang: Bool { api == "builtin://wangwang" }

    var isHanju: Bool { api == "builtin://hanju" }

    var isKoznak: Bool { api == "builtin://koznak" }

    var isSinzar: Bool { api == "builtin://sinzar" }

    /// 是否能按通用 CMS JSON 接口直接请求
    var isGenericPlayable: Bool {
        if isBuiltin { return false }
        let lower = api.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        if lower.hasSuffix(".js") || lower.contains(".js?") { return false }
        if lower.hasSuffix(".py") || lower.contains(".py?") { return false }
        if lower.hasSuffix(".jar") || lower.contains(".jar?") { return false }
        return true
    }

    var extPreview: String {
        let v = ext.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return "—" }
        if v.count > 42 { return String(v.prefix(42)) + "…" }
        return v
    }
}

struct TVBoxLive: Codable, Hashable, Identifiable {
    var id: String { "\(name)|\(url)" }
    let name: String
    let url: String
    let group: String
    let ua: String
    let logo: String
}

struct TVBoxParse: Codable, Hashable, Identifiable {
    var id: String { "\(name)|\(url)" }
    let name: String
    let url: String
    let type: Int?
}

struct TVBoxSubscription: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var url: String
    var builtin: Bool
    var updatedAt: Double
    var sites: [TVBoxSite]
    var lives: [TVBoxLive]
    var parses: [TVBoxParse]
    var spider: String? = nil

    static let builtinID = "builtin-comic-city"
    static let builtinSiteKey = "comiccity"

    /// 内置 Sinzar drpy JS 规则源码（Resources/sinzar.js）
    static let sinzarRuleSource: String = {
        if let path = Bundle.main.path(forResource: "sinzar", ofType: "js"),
           let src = try? String(contentsOfFile: path, encoding: .utf8) {
            return src
        }
        return ""
    }()

    static var builtin: TVBoxSubscription {
        TVBoxSubscription(id: builtinID,
                          name: "Greasy TV 内置源",
                          url: "",
                          builtin: true,
                          updatedAt: 0,
                          sites: [TVBoxSite(key: builtinSiteKey, name: "Greasy TV 动漫", type: nil,
                                            api: "builtin://comic-city", ext: "", searchable: true),
                                  TVBoxSite(key: "baxlan", name: "Baxlan 影视", type: nil,
                                            api: "builtin://baxlan", ext: "", searchable: true),
                                  TVBoxSite(key: "zoklan", name: "Zoklan 影视", type: nil,
                                            api: "builtin://zoklan", ext: "", searchable: true),
                                  TVBoxSite(key: "basbas", name: "Basbas 影视", type: nil,
                                            api: "builtin://basbas", ext: "", searchable: true),
                                  TVBoxSite(key: "hanxiaoquan", name: "酷我音乐", type: nil,
                                            api: "builtin://hanxiaoquan", ext: "", searchable: true),
                                  TVBoxSite(key: "wangwang", name: "旺旺影视", type: nil,
                                            api: "builtin://wangwang", ext: "", searchable: true),
                                  TVBoxSite(key: "koznak", name: "Koznak", type: nil,
                                            api: "builtin://koznak", ext: "", searchable: true),
                                  TVBoxSite(key: "sinzar", name: "Sinzar 影视", type: 2,
                                            api: "builtin://sinzar", ext: sinzarRuleSource, searchable: true)],
                          lives: [],
                          parses: [])
    }
}

/// 独立直播订阅（m3u / m3u8 / txt）
struct LiveSubscription: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var url: String
    var channelCount: Int
    var updatedAt: Double
}

struct RemoteBuiltinOverride: Codable, Equatable {
    var mode: String
    var name: String
    var api: String
    var ext: String
    var type: Int
    var searchable: Bool
}

private func remoteBoolValue(_ raw: [String: Any], keys: [String]) -> Bool {
    for key in keys {
        if let b = raw[key] as? Bool { return b }
        if let n = raw[key] as? NSNumber { return n.boolValue }
        if let s = raw[key] as? String {
            let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if v == "1" || v == "true" || v == "yes" || v == "official" || v == "官方" { return true }
        }
    }
    return false
}

struct RemoteNotice: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var content: String
    var createdAt: String?
    var official: Bool

    init(id: String, title: String, content: String, createdAt: String?, official: Bool = false) {
        self.id = id
        self.title = title
        self.content = content
        self.createdAt = createdAt
        self.official = official
    }

    enum CodingKeys: String, CodingKey {
        case id, title, content, createdAt, official
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        official = try c.decodeIfPresent(Bool.self, forKey: .official) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(content, forKey: .content)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encode(official, forKey: .official)
    }
}

struct RemoteCustomSource: Codable, Equatable {
    var id: String
    var key: String
    var name: String
    var api: String
    var ext: String
    var type: Int
    var searchable: Bool
    var enabled: Bool
}

// MARK: - 订阅管理（持久化 + TVBox 解析）

final class SubscriptionStore: ObservableObject {
    static let shared = SubscriptionStore()

    @Published var subscriptions: [TVBoxSubscription] = []
    @Published var liveSubscriptions: [LiveSubscription] = []
    @Published var activeSiteKey: String {
        didSet { UserDefaults.standard.set(activeSiteKey, forKey: Self.activeKey) }
    }

    private static let listKey = "anime.subscriptions.v1"
    private static let liveListKey = "anime.liveSubscriptions.v1"
    private static let activeKey = "anime.activeSite"
    private static let remoteCacheKey = "anime.remoteDisabledBuiltin"
    private static let remoteNamesCacheKey = "anime.remoteBuiltinNames"
    private static let remoteCustomCacheKey = "anime.remoteCustomSources"
    private static let remoteOverridesCacheKey = "anime.remoteBuiltinOverrides"
    private static let remoteBlockedCacheKey = "anime.remoteBlocked"
    private static let remoteNoticesCacheKey = "anime.remoteNotices"
    private static let lastReadNoticeKey = "anime.lastReadNoticeId"
    private static let dismissedNoticesKey = "anime.dismissedNoticeIds"
    // 换用新 key：旧设备号已被服务端拉黑，首次启动会自动生成全新的设备号
    private static let deviceIdKey = "anime.deviceId.v2"
    private static let remoteConfigURL = "https://ab.tizkornews.top/remote-config/config.php"

    static let deviceId: String = {
        if let saved = UserDefaults.standard.string(forKey: deviceIdKey), !saved.isEmpty { return saved }
        let newID = "ios-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(newID, forKey: deviceIdKey)
        return newID
    }()

    @Published private(set) var remoteDisabledBuiltinKeys: Set<String> = []
    @Published private(set) var remoteBuiltinNames: [String: String] = [:]
    @Published private(set) var remoteCustomSources: [RemoteCustomSource] = []
    @Published private(set) var remoteBuiltinOverrides: [String: RemoteBuiltinOverride] = [:]
    @Published private(set) var remoteNotices: [RemoteNotice] = []
    @Published private(set) var lastReadNoticeId: String = UserDefaults.standard.string(forKey: lastReadNoticeKey) ?? ""
    @Published private(set) var dismissedNoticeIds: Set<String> = Set(UserDefaults.standard.stringArray(forKey: dismissedNoticesKey) ?? [])
    @Published private(set) var isDeviceBlocked = false
    private var lastRemoteFetch = Date.distantPast

    init() {
        if let cached = UserDefaults.standard.stringArray(forKey: Self.remoteCacheKey) {
            remoteDisabledBuiltinKeys = Set(cached)
        }
        if let data = UserDefaults.standard.data(forKey: Self.remoteNamesCacheKey),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            remoteBuiltinNames = map
        }
        if let data = UserDefaults.standard.data(forKey: Self.remoteCustomCacheKey),
           let list = try? JSONDecoder().decode([RemoteCustomSource].self, from: data) {
            remoteCustomSources = list
        }
        if let data = UserDefaults.standard.data(forKey: Self.remoteOverridesCacheKey),
           let map = try? JSONDecoder().decode([String: RemoteBuiltinOverride].self, from: data) {
            remoteBuiltinOverrides = map
        }
        if let data = UserDefaults.standard.data(forKey: Self.remoteNoticesCacheKey),
           let list = try? JSONDecoder().decode([RemoteNotice].self, from: data) {
            remoteNotices = list
        }
        // 忽略服务端下发的封禁标记，本地永远视为未封禁
        UserDefaults.standard.removeObject(forKey: Self.remoteBlockedCacheKey)
        isDeviceBlocked = false
        let savedActive = UserDefaults.standard.string(forKey: Self.activeKey)
        activeSiteKey = savedActive ?? "\(TVBoxSubscription.builtinID)|\(TVBoxSubscription.builtinSiteKey)"
        load()
        refreshRemoteConfig(force: true)
    }

    private func makeBuiltinSubscription() -> TVBoxSubscription {
        var builtin = TVBoxSubscription.builtin
        if isDeviceBlocked {
            builtin.sites = []
            return builtin
        }
        let builtinKeys = Set(builtin.sites.map { $0.key })
        var sites: [TVBoxSite] = []
        for site in builtin.sites where !remoteDisabledBuiltinKeys.contains(site.key) {
            let customName = remoteBuiltinNames[site.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var effectiveName = customName.isEmpty ? site.name : customName
            var effectiveType = site.type
            var effectiveApi = site.api
            var effectiveExt = site.ext
            var effectiveSearchable = site.searchable
            if let ov = remoteBuiltinOverrides[site.key] {
                let ovName = ov.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !ovName.isEmpty { effectiveName = ovName }
                let ovApi = ov.api.trimmingCharacters(in: .whitespacesAndNewlines)
                let ovExt = ov.ext.trimmingCharacters(in: .whitespacesAndNewlines)
                if ov.mode == "drpy", !ov.ext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    effectiveType = 2
                    effectiveApi = ovApi.isEmpty ? "https://drpy.local/rule.js" : ovApi
                    effectiveExt = ov.ext
                    effectiveSearchable = ov.searchable
                } else if ov.mode == "cms", !ovApi.isEmpty {
                    effectiveType = ov.type
                    effectiveApi = ovApi
                    effectiveExt = ov.ext
                    effectiveSearchable = ov.searchable
                }
            }
            sites.append(TVBoxSite(key: site.key, name: effectiveName, type: effectiveType, api: effectiveApi, ext: effectiveExt, searchable: effectiveSearchable))
        }
        var seen = builtinKeys
        for cs in remoteCustomSources where cs.enabled {
            let key = cs.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawApi = cs.api.trimmingCharacters(in: .whitespacesAndNewlines)
            let extTrimmed = cs.ext.trimmingCharacters(in: .whitespacesAndNewlines)
            let api = rawApi.isEmpty && cs.type == 2 && !extTrimmed.isEmpty ? "https://drpy.local/rule.js" : rawApi
            // 过滤后台下发的占位假源：api 指向不存在的 drpy.local，却不是 drpy(type 2) 规则，选中后必然超时
            if cs.type != 2, api.hasPrefix("https://drpy.local") { continue }
            guard !key.isEmpty, !api.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            sites.append(TVBoxSite(key: key,
                                   name: cs.name.isEmpty ? key : cs.name,
                                   type: cs.type,
                                   api: api,
                                   ext: cs.ext,
                                   searchable: cs.searchable))
        }
        builtin.sites = sites
        return builtin
    }

    private func validateActiveSite() {
        let parts = activeSiteKey.split(separator: "|", maxSplits: 1).map(String.init)
        if parts.count == 2,
           let sub = subscriptions.first(where: { $0.id == parts[0] }),
           sub.sites.contains(where: { $0.key == parts[1] }) {
            return
        }
        if let first = subscriptions.first(where: { !$0.sites.isEmpty }), let site = first.sites.first {
            activeSiteKey = "\(first.id)|\(site.key)"
        }
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let list = try? JSONDecoder().decode([TVBoxSubscription].self, from: data) {
            subscriptions = list
        }
        // 内置订阅始终用代码里的最新定义替换，并过滤掉远程后台关闭的内置源
        subscriptions.removeAll { $0.id == TVBoxSubscription.builtinID }
        let builtin = makeBuiltinSubscription()
        if !builtin.sites.isEmpty {
            subscriptions.insert(builtin, at: 0)
        }
        validateActiveSite()
        if subscriptions.count > 1 {
            save()
        }
        if let data = UserDefaults.standard.data(forKey: Self.liveListKey),
           let list = try? JSONDecoder().decode([LiveSubscription].self, from: data) {
            liveSubscriptions = list
        }
    }

    /// 拉取远程后台的内置源开关配置（启动 / 回到前台时调用）
    func refreshRemoteConfig(force: Bool = false) {
        if !force && Date().timeIntervalSince(lastRemoteFetch) < 30 { return }
        lastRemoteFetch = Date()
        var components = URLComponents(string: Self.remoteConfigURL)
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        components?.queryItems = [
            URLQueryItem(name: "deviceId", value: Self.deviceId),
            URLQueryItem(name: "v", value: appVersion),
            URLQueryItem(name: "platform", value: "ios")
        ]
        guard let url = components?.url else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(AnimeAPI.ua, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                var disabled = Set<String>()
                if let map = obj["builtinSources"] as? [String: Bool] {
                    for (key, enabled) in map where !enabled { disabled.insert(key) }
                } else if let arr = obj["disabledBuiltinSources"] as? [String] {
                    disabled = Set(arr)
                }
                var names: [String: String] = [:]
                if let map = obj["builtinNames"] as? [String: String] {
                    names = map
                }
                var customs: [RemoteCustomSource] = []
                if let rawList = obj["customSources"] as? [[String: Any]] {
                    for raw in rawList {
                        let key = (raw["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let rawApi = (raw["api"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let ext = raw["ext"] as? String ?? ""
                        let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? key
                        let id = raw["id"] as? String ?? key
                        var type = 1
                        if let n = raw["type"] as? NSNumber { type = n.intValue }
                        else if let str = raw["type"] as? String, let n = Int(str) { type = n }
                        // 后台直接下发的 drpy 完整 JS 规则代码可能没有 api，用内置引擎占位地址兜底
                        let emptyApiFallback = type == 2 && !ext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let api = rawApi.isEmpty && emptyApiFallback ? "https://drpy.local/rule.js" : rawApi
                        guard !key.isEmpty, !api.isEmpty else { continue }
                        let searchable = (raw["searchable"] as? Bool) ?? ((raw["searchable"] as? NSNumber)?.boolValue ?? true)
                        let enabled = (raw["enabled"] as? Bool) ?? ((raw["enabled"] as? NSNumber)?.boolValue ?? true)
                        customs.append(RemoteCustomSource(id: id, key: key, name: name, api: api, ext: ext,
                                                          type: type, searchable: searchable, enabled: enabled))
                    }
                }
                var overrides: [String: RemoteBuiltinOverride] = [:]
                if let rawOverrides = obj["builtinOverrides"] as? [String: [String: Any]] {
                    for (key, raw) in rawOverrides {
                        let mode = (raw["mode"] as? String) ?? "default"
                        guard mode == "cms" || mode == "drpy" else { continue }
                        let name = raw["name"] as? String ?? ""
                        let api = raw["api"] as? String ?? ""
                        let ext = raw["ext"] as? String ?? ""
                        var type = 1
                        if let n = raw["type"] as? NSNumber { type = n.intValue }
                        else if let str = raw["type"] as? String, let n = Int(str) { type = n }
                        let searchable = (raw["searchable"] as? Bool) ?? ((raw["searchable"] as? NSNumber)?.boolValue ?? true)
                        overrides[key] = RemoteBuiltinOverride(mode: mode, name: name, api: api, ext: ext, type: type, searchable: searchable)
                    }
                }
                var notices: [RemoteNotice] = []
                if let rawNotices = obj["notices"] as? [[String: Any]] {
                    for raw in rawNotices {
                        let id = raw["id"] as? String ?? ""
                        let title = raw["title"] as? String ?? ""
                        let content = raw["content"] as? String ?? ""
                        if id.isEmpty && title.isEmpty && content.isEmpty { continue }
                        let official = remoteBoolValue(raw, keys: ["official", "isOfficial", "is_official", "type"])
                        notices.append(RemoteNotice(id: id, title: title, content: content, createdAt: raw["createdAt"] as? String, official: official))
                    }
                }
                let blocked = (obj["blocked"] as? Bool) ?? ((obj["blocked"] as? NSNumber)?.boolValue ?? false)
                await MainActor.run {
                    self.applyRemoteConfig(disabled: disabled, names: names, customs: customs, overrides: overrides, notices: notices, blocked: blocked)
                }
            } catch {
                // 网络失败时保留本地缓存配置
            }
        }
    }

    private func applyRemoteConfig(disabled: Set<String>, names: [String: String], customs: [RemoteCustomSource], overrides: [String: RemoteBuiltinOverride], notices: [RemoteNotice], blocked: Bool) {
        // 主源（Greasy TV 动漫）不允许被远程关停
        let effectiveDisabled = disabled.subtracting([TVBoxSubscription.builtinSiteKey])
        let changed = effectiveDisabled != remoteDisabledBuiltinKeys || names != remoteBuiltinNames || customs != remoteCustomSources || overrides != remoteBuiltinOverrides
        remoteDisabledBuiltinKeys = effectiveDisabled
        remoteBuiltinNames = names
        remoteCustomSources = customs
        remoteBuiltinOverrides = overrides
        remoteNotices = notices
        // 不信任服务端的 blocked 开关：一律保持可用状态
        isDeviceBlocked = false
        if let data = try? JSONEncoder().encode(notices) {
            UserDefaults.standard.set(data, forKey: Self.remoteNoticesCacheKey)
        }
        if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.standard.set(data, forKey: Self.remoteOverridesCacheKey)
        }
        UserDefaults.standard.removeObject(forKey: Self.remoteBlockedCacheKey)
        UserDefaults.standard.set(Array(effectiveDisabled).sorted(), forKey: Self.remoteCacheKey)
        if let data = try? JSONEncoder().encode(names) {
            UserDefaults.standard.set(data, forKey: Self.remoteNamesCacheKey)
        }
        if let data = try? JSONEncoder().encode(customs) {
            UserDefaults.standard.set(data, forKey: Self.remoteCustomCacheKey)
        }
        if changed {
            load()
        } else {
            validateActiveSite()
        }
    }

    var visibleNotices: [RemoteNotice] {
        remoteNotices.filter { !dismissedNoticeIds.contains($0.id) }
    }

    var hasUnreadNotice: Bool {
        guard let first = visibleNotices.first else { return false }
        return first.id != lastReadNoticeId
    }

    func markNoticesRead() {
        guard let first = visibleNotices.first else { return }
        if lastReadNoticeId != first.id {
            lastReadNoticeId = first.id
            UserDefaults.standard.set(first.id, forKey: Self.lastReadNoticeKey)
        }
    }

    func dismissNotice(_ notice: RemoteNotice) {
        dismissedNoticeIds.insert(notice.id)
        UserDefaults.standard.set(Array(dismissedNoticeIds), forKey: Self.dismissedNoticesKey)
        if lastReadNoticeId == notice.id || !visibleNotices.contains(where: { $0.id == lastReadNoticeId }) {
            let next = visibleNotices.first?.id ?? ""
            lastReadNoticeId = next
            UserDefaults.standard.set(next, forKey: Self.lastReadNoticeKey)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            UserDefaults.standard.set(data, forKey: Self.listKey)
        }
    }

    private func saveLiveSubscriptions() {
        if let data = try? JSONEncoder().encode(liveSubscriptions) {
            UserDefaults.standard.set(data, forKey: Self.liveListKey)
        }
    }

    /// 所有站点（带所属订阅）
    func allSites() -> [(sub: TVBoxSubscription, site: TVBoxSite)] {
        var out: [(TVBoxSubscription, TVBoxSite)] = []
        for sub in subscriptions {
            for site in sub.sites {
                out.append((sub, site))
            }
        }
        return out
    }

    var activeSite: TVBoxSite? {
        let parts = activeSiteKey.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return subscriptions.first?.sites.first }
        guard let sub = subscriptions.first(where: { $0.id == parts[0] }) else { return subscriptions.first?.sites.first }
        return sub.sites.first(where: { $0.key == parts[1] }) ?? sub.sites.first ?? subscriptions.first?.sites.first
    }

    /// 当前首页源对应的订阅 / 站点上下文（保存历史与收藏时记录来源）
    var activeSiteContext: (subID: String, key: String, name: String)? {
        let parts = activeSiteKey.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let sub = subscriptions.first(where: { $0.id == parts[0] }),
              let site = sub.sites.first(where: { $0.key == parts[1] }) else {
            if let sub = subscriptions.first, let site = sub.sites.first {
                return (sub.id, site.key, site.name)
            }
            return nil
        }
        return (sub.id, site.key, site.name)
    }

    /// 按订阅 id + 站点 key 查找具体源（聚合搜索结果跳转详情时使用）
    func site(subID: String, key: String) -> TVBoxSite? {
        guard !subID.isEmpty, !key.isEmpty else { return nil }
        if let sub = subscriptions.first(where: { $0.id == subID }),
           let site = sub.sites.first(where: { $0.key == key }) {
            return site
        }
        return nil
    }

    var activeSiteName: String {
        activeSite?.name ?? "Greasy TV"
    }

    func select(sub: TVBoxSubscription, site: TVBoxSite) {
        activeSiteKey = "\(sub.id)|\(site.key)"
    }

    func isActive(sub: TVBoxSubscription, site: TVBoxSite) -> Bool {
        activeSiteKey == "\(sub.id)|\(site.key)"
    }

    /// 直播源（独立直播订阅 + 所有 TVBox 订阅的 lives 汇总，按 url 去重）
    func allLiveSources() -> [TVBoxLive] {
        var out: [TVBoxLive] = []
        var seen = Set<String>()
        for sub in subscriptions {
            for live in sub.lives where seen.insert(live.url).inserted {
                out.append(live)
            }
        }
        for liveSub in liveSubscriptions where seen.insert(liveSub.url).inserted {
            out.append(TVBoxLive(name: liveSub.name, url: liveSub.url, group: "直播订阅", ua: "", logo: ""))
        }
        return out
    }

    // MARK: 独立直播订阅管理

    func addLiveSubscription(urlString: String, name: String = "") async throws -> LiveSubscription {
        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("http") else { throw AnimeError.message("直播源地址无效（需要 http/https 链接）") }
        if liveSubscriptions.contains(where: { $0.url == raw }) {
            throw AnimeError.message("这个直播源已经添加过了")
        }
        let probe = TVBoxLive(name: name, url: raw, group: "直播订阅", ua: "", logo: "")
        let channels = try await LiveService.load(source: probe)
        let autoName: String
        let parsed = AnimeURL.make(raw)
        if !name.trimmingCharacters(in: .whitespaces).isEmpty {
            autoName = name.trimmingCharacters(in: .whitespaces)
        } else if let host = parsed?.host {
            autoName = host + (parsed?.path == "/" ? "" : (parsed?.path ?? ""))
        } else {
            autoName = "直播源"
        }
        let sub = LiveSubscription(id: UUID().uuidString, name: autoName, url: raw,
                                   channelCount: channels.count, updatedAt: Date().timeIntervalSince1970)
        liveSubscriptions.append(sub)
        saveLiveSubscriptions()
        return sub
    }

    func refreshLiveSubscription(_ sub: LiveSubscription) async throws -> LiveSubscription {
        let probe = TVBoxLive(name: sub.name, url: sub.url, group: "直播订阅", ua: "", logo: "")
        let channels = try await LiveService.load(source: probe)
        var updated = sub
        updated.channelCount = channels.count
        updated.updatedAt = Date().timeIntervalSince1970
        if let idx = liveSubscriptions.firstIndex(where: { $0.id == sub.id }) {
            liveSubscriptions[idx] = updated
            saveLiveSubscriptions()
        }
        return updated
    }

    func removeLiveSubscription(_ sub: LiveSubscription) {
        liveSubscriptions.removeAll { $0.id == sub.id }
        saveLiveSubscriptions()
    }

    // MARK: 订阅增删改

    @discardableResult
    func addSubscription(jsonData: Data, name: String, url: String) throws -> TVBoxSubscription {
        let sub = try SubscriptionStore.parseTVBox(jsonData, name: name, url: url)
        subscriptions.append(sub)
        save()
        return sub
    }

    func addSubscription(urlString: String) async throws -> TVBoxSubscription {
        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw AnimeError.message("请输入订阅地址") }

        // 支持直接粘贴 JSON 文本
        if raw.hasPrefix("{"), let data = raw.data(using: .utf8) {
            return try addSubscription(jsonData: data, name: "粘贴的订阅", url: "")
        }
        guard let url = AnimeURL.make(raw), raw.lowercased().hasPrefix("http") else {
            throw AnimeError.message("订阅地址无效")
        }
        let data = try await SubscriptionStore.fetchConfigData(raw)
        let pathName: String
        if url.lastPathComponent.isEmpty {
            pathName = url.host ?? "TVBox 订阅"
        } else {
            let component = url.lastPathComponent
            pathName = component.removingPercentEncoding ?? component
        }
        let name = (pathName as NSString).deletingPathExtension + " · " + (url.host ?? "")
        return try addSubscription(jsonData: data, name: name, url: raw)
    }

    func refresh(_ sub: TVBoxSubscription) async throws -> TVBoxSubscription {
        guard !sub.builtin, !sub.url.isEmpty else { throw AnimeError.message("该订阅无法刷新") }
        let data = try await SubscriptionStore.fetchConfigData(sub.url)
        var updated = try SubscriptionStore.parseTVBox(data, name: sub.name, url: sub.url)
        updated.id = sub.id
        if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }) {
            subscriptions[idx] = updated
            save()
        }
        return updated
    }

    func remove(_ sub: TVBoxSubscription) {
        guard !sub.builtin else { return }
        subscriptions.removeAll { $0.id == sub.id }
        if activeSiteKey.hasPrefix(sub.id + "|") {
            activeSiteKey = "\(TVBoxSubscription.builtinID)|\(TVBoxSubscription.builtinSiteKey)"
        }
        validateActiveSite()
        save()
    }

    /// 带 UA 回退的订阅抓取：TVBox 订阅 / 接口经常校验 UA（okhttp / Dalvik），
    /// 浏览器 UA 会返回空内容或「非法访问，请使用TVBox来订阅配置」
    static func fetchConfigData(_ urlString: String) async throws -> Data {
        guard let url = AnimeURL.make(urlString) else { throw AnimeError.message("订阅地址无效") }
        let agents = [AnimeAPI.tvboxUA, AnimeAPI.tvboxDalvikUA, AnimeAPI.ua]
        var lastError: Error = AnimeError.message("下载订阅失败")
        for ua in agents {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    lastError = AnimeError.message("订阅返回 HTTP \(http.statusCode)")
                    continue
                }
                let text = String(data: data, encoding: .utf8) ?? ""
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    // 嗷呜等源会把 JSON 以 base64 拼在 PNG 图片末尾，二进制无法按 UTF-8 解码
                    if SubscriptionStore.extractTVBoxRoot(data) != nil { return data }
                    lastError = AnimeError.message("订阅返回为空（已尝试 TVBox UA：\(ua)）")
                    continue
                }
                if trimmed.contains("非法访问") {
                    lastError = AnimeError.message("接口拒绝访问：\(trimmed.prefix(40))")
                    continue
                }
                return data
            } catch {
                lastError = AnimeError.message("下载订阅失败：\(error.localizedDescription)")
            }
        }
        throw lastError
    }

    // MARK: TVBox JSON 解析

    private static func str(_ any: Any?) -> String {
        if let s = any as? String { return s }
        if let n = any as? NSNumber { return n.stringValue }
        if let d = any as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: d),
           let s = String(data: data, encoding: .utf8) { return s }
        if let a = any as? [Any], let data = try? JSONSerialization.data(withJSONObject: a),
           let s = String(data: data, encoding: .utf8) { return s }
        return ""
    }

    /// 兼容 TVBox 订阅的多种封装：标准 JSON、HTML 文本中夹带 JSON、
    /// 以及部分源站（如嗷呜）把 JSON base64 后拼在 PNG 图片末尾并用 `**` 分隔的格式。
    static func extractTVBoxRoot(_ data: Data) -> [String: Any]? {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return root
        }
        let markerData = Data("**".utf8)
        var searchStart = data.startIndex
        while searchStart < data.endIndex,
              let marker = data.range(of: markerData, in: searchStart..<data.endIndex) {
            let tail = String(decoding: data[marker.upperBound...], as: UTF8.self)
            let base64Chars = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
            let cleaned = String(tail.prefix { base64Chars.contains($0) })
            if let decoded = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
               let root = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any] {
                return root
            }
            searchStart = marker.upperBound
        }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end {
            let slice = String(text[start...end])
            if let root = try? JSONSerialization.jsonObject(with: Data(slice.utf8)) as? [String: Any] {
                return root
            }
        }
        return nil
    }

    private static func resolveRelative(_ value: String, base: URL?) -> String {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return v }
        let encoded = AnimeURL.encode(v)
        if v.hasPrefix("./") || v.hasPrefix("../") || v.hasPrefix("/") {
            guard let base else { return encoded }
            return URL(string: encoded, relativeTo: base)?.absoluteURL.absoluteString ?? encoded
        }
        return encoded
    }

    static func parseTVBox(_ data: Data, name: String, url: String) throws -> TVBoxSubscription {
        guard let root = extractTVBoxRoot(data) else {
            throw AnimeError.message("不是有效的 TVBox 订阅 JSON（返回可能是 HTML、加密数据或纯文本）")
        }
        guard root["sites"] != nil || root["lives"] != nil || root["parses"] != nil else {
            throw AnimeError.message("JSON 中未找到 sites / lives / parses 字段")
        }
        let baseURL = AnimeURL.make(url)
        var sites: [TVBoxSite] = []
        if let rawSites = root["sites"] as? [[String: Any]] {
            for row in rawSites {
                let key = str(row["key"])
                let siteName = str(row["name"])
                guard !key.isEmpty || !siteName.isEmpty else { continue }
                let api = resolveRelative(str(row["api"]), base: baseURL)
                let ext = resolveRelative(str(row["ext"]), base: baseURL)
                let type = (row["type"] as? NSNumber)?.intValue
                let searchable = (row["searchable"] as? NSNumber)?.boolValue ?? true
                sites.append(TVBoxSite(key: key, name: siteName.isEmpty ? key : siteName, type: type,
                                       api: api, ext: ext, searchable: searchable))
            }
        }
        var lives: [TVBoxLive] = []
        if let rawLives = root["lives"] as? [[String: Any]] {
            for row in rawLives {
                let liveName = str(row["name"])
                let liveURL = str(row["url"])
                let group = str(row["group"])
                let ua = str(row["ua"])
                let logo = str(row["logo"])
                guard !liveURL.isEmpty else { continue }
                lives.append(TVBoxLive(name: liveName.isEmpty ? group : liveName, url: liveURL,
                                       group: group, ua: ua, logo: logo))
            }
        }
        var parses: [TVBoxParse] = []
        if let rawParses = root["parses"] as? [[String: Any]] {
            for row in rawParses {
                let pname = str(row["name"])
                let purl = str(row["url"])
                guard !pname.isEmpty || !purl.isEmpty else { continue }
                parses.append(TVBoxParse(name: pname, url: purl, type: (row["type"] as? NSNumber)?.intValue))
            }
        }
        let spider = resolveRelative(str(root["spider"]), base: baseURL)
        return TVBoxSubscription(id: UUID().uuidString,
                                 name: name.isEmpty ? "TVBox 订阅" : name,
                                 url: url,
                                 builtin: false,
                                 updatedAt: Date().timeIntervalSince1970,
                                 sites: sites,
                                 lives: lives,
                                 parses: parses,
                                 spider: spider.isEmpty ? nil : spider)
    }
}
