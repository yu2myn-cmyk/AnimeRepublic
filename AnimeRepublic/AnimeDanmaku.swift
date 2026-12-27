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

    /// 按「番名 + 集数」取弹幕；命中本地缓存就直接用，减少对服务端的请求
    func fetch(anime: String, episode: Int) async throws -> [DanmakuComment] {
        guard DanmakuSecrets.isConfigured else { throw DanmakuError.notConfigured }
        let key = Self.cacheKey(anime: anime, episode: episode)
        if let cached = loadCache(key) { return cached }
        guard let episodeId = try await findEpisodeId(anime: anime, episode: episode) else {
            saveCache(key, [])
            return []
        }
        let list = try await comments(episodeId: episodeId)
        saveCache(key, list)
        return list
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
        let raw = "\(anime)|\(episode)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(24))
    }

    private func loadCache(_ key: String) -> [DanmakuComment]? {
        let url = cacheDir.appendingPathComponent(key + ".json")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < cacheTTL,
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([DanmakuComment].self, from: data) else { return nil }
        return list
    }

    private func saveCache(_ key: String, _ list: [DanmakuComment]) {
        let url = cacheDir.appendingPathComponent(key + ".json")
        guard let data = try? JSONEncoder().encode(list) else { return }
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

struct DanmakuOverlay: View {
    let player: AVPlayer
    let comments: [DanmakuComment]
    let isPlaying: Bool

    @ObservedObject private var prefs = DanmakuPrefs.shared
    @State private var engine: DanmakuEngine = .empty
    @State private var lastSize: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { _ in
                Canvas { ctx, size in
                    guard prefs.enabled, !engine.items.isEmpty else { return }
                    let seconds = player.currentTime().seconds
                    guard seconds.isFinite, seconds >= 0 else { return }
                    var canvas = ctx
                    canvas.opacity = prefs.opacity
                    engine.draw(&canvas, size: size, t: seconds + prefs.offset)
                }
            }
            .onAppear { rebuild(geo.size) }
            .onChange(of: geo.size) { newValue in rebuild(newValue) }
            .onChange(of: comments) { _ in rebuild(lastSize) }
            .onChange(of: prefs.fontScale) { _ in rebuild(lastSize) }
            .onChange(of: prefs.speed) { _ in rebuild(lastSize) }
            .onChange(of: prefs.areaRatio) { _ in rebuild(lastSize) }
            .onChange(of: prefs.blockWords) { _ in rebuild(lastSize) }
        }
        .allowsHitTesting(false)
    }

    private func rebuild(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        lastSize = size
        engine = DanmakuEngine(comments: comments,
                               size: size,
                               fontScale: prefs.fontScale,
                               speed: prefs.speed,
                               areaRatio: prefs.areaRatio,
                               blocked: prefs.blockedList)
    }
}

/// 弹幕层容器：画面比例模式下与视频画面严格对齐，其余模式铺满
struct DanmakuLayer: View {
    let player: AVPlayer
    let comments: [DanmakuComment]
    let isPlaying: Bool
    let aspectMode: Int
    let containerSize: CGSize

    var body: some View {
        Group {
            if aspectMode == 2 || aspectMode == 3 {
                let ratio: CGFloat = aspectMode == 2 ? 16.0 / 9.0 : 4.0 / 3.0
                let w = min(containerSize.width, containerSize.height * ratio)
                let h = w / ratio
                DanmakuOverlay(player: player, comments: comments, isPlaying: isPlaying)
                    .frame(width: w, height: h)
            } else {
                DanmakuOverlay(player: player, comments: comments, isPlaying: isPlaying)
                    .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 弹幕设置面板

struct DanmakuSettingsSheet: View {
    let comments: [DanmakuComment]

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
                        Text("弹弹play")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("本集弹幕")
                        Spacer()
                        Text(comments.isEmpty ? "暂无" : "\(comments.count) 条")
                            .foregroundColor(.secondary)
                    }
                    if !DanmakuSecrets.isConfigured {
                        Text("尚未配置接口凭证（AppId / AppSecret），暂时不会加载弹幕。")
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }

                Section {
                    Text("弹幕取自弹弹play 用户弹幕库，按番名与集数自动匹配；与本地片源时间轴可能有偏差，可用「偏移」微调。")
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
