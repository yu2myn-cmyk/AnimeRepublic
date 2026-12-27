//
//  AnimeDanmaku.swift
//  弹幕模块：数据源 = 弹弹play 开放弹幕网络，渲染 = SwiftUI Canvas 自绘（不引第三方库）
//  兼容工程部署目标 iOS 16（避免用 iOS 17 专属 API）
//

import SwiftUI
import AVFoundation
import CryptoKit
import UIKit

// MARK: - 接口凭证

enum DanmakuSecrets {
    static var appId: String {
        ((Bundle.main.object(forInfoDictionaryKey: "DandanplayAppId") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var appSecret: String {
        ((Bundle.main.object(forInfoDictionaryKey: "DandanplayAppSecret") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var isConfigured: Bool { !appId.isEmpty && !appSecret.isEmpty }
}

// MARK: - 弹幕模型

struct DanmakuComment: Codable, Hashable, Identifiable {
    var id: Int64
    var time: Double
    var mode: Int
    var color: UInt32
    var text: String
}

enum DanmakuError: LocalizedError {
    case notConfigured
    case badResponse
    case authFailed
    case rateLimited
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "未配置弹幕接口凭证"
        case .badResponse: return "弹幕数据格式异常"
        case .authFailed: return "弹弹play 凭证被拒绝"
        case .rateLimited: return "请求太频繁，稍后再试"
        case .http(let code): return "网络错误 \(code)"
        }
    }
}

// MARK: - 弹幕来源

enum DanmakuSource: String {
    case dandanplay = "弹弹play"
    case bilibili = "哔哩哔哩"
}

// MARK: - 弹弹play 开放弹幕网络

final class DanmakuService {
    static let shared = DanmakuService()

    private let host = "https://api.dandanplay.net"
    private let session: URLSession
    private let cacheDir: URL
    private let cacheTTL: TimeInterval = 3 * 24 * 3600

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 20
        cfg.httpAdditionalHeaders = ["User-Agent": "GreasyTV-iPad/1.8 (danmaku)"]
        session = URLSession(configuration: cfg)

        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        cacheDir = base.appendingPathComponent("DanmakuCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    struct LoadResult {
        var comments: [DanmakuComment]
        var source: DanmakuSource?
    }

    /// 按「番名 + 集数」取弹幕：先弹弹play（配了凭证才走），拿不到自动换 B 站；结果带来源与本地缓存
    func load(anime: String, episode: Int) async -> LoadResult {
        let key = Self.cacheKey(anime: anime, episode: episode)
        if let cached = loadCacheEntry(key), !cached.comments.isEmpty { return cached }

        var best = LoadResult(comments: [], source: nil)
        if DanmakuSecrets.isConfigured {
            if let list = try? await dandanplayComments(anime: anime, episode: episode), !list.isEmpty {
                best = LoadResult(comments: list, source: .dandanplay)
            }
        }
        if best.comments.isEmpty {
            if let list = try? await BilibiliDanmaku.shared.fetch(anime: anime, episode: episode), !list.isEmpty {
                best = LoadResult(comments: list, source: .bilibili)
            }
        }
        // 空结果不落盘，避免一次网络抽风把「无弹幕」缓存好几天
        if !best.comments.isEmpty { saveCacheEntry(key, best) }
        return best
    }

    private func dandanplayComments(anime: String, episode: Int) async throws -> [DanmakuComment] {
        guard let episodeId = try await findEpisodeId(anime: anime, episode: episode) else { return [] }
        return try await comments(episodeId: episodeId)
    }

    // MARK: 集数检索

    private struct EpisodeSearch: Decodable {
        let animes: [AnimeHit]?
    }

    private struct AnimeHit: Decodable {
        let animeTitle: String?
        let episodes: [EpisodeHit]?
    }

    private struct EpisodeHit: Decodable {
        let episodeId: Int64
        let episodeTitle: String?
    }

    private func findEpisodeId(anime: String, episode: Int) async throws -> Int64? {
        let path = "/api/v2/search/episodes"
        let data = try await signedGET(path: path, query: [
            URLQueryItem(name: "anime", value: anime),
            URLQueryItem(name: "episode", value: String(episode))
        ])
        guard let payload = try? JSONDecoder().decode(EpisodeSearch.self, from: data) else { return nil }
        let hits = payload.animes ?? []
        if hits.isEmpty { return nil }

        let wanted = String(episode)
        for hit in hits {
            let eps = hit.episodes ?? []
            if let ep = eps.first(where: { ($0.episodeTitle ?? "").contains(wanted) }) {
                return ep.episodeId
            }
        }
        for hit in hits {
            if let ep = (hit.episodes ?? []).first { return ep.episodeId }
        }
        return nil
    }

    // MARK: 拉弹幕

    private struct CommentPayload: Decodable {
        let comments: [RawComment]?
    }

    private struct RawComment: Decodable {
        let cid: Int64?
        let p: String?
        let m: String?
    }

    private func comments(episodeId: Int64) async throws -> [DanmakuComment] {
        let path = "/api/v2/comment/\(episodeId)"
        let data = try await signedGET(path: path, query: [
            URLQueryItem(name: "withRelated", value: "true"),
            URLQueryItem(name: "chConvert", value: "0")
        ])
        guard let payload = try? JSONDecoder().decode(CommentPayload.self, from: data) else { return [] }

        var out: [DanmakuComment] = []
        out.reserveCapacity((payload.comments ?? []).count)
        var seq: Int64 = 0
        for raw in payload.comments ?? [] {
            seq += 1
            guard let p = raw.p, let text = raw.m, !text.isEmpty else { continue }
            let parts = p.split(separator: ",")
            guard parts.count >= 3,
                  let time = Double(parts[0]),
                  let mode = Int(parts[1]) else { continue }
            // 只要滚动 / 顶部 / 底部，跳过脚本类弹幕（7、8）
            guard mode == 1 || mode == 4 || mode == 5 else { continue }
            guard time >= 0, time.isFinite else { continue }
            let color = UInt32(parts[2]) ?? 0xFFFFFF
            out.append(DanmakuComment(id: raw.cid ?? seq, time: time, mode: mode, color: color, text: text))
        }
        out.sort { $0.time < $1.time }
        if out.count > 20000 { out = Array(out.prefix(20000)) }
        return out
    }

    // MARK: 签名请求（X-AppId / X-Timestamp / X-Signature）

    private func signedGET(path: String, query: [URLQueryItem]) async throws -> Data {
        let appId = DanmakuSecrets.appId
        let secret = DanmakuSecrets.appSecret
        guard !appId.isEmpty, !secret.isEmpty else { throw DanmakuError.notConfigured }
        guard var comps = URLComponents(string: host + path) else { throw DanmakuError.badResponse }
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw DanmakuError.badResponse }

        let stamp = String(Int(Date().timeIntervalSince1970))
        let raw = appId + stamp + path + secret
        let digest = SHA256.hash(data: Data(raw.utf8))
        let signature = Data(digest).base64EncodedString()

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue(appId, forHTTPHeaderField: "X-AppId")
        req.setValue(stamp, forHTTPHeaderField: "X-Timestamp")
        req.setValue(signature, forHTTPHeaderField: "X-Signature")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw DanmakuError.badResponse }
        switch http.statusCode {
        case 200...299: return data
        case 401, 403: throw DanmakuError.authFailed
        case 429: throw DanmakuError.rateLimited
        default: throw DanmakuError.http(http.statusCode)
        }
    }

    // MARK: 本地缓存

    private static func cacheKey(anime: String, episode: Int) -> String {
        // v2 前缀：早期版本会把 412 风控引起的空结果缓存下来，换 key 让旧缓存失效
        let raw = "v2|\(anime)|\(episode)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(24))
    }

    private struct CacheEntry: Codable {
        var comments: [DanmakuComment]
        var source: String?
    }

    private func loadCacheEntry(_ key: String) -> LoadResult? {
        let url = cacheDir.appendingPathComponent(key + ".json")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < cacheTTL,
              let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(CacheEntry.self, from: data) else { return nil }
        return LoadResult(comments: entry.comments, source: entry.source.flatMap { DanmakuSource(rawValue: $0) })
    }

    private func saveCacheEntry(_ key: String, _ result: LoadResult) {
        let url = cacheDir.appendingPathComponent(key + ".json")
        let entry = CacheEntry(comments: result.comments, source: result.source?.rawValue)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - 弹幕偏好

final class DanmakuPrefs: ObservableObject {
    static let shared = DanmakuPrefs()

    private let d = UserDefaults.standard

    @Published var enabled: Bool { didSet { d.set(enabled, forKey: "dm.enabled") } }
    @Published var opacity: Double { didSet { d.set(opacity, forKey: "dm.opacity") } }
    @Published var speed: Double { didSet { d.set(speed, forKey: "dm.speed") } }
    @Published var fontScale: Double { didSet { d.set(fontScale, forKey: "dm.fontScale") } }
    @Published var areaRatio: Double { didSet { d.set(areaRatio, forKey: "dm.area") } }
    @Published var offset: Double { didSet { d.set(offset, forKey: "dm.offset") } }
    @Published var blockWords: String { didSet { d.set(blockWords, forKey: "dm.block") } }

    /// 运行时诊断（不持久化），用于在设置面板里直接读出内部数字
    @Published var debugItems: Int = -1
    @Published var debugSize: String = "-"
    @Published var debugTime: String = "-"

    /// 屏蔽词：支持中英文逗号、顿号、分号、空格分隔
    var blockedList: [String] {
        blockWords
            .split(whereSeparator: { ch in
                ch == "," || ch == "，" || ch == "、" || ch == ";" || ch == "；" || ch == " "
            })
            .map { String($0) }
            .filter { !$0.isEmpty }
    }

    private init() {
        enabled = d.object(forKey: "dm.enabled") as? Bool ?? true
        opacity = d.object(forKey: "dm.opacity") as? Double ?? 0.9
        speed = d.object(forKey: "dm.speed") as? Double ?? 1.0
        fontScale = d.object(forKey: "dm.fontScale") as? Double ?? 1.0
        areaRatio = d.object(forKey: "dm.area") as? Double ?? 0.45
        offset = d.object(forKey: "dm.offset") as? Double ?? 0.0
        blockWords = d.string(forKey: "dm.block") ?? ""
    }
}

// MARK: - 轨道排布与绘制

struct DanmakuEngine {
    struct Item {
        let time: Double
        let mode: Int
        let text: String
        let color: Color
        let lane: Int
        let width: CGFloat
    }

    private(set) var items: [Item] = []
    private(set) var fontSize: CGFloat = 16
    private(set) var laneHeight: CGFloat = 22
    private(set) var duration: Double = 9
    private(set) var topInset: CGFloat = 12

    static let empty = DanmakuEngine(items: [], fontSize: 16, laneHeight: 22, duration: 9, topInset: 12)

    private init(items: [Item], fontSize: CGFloat, laneHeight: CGFloat, duration: Double, topInset: CGFloat) {
        self.items = items
        self.fontSize = fontSize
        self.laneHeight = laneHeight
        self.duration = duration
        self.topInset = topInset
    }

    init(comments: [DanmakuComment], size: CGSize, fontScale: Double, speed: Double, areaRatio: Double, blocked: [String]) {
        let fs = max(11.0, 16.0 * fontScale)
        let font = UIFont.systemFont(ofSize: fs, weight: .semibold)
        let lh = ceil(font.lineHeight + 3)
        let inset: CGFloat = 12
        let dur = max(4.0, 9.0 / max(0.25, speed))

        var kept: [(DanmakuComment, CGFloat)] = []
        kept.reserveCapacity(comments.count)
        for c in comments {
            if !blocked.isEmpty, blocked.contains(where: { c.text.contains($0) }) { continue }
            let w = (c.text as NSString).size(withAttributes: [.font: font]).width
            kept.append((c, ceil(w) + 2))
        }

        let usableHeight = max(lh, size.height * max(0.15, min(1.0, areaRatio)) - inset)
        let laneCount = max(1, Int(usableHeight / lh))
        let fixedLaneCount = min(laneCount, 3)

        var scrollFree = [Double](repeating: -1, count: laneCount)
        var fixedFree = [Double](repeating: -1, count: fixedLaneCount)
        var built: [Item] = []
        built.reserveCapacity(kept.count)

        for (c, w) in kept {
            let color = DanmakuEngine.color(from: c.color)
            if c.mode == 1 {
                var lane = -1
                for i in 0..<laneCount where c.time >= scrollFree[i] {
                    lane = i
                    break
                }
                if lane < 0 { continue }
                // 上一条尾巴完全进屏后，才允许下一条进入同一轨道，保证不叠字
                let advance = (w + 26) * dur / max(1, size.width + w)
                scrollFree[lane] = c.time + advance
                built.append(Item(time: c.time, mode: 1, text: c.text, color: color, lane: lane, width: w))
            } else {
                if fixedLaneCount == 0 { continue }
                var lane = -1
                for i in 0..<fixedLaneCount where c.time >= fixedFree[i] {
                    lane = i
                    break
                }
                if lane < 0 { continue }
                fixedFree[lane] = c.time + 4.5
                built.append(Item(time: c.time, mode: c.mode, text: c.text, color: color, lane: lane, width: w))
            }
        }

        self.items = built
        self.fontSize = fs
        self.laneHeight = lh
        self.duration = dur
        self.topInset = inset
    }

    private static func color(from rgb: UInt32) -> Color {
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private func lowerBound(_ time: Double) -> Int {
        var lo = 0
        var hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if items[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    func draw(_ ctx: inout GraphicsContext, size: CGSize, t: Double) {
        guard !items.isEmpty, size.width > 1, size.height > 1, t.isFinite else { return }
        var canvas = ctx
        canvas.addFilter(.shadow(color: Color.black.opacity(0.9), radius: 1.6, x: 0, y: 0))

        var i = lowerBound(t - duration - 1)
        while i < items.count {
            let item = items[i]
            if item.time > t { break }
            i += 1

            if item.mode == 1 {
                let v = (size.width + item.width) / duration
                let x = size.width - (t - item.time) * v
                if x > size.width + 6 || x + item.width < -6 { continue }
                let y = topInset + laneHeight * CGFloat(item.lane) + laneHeight * 0.5
                canvas.draw(resolve(item, in: canvas), at: CGPoint(x: x, y: y), anchor: .leading)
            } else {
                if t - item.time > 4.5 { continue }
                let y: CGFloat = item.mode == 5
                    ? topInset + laneHeight * CGFloat(item.lane) + laneHeight * 0.5
                    : size.height - 96 - laneHeight * CGFloat(item.lane) - laneHeight * 0.5
                canvas.draw(resolve(item, in: canvas), at: CGPoint(x: size.width * 0.5, y: y), anchor: .center)
            }
        }
    }

    private func resolve(_ item: Item, in ctx: GraphicsContext) -> GraphicsContext.ResolvedText {
        ctx.resolve(
            Text(item.text)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(item.color)
        )
    }
}

// MARK: - 弹幕层

/// 诊断用：只打一次日志
enum DanmakuTrace {
    static var once = false
}

struct DanmakuOverlay: View {
    let player: AVPlayer
    let comments: [DanmakuComment]
    let isPlaying: Bool
    /// 非 AVPlayer 播放（如 VLC 内核）时，用它提供播放时间
    var externalTime: (() -> Double)? = nil

    @ObservedObject private var prefs = DanmakuPrefs.shared
    @State private var engine: DanmakuEngine = .empty
    @State private var lastSize: CGSize = .zero

    private func currentSeconds() -> Double {
        if let externalTime {
            let e = externalTime()
            if e.isFinite, e > 0 { return e }
        }
        let a = player.currentTime().seconds
        if a.isFinite, a > 0 { return a }
        if let externalTime {
            let e = externalTime()
            if e.isFinite { return e }
        }
        return a.isFinite ? a : 0
    }

    var body: some View {
        GeometryReader { geo in
            // 用 periodic 而不是 animation(paused:)：播放状态不可靠时动画时间轴会整体冻结，
            // 这里无条件按 30fps 重绘，暂停时播放时间不变，画面自然静止，不会闪。
            TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
                Canvas { ctx, size in
                    guard prefs.enabled else { return }
                    var eng = engine
                    if eng.items.isEmpty, !comments.isEmpty, size.width > 1, size.height > 1 {
                        eng = DanmakuEngine(comments: comments,
                                            size: size,
                                            fontScale: prefs.fontScale,
                                            speed: prefs.speed,
                                            areaRatio: prefs.areaRatio,
                                            blocked: prefs.blockedList)
                    }
                    guard !eng.items.isEmpty else { return }
                    let seconds = currentSeconds()
                    guard seconds.isFinite, seconds >= 0 else { return }
                    var canvas = ctx
                    canvas.opacity = prefs.opacity
                    eng.draw(&canvas, size: size, t: seconds + prefs.offset)
                }
            }
            .onAppear {
                rebuild(geo.size)
                retryRebuild(geo.size, left: 6)
            }
            .onChange(of: geo.size) { newValue in rebuild(newValue) }
            .onChange(of: comments) { _ in rebuild(lastSize == .zero ? geo.size : lastSize) }
            .onChange(of: prefs.fontScale) { _ in rebuild(lastSize) }
            .onChange(of: prefs.speed) { _ in rebuild(lastSize) }
            .onChange(of: prefs.areaRatio) { _ in rebuild(lastSize) }
            .onChange(of: prefs.blockWords) { _ in rebuild(lastSize) }
        }
        .allowsHitTesting(false)
    }

    /// 兜底：若首次 rebuild 因尺寸为 0 或数据未到位没排出弹幕，每 0.6 秒重试，最多 6 次
    private func retryRebuild(_ size: CGSize, left: Int) {
        guard left > 0 else { return }
        guard !comments.isEmpty else { return }
        if !engine.items.isEmpty { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if engine.items.isEmpty, !comments.isEmpty {
                rebuild(lastSize == .zero ? size : lastSize)
            }
            retryRebuild(size, left: left - 1)
        }
    }

    private func rebuild(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else {
            NSLog("[DM] rebuild skipped size=%.0fx%.0f comments=%d", size.width, size.height, comments.count)
            return
        }
        lastSize = size
        engine = DanmakuEngine(comments: comments,
                               size: size,
                               fontScale: prefs.fontScale,
                               speed: prefs.speed,
                               areaRatio: prefs.areaRatio,
                               blocked: prefs.blockedList)
        let t = currentSeconds()
        prefDebug(size: size, items: engine.items.count, t: t)
        NSLog("[DM] rebuild size=%.0fx%.0f comments=%d items=%d playing=%d enabled=%d t=%.1f",
              size.width, size.height, comments.count, engine.items.count,
              isPlaying ? 1 : 0, prefs.enabled ? 1 : 0, t)
    }

    private func prefDebug(size: CGSize, items: Int, t: Double) {
        prefs.debugItems = items
        prefs.debugSize = "\(Int(size.width))x\(Int(size.height))"
        prefs.debugTime = String(format: "%.1fs", t)
    }
}

/// 弹幕层容器：画面比例模式下与视频画面严格对齐，其余模式铺满
struct DanmakuLayer: View {
    let player: AVPlayer
    let comments: [DanmakuComment]
    let isPlaying: Bool
    let aspectMode: Int
    let containerSize: CGSize
    var externalTime: (() -> Double)? = nil

    var body: some View {
        Group {
            if aspectMode == 2 || aspectMode == 3 {
                let ratio: CGFloat = aspectMode == 2 ? 16.0 / 9.0 : 4.0 / 3.0
                let w = min(containerSize.width, containerSize.height * ratio)
                let h = w / ratio
                DanmakuOverlay(player: player, comments: comments, isPlaying: isPlaying, externalTime: externalTime)
                    .frame(width: w, height: h)
            } else {
                DanmakuOverlay(player: player, comments: comments, isPlaying: isPlaying, externalTime: externalTime)
                    .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 弹幕设置面板

struct DanmakuSettingsSheet: View {
    let comments: [DanmakuComment]
    var source: String? = nil

    @ObservedObject private var prefs = DanmakuPrefs.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("显示") {
                    Toggle("显示弹幕", isOn: $prefs.enabled)

                    HStack {
                        Text("不透明度")
                        Slider(value: $prefs.opacity, in: 0.2...1.0)
                        Text("\(Int(prefs.opacity * 100))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 46, alignment: .trailing)
                    }

                    HStack {
                        Text("滚动速度")
                        Slider(value: $prefs.speed, in: 0.5...2.0)
                        Text(String(format: "%.2fx", prefs.speed))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 46, alignment: .trailing)
                    }

                    HStack {
                        Text("字号")
                        Slider(value: $prefs.fontScale, in: 0.7...1.6)
                        Text(String(format: "%.2fx", prefs.fontScale))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 46, alignment: .trailing)
                    }

                    HStack {
                        Text("显示区域")
                        Slider(value: $prefs.areaRatio, in: 0.25...0.9)
                        Text("\(Int(prefs.areaRatio * 100))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 46, alignment: .trailing)
                    }
                }

                Section("时间轴") {
                    HStack {
                        Text("偏移")
                        Slider(value: $prefs.offset, in: -10...10, step: 0.5)
                        Text(String(format: "%+.1fs", prefs.offset))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .trailing)
                    }
                }

                Section("屏蔽词") {
                    TextField("多个词用逗号分隔，例如：前排,打卡", text: $prefs.blockWords, axis: .vertical)
                        .lineLimit(1...4)
                }

                Section("数据源") {
                    HStack {
                        Text("弹幕库")
                        Spacer()
                        Text(source ?? "自动匹配")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("本集弹幕")
                        Spacer()
                        Text(comments.isEmpty ? "暂无" : "\(comments.count) 条")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("已排布")
                        Spacer()
                        Text(prefs.debugItems < 0 ? "待渲染" : "\(prefs.debugItems) 条")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("画面区")
                        Spacer()
                        Text("\(prefs.debugSize) · \(prefs.debugTime)")
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    Text("弹幕按番名与集数自动匹配：优先弹弹play 弹幕库，取不到时自动换用哔哩哔哩弹幕库；与本地片源时间轴可能有偏差，可用「偏移」微调。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("弹幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 哔哩哔哩弹幕库（无需凭证的兜底源）

/// 番名 → 番剧 season → 对应集 cid → comment.bilibili.com 的 XML 弹幕
final class BilibiliDanmaku {
    static let shared = BilibiliDanmaku()

    private let session: URLSession
    private let api = "https://api.bilibili.com"
    /// B 站接口要求带 buvid3 cookie，否则一律返回 412（风控）；这里生成一个稳定的本地值
    private let buvid: String

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.httpShouldSetCookies = true
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
            "Referer": "https://www.bilibili.com/",
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9"
        ]
        session = URLSession(configuration: cfg)
        buvid = UUID().uuidString.replacingOccurrences(of: "-", with: "") + "infoc"
    }

    /// 统一的带 cookie 请求
    private func request(_ url: URL, timeout: TimeInterval) async -> (Data, Int)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("buvid3=\(buvid)", forHTTPHeaderField: "Cookie")
        guard let res = try? await session.data(for: req),
              let http = res.1 as? HTTPURLResponse else { return nil }
        return (res.0, http.statusCode)
    }

    func fetch(anime: String, episode: Int) async throws -> [DanmakuComment] {
        let seasons = try await searchSeasons(keyword: anime)
        for season in seasons.prefix(3) {
            guard let seasonId = season.seasonId else { continue }
            guard let eps = try? await episodes(seasonId: seasonId), !eps.isEmpty else { continue }
            guard let cid = Self.pickCid(eps: eps, episode: episode) else { continue }
            if let list = try? await danmaku(cid: cid), !list.isEmpty { return list }
        }
        return []
    }

    // MARK: 搜索番剧

    private struct SearchItem: Decodable {
        let seasonId: Int64?
        let mediaId: Int64?
        let title: String?

        enum CodingKeys: String, CodingKey {
            case seasonId = "season_id"
            case mediaId = "media_id"
            case title
        }
    }

    private struct SearchData: Decodable {
        let result: [SearchItem]?
    }

    private struct SearchResp: Decodable {
        let code: Int?
        let data: SearchData?
    }

    private func searchSeasons(keyword: String) async throws -> [SearchItem] {
        for candidate in Self.keywordVariants(keyword) {
            guard let encoded = candidate.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "\(api)/x/web-interface/search/type?search_type=media_bangumi&keyword=\(encoded)") else { continue }
            guard let res = await request(url, timeout: 15), res.1 == 200,
                  let payload = try? JSONDecoder().decode(SearchResp.self, from: res.0),
                  payload.code == 0 else { continue }
            let hits = payload.data?.result ?? []
            let ranked = hits
                .map { ($0, Self.score(title: Self.clean($0.title ?? ""), target: keyword)) }
                .filter { $0.1 > 0 }
                .sorted { $0.1 > $1.1 }
                .map { $0.0 }
            if !ranked.isEmpty { return ranked }
        }
        return []
    }

    /// 番名可能带副标题或季数，逐级放宽再搜
    private static func keywordVariants(_ name: String) -> [String] {
        var list: [String] = []
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { list.append(trimmed) }

        let noBracket = trimmed
            .replacingOccurrences(of: "《", with: "")
            .replacingOccurrences(of: "》", with: "")
            .replacingOccurrences(of: "【", with: "")
            .replacingOccurrences(of: "】", with: "")
        if noBracket != trimmed, !noBracket.isEmpty { list.append(noBracket) }

        let head = noBracket
            .split(whereSeparator: { " 　-_·:：|/".contains($0) })
            .first
            .map(String.init) ?? ""
        if !head.isEmpty, head != noBracket { list.append(head) }

        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    private static func clean(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "<em class=\"keyword\">", with: "")
            .replacingOccurrences(of: "</em>", with: "")
        s = s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "第", with: "")
            .replacingOccurrences(of: "季", with: "")
    }

    private static func score(title: String, target: String) -> Int {
        let t = normalized(title)
        let g = normalized(target)
        guard !t.isEmpty, !g.isEmpty else { return 0 }
        if t == g { return 100 }
        if t.contains(g) { return 80 - min(20, abs(t.count - g.count)) }
        if g.contains(t) { return 60 - min(20, abs(t.count - g.count)) }
        let prefix = zip(t, g).prefix { $0 == $1 }.count
        return prefix >= 3 ? prefix : 0
    }

    // MARK: 分集

    private struct SeasonEp: Decodable {
        let id: Int64?
        let cid: Int64?
        let title: String?
        let longTitle: String?

        enum CodingKeys: String, CodingKey {
            case id, cid, title
            case longTitle = "long_title"
        }
    }

    private struct SeasonResult: Decodable {
        let episodes: [SeasonEp]?
    }

    private struct SeasonResp: Decodable {
        let code: Int?
        let result: SeasonResult?
    }

    private func episodes(seasonId: Int64) async throws -> [SeasonEp] {
        guard let url = URL(string: "\(api)/pgc/view/web/season?season_id=\(seasonId)") else { return [] }
        guard let res = await request(url, timeout: 15), res.1 == 200,
              let payload = try? JSONDecoder().decode(SeasonResp.self, from: res.0),
              payload.code == 0 else { return [] }
        return payload.result?.episodes ?? []
    }

    private static func pickCid(eps: [SeasonEp], episode: Int) -> Int64? {
        let numbered = eps.first { Int(($0.title ?? "").trimmingCharacters(in: .whitespaces)) == episode }
        if let cid = numbered?.cid, cid > 0 { return cid }
        let idx = episode - 1
        if eps.indices.contains(idx), let cid = eps[idx].cid, cid > 0 { return cid }
        return eps.first(where: { ($0.cid ?? 0) > 0 })?.cid
    }

    // MARK: 弹幕 XML

    private func danmaku(cid: Int64) async throws -> [DanmakuComment] {
        guard let url = URL(string: "https://comment.bilibili.com/\(cid).xml") else { return [] }
        guard let res = await request(url, timeout: 20), res.1 == 200, !res.0.isEmpty else { return [] }

        let parser = XMLParser(data: res.0)
        let delegate = DanmakuXMLDelegate()
        parser.delegate = delegate
        parser.parse()

        var out = delegate.out
        out.sort { $0.time < $1.time }
        if out.count > 20000 { out = Array(out.prefix(20000)) }
        return out
    }
}

private final class DanmakuXMLDelegate: NSObject, XMLParserDelegate {
    private(set) var out: [DanmakuComment] = []
    private var pendingParams: String?
    private var buffer = ""
    private var seq: Int64 = 0

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        if elementName == "d" {
            pendingParams = attributeDict["p"]
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if pendingParams != nil { buffer += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if pendingParams != nil, let s = String(data: CDATABlock, encoding: .utf8) { buffer += s }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        guard elementName == "d", let params = pendingParams else { return }
        defer {
            pendingParams = nil
            buffer = ""
        }
        let parts = params.split(separator: ",")
        guard parts.count >= 4,
              let time = Double(parts[0]),
              let mode = Int(parts[1]),
              time >= 0, time.isFinite else { return }
        guard mode == 1 || mode == 4 || mode == 5 else { return }
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        seq += 1
        let color = UInt32(parts[3]) ?? 0xFFFFFF
        out.append(DanmakuComment(id: seq, time: time, mode: mode, color: color, text: text))
    }
}
