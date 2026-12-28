import SwiftUI
import AVFoundation
import AVKit
import UIKit
import MediaPlayer

struct PlayRequest: Identifiable, Hashable {
    let id = UUID()
    let animeId: String
    let animeName: String
    let pic: String
    let source: AnimeSource
    let startIndex: Int
    let resumePosition: Double
    var siteSubID: String = ""
    var siteKey: String = ""
    var siteName: String = ""
    var saveHistory: Bool = true
    var isLive: Bool = false
    var liveChannels: [LiveChannelRef] = []
    var liveIndex: Int = 0
}

struct LiveChannelRef: Hashable {
    let name: String
    let url: String
    let group: String
}

/// 手势热区：整屏减去底部指定高度，保证控制条上的按钮始终可点
struct PlayerGestureArea: Shape {
    var bottomInset: CGFloat

    func path(in rect: CGRect) -> Path {
        let height = max(0, rect.height - bottomInset)
        return Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: height))
    }
}

/// 量出底部控制条的真实高度，手势热区按它让位，避免写死 148 时高矮对不上
struct PlayerBottomBarHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - 播放器视图模型

final class AnimePlayerViewModel: ObservableObject {
    let player = AVPlayer()
    let request: PlayRequest

    @Published var isPlaying = false
    @Published var isLoading = true
    @Published var errorText: String?
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var controlsVisible = true
    @Published var speed: Double = 1.0
    @Published var currentIndex: Int
    @Published var liveIndex: Int
    @Published var resolvedURL: String = ""
    @Published var vlcRequest: VLCPlaybackRequest?

    var onSaveProgress: ((Double, Double, Int, Bool) -> Void)?

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var hideTimer: Timer?
    private var saveTimer: Timer?
    private var lastInteraction = Date()
    private var loadToken = 0
    private var savedOnExit = false
    private var remuxServer: RemuxHLSServer?
    private var mp4RemuxServer: MP4RemuxHLSServer?
    private var mediaProxy: MediaProxyServer?

    init(request: PlayRequest) {
        self.request = request
        self.currentIndex = request.startIndex
        self.liveIndex = request.liveIndex
        player.allowsExternalPlayback = true
        prepareAudioSession()
        addTimeObserver()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.hideTick()
        }
        saveTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.save(completed: false)
        }
    }

    deinit {
        save(completed: false)
        stopPlayback()
        hideTimer?.invalidate()
        saveTimer?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        statusObserver?.invalidate()
    }

    /// 离开播放页：保存进度并立即停止播放（防止回到首页/其它页面还有声音）
    func stop() {
        save(completed: false)
        stopPlayback()
    }

    private func stopPlayback() {
        loadToken += 1
        remuxServer?.stop()
        remuxServer = nil
        mp4RemuxServer?.stop()
        mp4RemuxServer = nil
        mediaProxy?.stop()
        mediaProxy = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isLoading = false
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        statusObserver?.invalidate()
        hideTimer?.invalidate()
        saveTimer?.invalidate()
    }

    // MARK: 对外

    func start() {
        load(index: currentIndex, resume: request.resumePosition)
    }

    func retry() {
        load(index: currentIndex, resume: currentTime)
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0 && currentTime >= duration - 0.3 {
                seek(to: 0)
            }
            player.playImmediately(atRate: Float(isBoosting ? boostRate : speed))
            isPlaying = true
        }
    }

    func seek(to value: Double) {
        let clamped = min(max(value, 0), max(duration, 0))
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        currentTime = clamped
    }

    func setSpeed(_ value: Double) {
        speed = value
        applyRateIfPossible(Float(value))
    }

    // MARK: 长按变速

    /// 长按加速是否正在生效
    private(set) var isBoosting = false
    /// 加速过程中检测到时间回退的次数（防鬼畜）
    private var boostBackJumps = 0

    /// 当前片源能承受的加速倍率：能快进的才给 3×，HLS/流媒体一般只稳到 2×
    var boostRate: Double {
        if let item = player.currentItem, item.canPlayFastForward { return 3.0 }
        return 2.0
    }

    /// 开始长按加速。全程只切一次速率；
    /// 并且必须用 playImmediately 跳过「等待缓冲」状态：
    /// 直接改 rate 时播放器在高倍速下会反复进入 waiting、不断重开当前分片，
    /// 画面就表现为在同一个 1 秒片段里来回重复、看着像加速没生效。
    @discardableResult
    func beginBoost() -> Bool {
        guard !isBoosting else { return false }
        isBoosting = true
        boostBackJumps = 0
        applyBoost()
        return true
    }

    private func applyBoost() {
        guard isBoosting, !isLoading else { return }
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        let target = Float(boostRate)
        player.automaticallyWaitsToMinimizeStalling = false
        player.defaultRate = target
        if isPlaying || player.rate != 0 {
            player.playImmediately(atRate: target)
            isPlaying = true
        }
    }

    /// 结束长按加速，回到按住前的速度
    func endBoost() {
        guard isBoosting else { return }
        isBoosting = false
        boostBackJumps = 0
        player.defaultRate = Float(speed)
        guard isPlaying else {
            player.automaticallyWaitsToMinimizeStalling = true
            return
        }
        // 从 3 倍速直接砸回 1 倍速会让音频重新起播、听感上卡一两下；
        // 这里分两级回落，并延迟恢复自动缓冲策略，避免瞬间触发重新缓冲。
        let mid = Float((boostRate + speed) / 2)
        let target = Float(speed)
        player.rate = mid
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let strongSelf = self, !strongSelf.isBoosting else { return }
            if abs(strongSelf.player.rate - target) > 0.001 {
                strongSelf.player.rate = target
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let strongSelf = self, !strongSelf.isBoosting else { return }
                strongSelf.player.automaticallyWaitsToMinimizeStalling = true
            }
        }
    }

    /// 只在播放器真正在播并且已就绪时才改 rate；
    /// 未就绪时先写 defaultRate，等 item ready 后由状态回调补上，避免“按住没反应”。
    private func applyRateIfPossible(_ value: Float) {
        // 加速期间不允许普通速率把它盖回去
        guard !isBoosting else { return }
        player.defaultRate = value
        guard isPlaying, player.rate != 0 else { return }
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        if abs(player.rate - value) > 0.001 {
            player.rate = value
        }
    }

    func nextEpisode(auto: Bool = false) {
        guard currentIndex + 1 < request.source.episodes.count else {
            if auto { save(completed: true); isPlaying = false; controlsVisible = true }
            return
        }
        save(completed: false)
        currentIndex += 1
        load(index: currentIndex, resume: 0)
    }

    func previousEpisode() {
        guard currentIndex > 0 else { return }
        save(completed: false)
        currentIndex -= 1
        load(index: currentIndex, resume: 0)
    }

    func playEpisode(at index: Int) {
        guard request.source.episodes.indices.contains(index), index != currentIndex else { return }
        save(completed: false)
        currentIndex = index
        load(index: currentIndex, resume: 0)
    }

    func bumpInteraction() {
        lastInteraction = Date()
        if !controlsVisible {
            withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
        }
    }

    func toggleControls() {
        withAnimation(.easeInOut(duration: 0.18)) {
            controlsVisible.toggle()
            lastInteraction = Date()
        }
    }

    func save(completed: Bool = false) {
        onSaveProgress?(currentTime, duration, currentIndex, completed)
    }

    var episodeTitle: String {
        if request.isLive {
            let list = request.liveChannels
            return list.indices.contains(liveIndex) ? list[liveIndex].name : request.animeName
        }
        let eps = request.source.episodes
        return eps.indices.contains(currentIndex) ? eps[currentIndex] : "第 \(currentIndex + 1) 集"
    }

    /// 直播切换到指定频道
    func switchLive(to index: Int) {
        guard request.isLive, request.liveChannels.indices.contains(index), index != liveIndex else { return }
        liveIndex = index
        load(index: currentIndex, resume: 0)
    }

    var hasNext: Bool { currentIndex + 1 < request.source.episodes.count }
    var hasPrevious: Bool { currentIndex > 0 }

    // MARK: 内部

    private func prepareAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func addTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            let seconds = CMTimeGetSeconds(time)
            // 加速时如果播放时间明显往回跳，说明播放器在反复重开当前分片（就是“同一段来回重复”），
            // 这里自动把倍率降到 2×，宁可慢一点也不要卡成鬼畜
            if self.isBoosting, seconds.isFinite, seconds >= 0, self.currentTime - seconds > 0.4, self.player.rate > 2.05 {
                self.boostBackJumps += 1
                if self.boostBackJumps >= 2 {
                    self.boostBackJumps = 0
                    self.player.defaultRate = 2.0
                    self.player.playImmediately(atRate: 2.0)
                }
            }
            if seconds.isFinite && seconds >= 0 {
                self.currentTime = seconds
            }
            if let itemDuration = self.player.currentItem?.duration {
                let total = CMTimeGetSeconds(itemDuration)
                if total.isFinite && total > 0 {
                    self.duration = total
                }
            }
        }
    }

    struct HLSProbeResult {
        let mediaURL: URL
        let isHEVC: Bool
        let needsVLC: Bool
    }

    /// 解析 HLS：跟随 302 与 master playlist，选出真实媒体 m3u8，并判断 HEVC / 不兼容音频（AC3/EAC3/DTS）。
    static func probeHLS(_ url: URL) async -> HLSProbeResult? {
        var current = url
        var text = ""
        var masterNeedsVLC = false
        for _ in 0..<3 {
            var preq = URLRequest(url: current)
            preq.timeoutInterval = 8
            preq.setValue(AnimeAPI.ua, forHTTPHeaderField: "User-Agent")
            guard let (pd, presp) = try? await URLSession.shared.data(for: preq), !pd.isEmpty else { return nil }
            // 直播源经常 302 到其它域名的真实 m3u8，后续相对路径必须基于重定向后的最终地址解析
            if let finalURL = presp.url { current = finalURL }
            text = String(data: pd, encoding: .utf8) ?? String(decoding: pd, as: UTF8.self)
            guard text.contains("#EXTM3U") else { return nil }
            let lowerMaster = text.lowercased()
            if lowerMaster.contains("ac-3") || lowerMaster.contains("ec-3") || lowerMaster.contains("dtsc") || lowerMaster.contains("dtsh") || lowerMaster.contains("dtsl") || lowerMaster.contains("dtsx") {
                masterNeedsVLC = true
            }
            if text.contains("#EXT-X-STREAM-INF") {
                guard let variant = TSRemuxer.bestVariantURL(text, base: current), variant != current else { return nil }
                current = variant
                continue
            }
            break
        }
        guard text.contains("#EXTM3U") else { return nil }
        if text.contains("EXT-X-MAP") {
            return HLSProbeResult(mediaURL: current, isHEVC: false, needsVLC: masterNeedsVLC)
        }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        for first in lines.prefix(2) {
            guard let segURL = URL(string: first, relativeTo: current)?.absoluteURL else { continue }
            var sreq = URLRequest(url: segURL)
            sreq.timeoutInterval = 8
            sreq.setValue("bytes=0-524287", forHTTPHeaderField: "Range")
            sreq.setValue(AnimeAPI.ua, forHTTPHeaderField: "User-Agent")
            guard let (sd, _) = try? await URLSession.shared.data(for: sreq), !sd.isEmpty else { continue }
            let bytes = [UInt8](sd)
            let hevc = tsContainsHEVC(bytes)
            let unsupportedAudio = tsHasUnsupportedAudio(bytes)
            if hevc || unsupportedAudio || masterNeedsVLC {
                return HLSProbeResult(mediaURL: current, isHEVC: hevc, needsVLC: true)
            }
        }
        return HLSProbeResult(mediaURL: current, isHEVC: false, needsVLC: masterNeedsVLC)
    }

    static func isHEVCTSPlaylist(_ url: URL) async -> Bool {
        await probeHLS(url)?.isHEVC ?? false
    }

    /// 解析 TS 的 PAT/PMT，判断是否有 stream_type 0x24 (HEVC)
    static func tsContainsHEVC(_ data: [UInt8]) -> Bool {
        let n = data.count
        var off = 0
        var pmtPid: Int? = nil
        while off + 188 <= n {
            if data[off] != 0x47 { off += 1; continue }
            let pid = ((Int(data[off + 1]) & 0x1f) << 8) | Int(data[off + 2])
            let pusi = (data[off + 1] & 0x40) != 0
            let afc = (data[off + 3] >> 4) & 3
            var p = off + 4
            if afc & 2 != 0 {
                let alen = Int(data[off + 4])
                p += 1 + alen
            }
            if pusi && p < off + 188 && afc & 1 != 0 {
                let ptr = Int(data[p])
                p += 1 + ptr
                if pid == 0 && p + 8 <= off + 188 {
                    let secLen = ((Int(data[p + 1]) & 0x0f) << 8) | Int(data[p + 2])
                    let end = min(p + 3 + secLen - 4, off + 188)
                    var q = p + 8
                    while q + 4 <= end {
                        let prog = (Int(data[q]) << 8) | Int(data[q + 1])
                        let mapPid = ((Int(data[q + 2]) & 0x1f) << 8) | Int(data[q + 3])
                        if prog != 0 { pmtPid = mapPid }
                        q += 4
                    }
                } else if let target = pmtPid, pid == target && p + 12 <= off + 188 {
                    let secLen = ((Int(data[p + 1]) & 0x0f) << 8) | Int(data[p + 2])
                    let end = min(p + 3 + secLen - 4, off + 188)
                    let progInfoLen = ((Int(data[p + 10]) & 0x0f) << 8) | Int(data[p + 11])
                    var q = p + 12 + progInfoLen
                    while q + 5 <= end {
                        let st = data[q]
                        if st == 0x24 { return true }
                        let esLen = ((Int(data[q + 3]) & 0x0f) << 8) | Int(data[q + 4])
                        q += 5 + esLen
                    }
                    return false
                }
            }
            off += 188
        }
        return false
    }

    /// 检测 TS PMT 中是否存在 AVPlayer 不支持的音频类型（AC3 0x81 / EAC3 0x87 / DTS 等）
    static func tsHasUnsupportedAudio(_ data: [UInt8]) -> Bool {
        let n = data.count
        var off = 0
        var pmtPid: Int? = nil
        while off + 188 <= n {
            if data[off] != 0x47 { off += 1; continue }
            let pid = ((Int(data[off + 1]) & 0x1f) << 8) | Int(data[off + 2])
            let pusi = (data[off + 1] & 0x40) != 0
            let afc = (data[off + 3] >> 4) & 3
            var p = off + 4
            if afc & 2 != 0 && p < off + 188 {
                let alen = Int(data[off + 4])
                p += 1 + alen
            }
            if pusi && p < off + 188 && afc & 1 != 0 {
                let ptr = Int(data[p])
                p += 1 + ptr
                if pid == 0 && p + 8 <= off + 188 {
                    let secLen = ((Int(data[p + 1]) & 0x0f) << 8) | Int(data[p + 2])
                    let end = min(p + 3 + secLen - 4, off + 188)
                    var q = p + 8
                    while q + 4 <= end {
                        let prog = (Int(data[q]) << 8) | Int(data[q + 1])
                        let mapPid = ((Int(data[q + 2]) & 0x1f) << 8) | Int(data[q + 3])
                        if prog != 0 { pmtPid = mapPid }
                        q += 4
                    }
                } else if let target = pmtPid, pid == target && p + 12 <= off + 188 {
                    let secLen = ((Int(data[p + 1]) & 0x0f) << 8) | Int(data[p + 2])
                    let end = min(p + 3 + secLen - 4, off + 188)
                    let progInfoLen = ((Int(data[p + 10]) & 0x0f) << 8) | Int(data[p + 11])
                    var q = p + 12 + progInfoLen
                    while q + 5 <= end {
                        let st = data[q]
                        // 0x03/0x04 MPEG Audio、0x0f AAC ADTS、0x11 LATM AAC 可由 AVPlayer 播放
                        let supportedAudio: Set<UInt8> = [0x03, 0x04, 0x0f, 0x11]
                        let videoTypes: Set<UInt8> = [0x01, 0x02, 0x10, 0x1b, 0x24, 0x42, 0xea]
                        if !videoTypes.contains(st) && !supportedAudio.contains(st) && (st == 0x81 || st == 0x87 || st == 0x8a || st == 0x82 || st == 0x85 || st == 0x86) {
                            return true
                        }
                        let esLen = ((Int(data[q + 3]) & 0x0f) << 8) | Int(data[q + 4])
                        q += 5 + esLen
                    }
                    return false
                }
            }
            off += 188
        }
        return false
    }

    static func assetOptions(for url: URL) -> [String: Any] {
        let host = url.host?.lowercased() ?? ""
        var headerFields: [String: String] = ["User-Agent": AnimeAPI.ua]
        // 小红书 CDN（xhscdn）带其它 Referer 会返回 403，必须不带或带小红书自己的
        if host.contains("xhscdn") || host.contains("xiaohongshu") {
            headerFields["Referer"] = "https://www.xiaohongshu.com/"
        }
        if host.contains("kuwo") {
            headerFields["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            headerFields["Referer"] = "https://www.kuwo.cn/"
        }
        var options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": headerFields]
        let ext = url.pathExtension.lowercased()
        // 伪装成图片扩展名的 MP4（image/png 等），或小红书 CDN 的无扩展名 MP4：强制按 video/mp4 解析
        if ["png", "jpg", "jpeg", "webp", "gif", "bmp"].contains(ext) || host.contains("xhscdn") {
            options["AVURLAssetOutOfBandMIMETypeKey"] = "video/mp4"
        }
        return options
    }

    private func makeVLCRequest(urlString: String, episodeName: String, headers: [String: String]) -> VLCPlaybackRequest {
        VLCPlaybackRequest(url: urlString,
                           title: request.animeName + (episodeName.isEmpty ? "" : " · " + episodeName),
                           headers: headers,
                           episodes: request.isLive ? [] : request.source.episodes,
                           currentIndex: request.isLive ? 0 : currentIndex,
                           isLive: request.isLive)
    }

    private func load(index: Int, resume: Double) {
        guard request.source.episodes.indices.contains(index) else { return }
        loadToken += 1
        let token = loadToken
        isPlaying = false
        isLoading = true
        errorText = nil
        currentTime = 0
        duration = 0
        if vlcRequest != nil { vlcRequest = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)

        let episode = request.source.episodes[index]
        let vid = request.animeId
        let play = request.source.play
        let quality = request.source.quality

        Task {
            do {
                let urlString: String
                if request.isLive, request.liveChannels.indices.contains(liveIndex) {
                    urlString = request.liveChannels[liveIndex].url
                } else if !request.source.drpyExt.isEmpty {
                    let epId = request.source.directURLs.indices.contains(index)
                        ? request.source.directURLs[index]
                        : (request.source.episodes.indices.contains(index) ? request.source.episodes[index] : episode)
                    urlString = try await DrpyEngine.shared.playURL(ext: request.source.drpyExt,
                                                                    flag: request.source.play,
                                                                    id: epId)
                } else if request.source.directURLs.indices.contains(index),
                          request.source.directURLs[index].hasPrefix("sinzar://") {
                    let raw = String(request.source.directURLs[index].dropFirst("sinzar://".count))
                    let parts = raw.split(separator: "/").map(String.init)
                    let movieID = parts.first ?? vid
                    let setIndex = parts.count > 1 ? (Int(parts[1]) ?? index + 1) : index + 1
                    urlString = try await BuiltinSinzar.resolvePlayURL(movieID: movieID, setIndex: setIndex)
                } else if request.source.directURLs.indices.contains(index),
                          request.source.directURLs[index].hasPrefix("koznak://") {
                    let raw = request.source.directURLs[index]
                    let rest = String(raw.dropFirst("koznak://".count))
                    let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
                    let videoID = parts.first ?? vid
                    let epIndex = parts.count > 1 ? (Int(parts[1]) ?? index) : index
                    urlString = try await BuiltinKoznak.resolvePlayURL(videoID: videoID, index: epIndex)
                } else if request.source.directURLs.indices.contains(index) {
                    let raw = request.source.directURLs[index]
                    if raw.hasPrefix("kuwo:") {
                        urlString = try await BuiltinHanxiaoquan.playURL(songId: String(raw.dropFirst(5)))
                    } else {
                        urlString = raw
                    }
                } else {
                    urlString = try await AnimeAPI.resolvePlayURL(vid: vid, play: play, episode: episode, quality: quality)
                }
                guard let url = URL(string: urlString) else {
                    throw AnimeError.message("播放地址无效")
                }
                self.resolvedURL = urlString

                // AVPlayer 不支持的封装格式交给内置 VLCKit 播放器（硬解/软解自动切换）
                let vlcExts: Set<String> = ["mkv", "avi", "flv", "rmvb", "rm", "wmv", "mov", "ts", "webm", "mpg", "mpeg", "3gp", "m4v", "ogv"]
                let ext = url.pathExtension.lowercased()
                let lowerURL = urlString.lowercased()
                let useVLC = vlcExts.contains(ext) || vlcExts.contains { lowerURL.contains(".\($0)?") || lowerURL.contains(".\($0)#") }
                if useVLC {
                    let opts = AnimePlayerViewModel.assetOptions(for: url)
                    let hdr = opts["AVURLAssetHTTPHeaderFieldsKey"] as? [String: String] ?? [:]
                    await MainActor.run {
                        self.vlcRequest = self.makeVLCRequest(urlString: urlString,
                                                              episodeName: episode,
                                                              headers: hdr)
                        self.isLoading = false
                    }
                    return
                }
                var options = AnimePlayerViewModel.assetOptions(for: url)
                // 本地文件（沙盒外）/file:// 不接受 HTTP header 选项，否则 AVPlayer 会直接报错
                if url.isFileURL { options.removeAll() }
                var playURL = url
                var localRemux: RemuxHLSServer?
                var localMP4Remux: MP4RemuxHLSServer?
                var localProxy: MediaProxyServer?

                let lower = urlString.lowercased()
                let host = url.host?.lowercased() ?? ""
                let pathExt = url.pathExtension.lowercased()

                // iOS 的 AVPlayer 不支持 HLS(MPEG-TS 封装) 里的 HEVC(H265)：改由本地转封装服务
                // 把 TS 分片实时转成 fMP4 HLS（HEVC + AAC）再交给 AVPlayer 播放
                let isHLS = lower.contains(".m3u8") || request.isLive
                if isHLS {
                    if let probe = await AnimePlayerViewModel.probeHLS(url) {
                        playURL = probe.mediaURL
                        if probe.needsVLC {
                            // HEVC-in-TS / AC3 / EAC3 / DTS 等 AVPlayer 不支持或无声的流交给内置 VLCKit
                            let hdrOpts = AnimePlayerViewModel.assetOptions(for: probe.mediaURL)
                            let hdr = hdrOpts["AVURLAssetHTTPHeaderFieldsKey"] as? [String: String] ?? [:]
                            await MainActor.run {
                                self.vlcRequest = self.makeVLCRequest(urlString: probe.mediaURL.absoluteString,
                                                                      episodeName: episode,
                                                                      headers: hdr)
                                self.isLoading = false
                            }
                            return
                        }
                        options = AnimePlayerViewModel.assetOptions(for: probe.mediaURL)
                    }
                }
                // 直链 MP4 直接交给 AVPlayer（保留 xhscdn 的 Referer / OutOfBandMIMEType 处理），
                // 不再对非 HLS 视频做额外探测或本地转封装，避免影响内置源正常播放。
                _ = host
                _ = pathExt

                await MainActor.run {
                    guard token == self.loadToken else {
                        localRemux?.stop()
                        localMP4Remux?.stop()
                        localProxy?.stop()
                        return
                    }
                    self.remuxServer?.stop()
                    self.remuxServer = localRemux
                    self.mp4RemuxServer?.stop()
                    self.mp4RemuxServer = localMP4Remux
                    self.mediaProxy?.stop()
                    self.mediaProxy = localProxy
                    let asset = AVURLAsset(url: playURL, options: options)
                    let item = AVPlayerItem(asset: asset)
                    item.preferredForwardBufferDuration = 12
                    // 变速不变调
                    item.audioTimePitchAlgorithm = .spectral
                    self.observe(item: item)
                    self.player.replaceCurrentItem(with: item)
                    self.isLoading = false
                    // 新分集起播：如果此刻手指还按着，直接以加速倍率起播
                    self.player.playImmediately(atRate: Float(self.isBoosting ? self.boostRate : self.speed))
                    self.isPlaying = true
                    if resume > 1.5 {
                        self.player.seek(to: CMTime(seconds: resume, preferredTimescale: 600)) { _ in
                            self.currentTime = resume
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    guard token == self.loadToken else { return }
                    self.isLoading = false
                    self.errorText = error.localizedDescription
                }
            }
        }
    }

    private func observe(item: AVPlayerItem) {
        statusObserver?.invalidate()
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if item.status == .readyToPlay {
                    // 进入播放器后马上长按的情况：就绪后再把加速/速率补上
                    if self.isBoosting {
                        self.applyBoost()
                    } else {
                        self.applyRateIfPossible(Float(self.speed))
                    }
                }
                if item.status == .failed {
                    self.isLoading = false
                    // AVPlayer 加载失败时自动回退到内置 VLCKit，尽量兼容更多格式/编码
                    if self.vlcRequest == nil, let u = URL(string: self.resolvedURL), !self.resolvedURL.isEmpty {
                        let opts = AnimePlayerViewModel.assetOptions(for: u)
                        let hdr = opts["AVURLAssetHTTPHeaderFieldsKey"] as? [String: String] ?? [:]
                        let epName = self.request.source.episodes.indices.contains(self.currentIndex) ? self.request.source.episodes[self.currentIndex] : ""
                        self.vlcRequest = self.makeVLCRequest(urlString: self.resolvedURL,
                                                              episodeName: epName,
                                                              headers: hdr)
                        self.errorText = nil
                    } else {
                        self.errorText = item.error?.localizedDescription ?? "视频加载失败"
                    }
                }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                             object: item,
                                                             queue: .main) { [weak self] _ in
            self?.nextEpisode(auto: true)
        }
    }

    private func hideTick() {
        guard isPlaying, controlsVisible else { return }
        if Date().timeIntervalSince(lastInteraction) > 3.5 {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
    }
}

// MARK: - 视频画面 UIView

final class AnimePlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct AnimePlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect

    func makeUIView(context: Context) -> AnimePlayerUIView {
        let view = AnimePlayerUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        return view
    }

    func updateUIView(_ uiView: AnimePlayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if uiView.playerLayer.videoGravity != gravity {
            uiView.playerLayer.videoGravity = gravity
        }
    }
}

// MARK: - 播放页面

struct AnimePlayerView: View {
    let request: PlayRequest
    var onClose: (() -> Void)?

    @EnvironmentObject private var library: AnimeLibrary
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm: AnimePlayerViewModel

    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var landscape = false
    @State private var locked = false
    @State private var showUnlockHint = false
    @State private var showEpisodes = false
    @State private var aspectMode = 0

    // 手势：左半屏上下=亮度，右半屏上下=音量，左右=进度
    private enum DragKind { case none, seek, brightness, volume }
    @State private var dragKind: DragKind = .none
    @State private var dragStartTime: Double = 0
    @State private var dragPreviewTime: Double = 0
    @State private var dragStartValue: Double = 0
    @State private var hudKind: DragKind = .none
    @State private var hudValue: Double = 0
    @State private var hudSeekTime: Double = 0
    @State private var hudVisible = false
    @State private var dragIgnored = false
    @State private var showLiveChannels = false
    @State private var showShareSheet = false
    @State private var centerToast: String?
    // 长按加速
    @State private var speedBoostActive = false
    @State private var boostWorkItem: DispatchWorkItem?
    // 底部控制条实测高度（手势热区按它让位）
    @State private var bottomBarHeight: CGFloat = 120
    // 弹幕
    @ObservedObject private var dmPrefs = DanmakuPrefs.shared
    @State private var danmaku: [DanmakuComment] = []
    @State private var danmakuSource: String?
    @State private var showDanmakuSettings = false

    init(request: PlayRequest, onClose: (() -> Void)? = nil) {
        self.request = request
        self.onClose = onClose
        _vm = StateObject(wrappedValue: AnimePlayerViewModel(request: request))
    }

    private func closePlayer() {
        vm.stop()
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                playerBody(size: geo.size)
            }
            if let vreq = vm.vlcRequest {
                VLCPlayerScreen(request: vreq, onProgress: { t, d in
                    vm.currentTime = t
                    if d > 0 { vm.duration = d }
                }, onClose: {
                    vm.vlcRequest = nil
                    closePlayer()
                }, onSelectEpisode: { idx in
                    vm.playEpisode(at: idx)
                })
                .id(vreq.id)
                .transition(.opacity)
                .zIndex(30)

                // VLC 内核播放时画面盖在上面，弹幕层要单独叠到它之上，时间轴取 vm.currentTime
                if dmPrefs.enabled && !request.isLive {
                    GeometryReader { g in
                        DanmakuLayer(player: vm.player,
                                     comments: danmaku,
                                     isPlaying: vm.isPlaying,
                                     aspectMode: 0,
                                     containerSize: g.size,
                                     externalTime: { vm.currentTime })
                    }
                    .allowsHitTesting(false)
                    .zIndex(40)
                }
            }
        }
        .sheet(isPresented: $showShareSheet) {
            ActivityView(items: shareItems)
        }
        .sheet(isPresented: $showDanmakuSettings) {
            DanmakuSettingsSheet(comments: danmaku, source: danmakuSource)
        }
        .task(id: vm.currentIndex) {
            await reloadDanmaku()
        }
        .onChange(of: dmPrefs.enabled) { on in
            if on {
                Task { await reloadDanmaku() }
            } else {
                danmaku = []
                danmakuSource = nil
            }
        }
    }

    private var shareItems: [Any] {
        let raw = vm.resolvedURL
        if let url = URL(string: raw), !raw.isEmpty { return [url, request.animeName] }
        return [request.animeName]
    }

    private func openExternalPlayer(_ target: String) {
        let raw = vm.resolvedURL
        guard !raw.isEmpty, let enc = raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return }
        let scheme: String
        switch target {
        case "vlc":
            scheme = "vlc-x-callback://x-callback-url/stream?url=\(enc)"
        case "infuse":
            scheme = "infuse://x-callback-url/play?url=\(enc)"
        case "nplayer":
            scheme = "nplayer-http://x-callback-url/open-url?url=\(enc)"
        default:
            showShareSheet = true
            return
        }
        if let url = URL(string: scheme) {
            UIApplication.shared.open(url)
        }
    }

    /// 结束长按加速（松手、被拖拽打断、锁定都会走到这里）
    private func endSpeedBoost() {
        guard speedBoostActive else { return }
        speedBoostActive = false
        vm.endBoost()
        showCenterToast("已恢复常速")
    }

    private func showCenterToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.15)) { centerToast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if centerToast == text {
                withAnimation(.easeIn(duration: 0.2)) { centerToast = nil }
            }
        }
    }

    @ViewBuilder
    private func playerBody(size: CGSize) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            playerSurface(size: size)

            // 弹幕层：叠在画面上、手势层以下，不吃触摸
            if dmPrefs.enabled && !request.isLive {
                DanmakuLayer(player: vm.player,
                             comments: danmaku,
                             isPlaying: vm.isPlaying,
                             aspectMode: aspectMode,
                             containerSize: size)
            }

            // 手势：单击=唤出/收起选集面板，双击=暂停/继续，三击左右半屏=±15秒，长按=3倍速；滑动调亮度/音量/进度
            // 面板展开时底部控制条区域不接收这些手势，避免「下一集」等按钮被点击热区吞掉
            Color.clear
                        .contentShape(PlayerGestureArea(bottomInset: (vm.controlsVisible && !locked) ? max(bottomBarHeight + 64, 64) : 0))
                .ignoresSafeArea()
                .onTapGesture(count: 3, coordinateSpace: .local) { location in
                    guard !locked else {
                        withAnimation(.easeOut(duration: 0.18)) { showUnlockHint.toggle() }
                        return
                    }
                    let forward = location.x >= size.width / 2
                    vm.seek(to: vm.currentTime + (forward ? 15 : -15))
                    showCenterToast(forward ? "快进 15 秒" : "快退 15 秒")
                }
                .onTapGesture(count: 2, coordinateSpace: .local) { _ in
                    guard !locked else {
                        withAnimation(.easeOut(duration: 0.18)) { showUnlockHint.toggle() }
                        return
                    }
                    let willPlay = !vm.isPlaying
                    vm.togglePlay()
                    showCenterToast(willPlay ? "开始播放" : "已暂停")
                }
                .onTapGesture(count: 1, coordinateSpace: .local) { _ in
                    guard !locked else {
                        withAnimation(.easeOut(duration: 0.18)) { showUnlockHint.toggle() }
                        return
                    }
                    vm.toggleControls()
                }
                .onLongPressGesture(minimumDuration: 0.35, maximumDistance: 40, pressing: { pressing in
                    guard !locked else { return }
                    if pressing {
                        boostWorkItem?.cancel()
                        let task = DispatchWorkItem {
                            guard !speedBoostActive else { return }
                            // 真正进入加速状态才提示，避免「显示加速中但其实没生效」
                            guard vm.beginBoost() else { return }
                            speedBoostActive = true
                            showCenterToast("加速中")
                        }
                        boostWorkItem = task
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: task)
                    } else {
                        boostWorkItem?.cancel()
                        boostWorkItem = nil
                        endSpeedBoost()
                    }
                }, perform: {})
                .simultaneousGesture(
                    DragGesture(minimumDistance: 14, coordinateSpace: .local)
                        .onChanged { value in
                            guard !locked else { return }
                            handleDragChanged(value, size: size)
                        }
                        .onEnded { _ in
                            guard !locked else { return }
                            handleDragEnded()
                        }
                )

            if vm.isLoading {
                VStack(spacing: 10) {
                    ProgressView().tint(.white).scaleEffect(1.3)
                    Text(L("正在解析播放地址…"))
                        .font(AnimeFont.s(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(20)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            if let errorText = vm.errorText {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(AnimeFont.s(size: 32))
                        .foregroundStyle(AnimeColor.orange)
                    Text(errorText)
                        .font(AnimeFont.s(size: 13))
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                    Button {
                        vm.retry()
                    } label: {
                        Text(L("重试"))
                            .font(AnimeFont.s(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 26)
                            .padding(.vertical, 9)
                            .background(AnimeColor.blue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(22)
                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.horizontal, 44)
            }

            if hudVisible {
                gestureHUD
                    .transition(.opacity)
            }

            controlsOverlay
                .opacity((vm.controlsVisible && !locked) ? 1 : 0)
                .animation(.easeInOut(duration: 0.2), value: vm.controlsVisible)
                .allowsHitTesting(!locked && vm.controlsVisible)
        }
        .overlay(alignment: .top) {
            if let centerToast {
                Text(centerToast)
                    .font(AnimeFont.s(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.68), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                    }
                    .padding(.top, 18)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .trailing) {
            lockEdgeControl
                .padding(.trailing, 14)
        }
        .animation(.easeOut(duration: 0.15), value: hudVisible)
        .statusBarHidden(true)
        .onPreferenceChange(PlayerBottomBarHeightKey.self) { h in
            if h > 0, abs(h - bottomBarHeight) > 0.5 { bottomBarHeight = h }
        }
        .onAppear {
            // 进入播放器默认横屏（立即切换）
            landscape = true
            AnimeAppDelegate.orientationLock = .landscapeRight
            AnimeOrientation.force(.landscapeRight)
            AnimeSystemVolume.shared.attach()
            if request.saveHistory {
                vm.onSaveProgress = { position, duration, index, completed in
                    library.upsertHistory(WatchRecord(animeId: request.animeId,
                                                  name: request.animeName,
                                                  pic: request.pic,
                                                  sourceName: request.source.name,
                                                  play: request.source.play,
                                                  quality: request.source.quality,
                                                      episode: index,
                                                      position: completed ? max(duration, position) : position,
                                                      duration: duration,
                                                      updatedAt: Date().timeIntervalSince1970,
                                                      siteSubID: request.siteSubID.isEmpty ? nil : request.siteSubID,
                                                      siteKey: request.siteKey.isEmpty ? nil : request.siteKey,
                                                      siteName: request.siteName.isEmpty ? nil : request.siteName))
                }
            }
            vm.start()
        }
        .onDisappear {
            vm.stop()
            // 退出播放器恢复竖屏
            landscape = false
            AnimeOrientation.force(.portrait)
        }
        .sheet(isPresented: $showEpisodes) {
            episodeSheet
        }
        .sheet(isPresented: $showLiveChannels) {
            liveChannelSheet
        }
    }

    // MARK: 控制层

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    closePlayer()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(AnimeFont.s(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 4, x: 0, y: 1)
                        .frame(width: 46, height: 46)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 2) {
                    Text(request.isLive ? vm.episodeTitle : request.animeName)
                        .font(AnimeFont.s(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 4, x: 0, y: 1)
                        .lineLimit(1)
                    Text(request.isLive ? "直播 · " + request.source.name : (request.source.quality.isEmpty ? vm.episodeTitle : vm.episodeTitle + " · " + request.source.quality))
                        .font(AnimeFont.s(size: 12))
                        .foregroundStyle(.white.opacity(0.8))
                        .shadow(color: .black.opacity(0.6), radius: 4, x: 0, y: 1)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            Spacer()

            // 中央暂停/播放按钮隐藏，仅保留进度条下方的播放控制按钮
            Spacer()

            if request.isLive {
                liveBottomButtons
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
            } else {
                VStack(spacing: 12) {
                    progressSection
                    bottomButtons
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 18)
                .background(
                    GeometryReader { g in
                        // 透明但可点击：控制条整条拦下触摸，避免点到按钮旁边时“漏”到底下的手势层
                        Color.white.opacity(0.001)
                            .preference(key: PlayerBottomBarHeightKey.self, value: g.size.height)
                    }
                )
                .contentShape(Rectangle())
            }
        }
    }

    private var liveChannelSheet: some View {
        ZStack {
            AnimeBackground()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("选择频道")
                            .font(AnimeFont.s(size: 18, weight: .bold))
                            .foregroundStyle(Color.primary)
                        Text("共 \(request.liveChannels.count) 个频道")
                            .font(AnimeFont.s(size: 12))
                            .foregroundStyle(Color.primary.opacity(0.5))
                    }
                    Spacer()
                    Button("关闭") { showLiveChannels = false }
                        .font(AnimeFont.s(size: 14, weight: .semibold))
                        .foregroundStyle(AnimeColor.blue)
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)

                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 6) {
                            ForEach(Array(request.liveChannels.enumerated()), id: \.offset) { index, ch in
                                let active = index == vm.liveIndex
                                Button {
                                    vm.switchLive(to: index)
                                    showLiveChannels = false
                                } label: {
                                    HStack(spacing: 10) {
                                        Text("\(index + 1)")
                                            .font(AnimeFont.s(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(active ? AnimeColor.blue : Color.primary.opacity(0.35))
                                            .frame(width: 26, alignment: .leading)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(ch.name)
                                                .font(AnimeFont.s(size: 14, weight: active ? .semibold : .medium))
                                                .foregroundStyle(active ? AnimeColor.blue : Color.primary.opacity(0.88))
                                                .lineLimit(1)
                                            if !ch.group.isEmpty {
                                                Text(ch.group)
                                                    .font(AnimeFont.s(size: 11))
                                                    .foregroundStyle(Color.primary.opacity(0.42))
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        if active {
                                            Image(systemName: "waveform")
                                                .font(AnimeFont.s(size: 13, weight: .bold))
                                                .foregroundStyle(AnimeColor.blue)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(active ? AnimeColor.blue.opacity(0.10) : Color.primary.opacity(0.045),
                                                in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(index)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                    }
                    .onAppear {
                        if vm.liveIndex > 0 {
                            DispatchQueue.main.async {
                                proxy.scrollTo(vm.liveIndex, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private var liveBottomButtons: some View {
        HStack(spacing: 10) {
            Button {
                showLiveChannels = true
                vm.bumpInteraction()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "list.bullet")
                        .font(AnimeFont.s(size: 13, weight: .semibold))
                    Text("选择频道")
                        .font(AnimeFont.s(size: 12, weight: .semibold))
                    Text("\(vm.liveIndex + 1)/\(max(request.liveChannels.count, 1))")
                        .font(AnimeFont.s(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(request.liveChannels.isEmpty)

            Spacer(minLength: 0)
            Menu {
                ForEach(0..<4, id: \.self) { idx in
                    Button {
                        aspectMode = idx
                        vm.bumpInteraction()
                    } label: {
                        if aspectMode == idx {
                            Label(aspectLabel(idx), systemImage: "checkmark")
                        } else {
                            Text(aspectLabel(idx))
                        }
                    }
                }
            } label: {
                Text(aspectLabel(aspectMode))
                    .font(AnimeFont.s(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }

            AnimeAirPlayButton()
                .frame(width: 36, height: 32)
                .background(.white.opacity(0.16), in: Capsule())

            Button {
                landscape.toggle()
                AnimeOrientation.force(landscape ? .landscapeRight : .portrait)
                vm.bumpInteraction()
            } label: {
                Image(systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(AnimeFont.s(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var progressSection: some View {
        VStack(spacing: 4) {
            AnimeSeekBar(value: scrubbing ? scrubValue : vm.currentTime,
                         total: max(vm.duration, 0.01)) { editing in
                if editing {
                    scrubbing = true
                    scrubValue = vm.currentTime
                } else {
                    vm.seek(to: scrubValue)
                    scrubbing = false
                    vm.bumpInteraction()
                }
            } onChanged: { newValue in
                scrubValue = newValue
                vm.bumpInteraction()
            }
            HStack {
                Text(timeText(scrubbing ? scrubValue : vm.currentTime))
                Spacer()
                Text(timeText(vm.duration))
            }
            .font(AnimeFont.s(size: 11.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.72))
        }
    }

    private var bottomButtons: some View {
        HStack(spacing: 6) {
            Button {
                vm.previousEpisode()
                vm.bumpInteraction()
                showCenterToast(vm.episodeTitle)
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(AnimeFont.s(size: 19, weight: .semibold))
                    .foregroundStyle(vm.hasPrevious ? .white : .white.opacity(0.3))
                    .shadow(color: .black.opacity(0.55), radius: 4, x: 0, y: 1)
                    .frame(width: 52, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!vm.hasPrevious)

            Button {
                vm.togglePlay()
                vm.bumpInteraction()
            } label: {
                Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                    .font(AnimeFont.s(size: 21, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.55), radius: 4, x: 0, y: 1)
                    .frame(width: 42, height: 40)
            }
            .buttonStyle(.plain)

            Button {
                vm.nextEpisode()
                vm.bumpInteraction()
                showCenterToast(vm.episodeTitle)
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(AnimeFont.s(size: 19, weight: .semibold))
                    .foregroundStyle(vm.hasNext ? .white : .white.opacity(0.3))
                    .shadow(color: .black.opacity(0.55), radius: 4, x: 0, y: 1)
                    .frame(width: 52, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!vm.hasNext)

            Spacer(minLength: 0)

            Menu {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                    Button {
                        vm.setSpeed(value)
                        vm.bumpInteraction()
                    } label: {
                        if abs(vm.speed - value) < 0.01 {
                            Label(speedText(value), systemImage: "checkmark")
                        } else {
                            Text(speedText(value))
                        }
                    }
                }
            } label: {
                Text(speedText(vm.speed))
                    .font(AnimeFont.s(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }

            Menu {
                ForEach(0..<4, id: \.self) { idx in
                    Button {
                        aspectMode = idx
                        vm.bumpInteraction()
                    } label: {
                        if aspectMode == idx {
                            Label(aspectLabel(idx), systemImage: "checkmark")
                        } else {
                            Text(aspectLabel(idx))
                        }
                    }
                }
            } label: {
                Text(aspectLabel(aspectMode))
                    .font(AnimeFont.s(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }

            Menu {
                Button {} label: {
                    Label("系统播放器（硬件解码）", systemImage: "checkmark")
                }
                .disabled(true)

                Divider()

                Button {
                    showShareSheet = true
                    vm.bumpInteraction()
                } label: {
                    Label("分享 / 用其他 App 打开", systemImage: "square.and.arrow.up")
                }

                Button {
                    openExternalPlayer("vlc")
                    vm.bumpInteraction()
                } label: {
                    Label("VLC 播放", systemImage: "play.rectangle")
                }

                Button {
                    openExternalPlayer("infuse")
                    vm.bumpInteraction()
                } label: {
                    Label("Infuse 播放", systemImage: "play.rectangle.fill")
                }

                Button {
                    openExternalPlayer("nplayer")
                    vm.bumpInteraction()
                } label: {
                    Label("nPlayer 播放", systemImage: "play.square")
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(AnimeFont.s(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }

            Button {
                showDanmakuSettings = true
                vm.bumpInteraction()
            } label: {
                Image(systemName: dmPrefs.enabled ? "text.bubble.fill" : "text.bubble")
                    .font(AnimeFont.s(size: 14, weight: .semibold))
                    .foregroundStyle(dmPrefs.enabled ? Color.white : Color.white.opacity(0.45))
                    .frame(width: 36, height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                showEpisodes = true
                vm.bumpInteraction()
            } label: {
                Image(systemName: "list.bullet")
                    .font(AnimeFont.s(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)

            AnimeAirPlayButton()
                .frame(width: 36, height: 32)
                .background(.white.opacity(0.16), in: Capsule())

            Button {
                landscape.toggle()
                AnimeOrientation.force(landscape ? .landscapeRight : .portrait)
                vm.bumpInteraction()
            } label: {
                Image(systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(AnimeFont.s(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 32)
                    .background(.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: 选集面板

    private var episodeSheet: some View {
        ZStack {
            AnimeBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("选集"))
                            .font(AnimeFont.s(size: 18, weight: .bold))
                            .foregroundStyle(Color.primary)
                        Text(request.source.name + " · " + "\(request.source.episodes.count)" + " 集")
                            .font(AnimeFont.s(size: 12))
                            .foregroundStyle(Color.primary.opacity(0.5))
                    }
                    Spacer()
                    Button(L("关闭")) { showEpisodes = false }
                        .font(AnimeFont.s(size: 14, weight: .semibold))
                        .foregroundStyle(AnimeColor.blue)
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)

                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 8)], spacing: 8) {
                        ForEach(Array(request.source.episodes.enumerated()), id: \.offset) { index, ep in
                            let active = index == vm.currentIndex
                            Button {
                                vm.playEpisode(at: index)
                                showEpisodes = false
                            } label: {
                                Text(ep)
                                    .font(AnimeFont.s(size: 12, weight: active ? .bold : .medium))
                                    .foregroundStyle(active ? .white : Color.primary.opacity(0.82))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(active ? AnimeColor.blue : Color.primary.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                }
            }
        }
    }

    // MARK: 比例 / 画面

    private func aspectLabel(_ mode: Int) -> String {
        switch mode {
        case 1: return "填充"
        case 2: return "16:9"
        case 3: return "4:3"
        default: return "适应"
        }
    }

    @ViewBuilder
    private func playerSurface(size: CGSize) -> some View {
        if aspectMode == 2 || aspectMode == 3 {
            let ratio: CGFloat = aspectMode == 2 ? 16.0 / 9.0 : 4.0 / 3.0
            let w = min(size.width, size.height * ratio)
            let h = w / ratio
            AnimePlayerSurface(player: vm.player, gravity: .resize)
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 2))
        } else {
            AnimePlayerSurface(player: vm.player, gravity: aspectMode == 1 ? .resizeAspectFill : .resizeAspect)
                .ignoresSafeArea()
        }
    }

    // MARK: 右侧中间锁屏按钮

    @ViewBuilder
    private var lockEdgeControl: some View {
        if locked {
            if showUnlockHint {
                Button {
                    locked = false
                    showUnlockHint = false
                    vm.bumpInteraction()
                } label: {
                    Image(systemName: "lock.fill")
                        .font(AnimeFont.s(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(.black.opacity(0.32), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        } else if vm.controlsVisible {
            Button {
                locked = true
                showUnlockHint = false
                vm.bumpInteraction()
            } label: {
                Image(systemName: "lock.open.fill")
                    .font(AnimeFont.s(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.30), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .transition(.opacity)
        }
    }

    // MARK: 弹幕加载

    /// 按「番名 + 集数」取本集弹幕：弹弹play 优先，取不到自动走哔哩哔哩；换集、开关弹幕时都会重跑
    private func reloadDanmaku() async {
        danmaku = []
        danmakuSource = nil
        guard !request.isLive, dmPrefs.enabled else {
            NSLog("[DM] skip live=%d enabled=%d", request.isLive ? 1 : 0, dmPrefs.enabled ? 1 : 0)
            return
        }
        let animeTitle = request.animeName
        let epNo = Self.episodeNumber(from: vm.episodeTitle, fallback: vm.currentIndex + 1)
        let result = await DanmakuService.shared.load(anime: animeTitle, episode: epNo)
        if Task.isCancelled { return }
        danmaku = result.comments
        danmakuSource = result.source?.rawValue
        NSLog("[DM] load anime=%@ ep=%d got=%d src=%@ vlc=%d",
              animeTitle, epNo, result.comments.count,
              result.source?.rawValue ?? "nil",
              vm.vlcRequest == nil ? 0 : 1)
        if result.comments.isEmpty { showCenterToast("本集暂无弹幕") }
    }

    /// 从「第3话」「03」「OVA」这类集标题里抠出集数，抠不到就用序号
    private static func episodeNumber(from title: String, fallback: Int) -> Int {
        var digits = ""
        for ch in title {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        if digits.isEmpty { return fallback }
        return Int(digits) ?? fallback
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func speedText(_ value: Double) -> String {
        if value == 1.0 { return "1x" }
        if value == 0.5 { return "0.5x" }
        if value == 0.75 { return "0.75x" }
        if value == 1.25 { return "1.25x" }
        if value == 1.5 { return "1.5x" }
        return "\(String(format: "%.1f", value))x"
    }
}

extension AnimePlayerView {
    private var gestureHUD: some View {
        VStack(spacing: 7) {
            Image(systemName: hudIcon)
                .font(AnimeFont.s(size: 22, weight: .semibold))
                .foregroundStyle(.white)
            if hudKind == .seek {
                Text("\(timeText(hudSeekTime)) / \(timeText(vm.duration))")
                    .font(AnimeFont.s(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
            } else {
                Text(hudKind == .brightness ? "亮度" : "音量")
                    .font(AnimeFont.s(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.25)).frame(width: 110, height: 4)
                    Capsule().fill(Color.white).frame(width: max(4, 110 * hudValue), height: 4)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }

    private var hudIcon: String {
        switch hudKind {
        case .seek: return "clock.arrow.circlepath"
        case .brightness: return "sun.max.fill"
        case .volume: return "speaker.wave.2.fill"
        default: return "circle"
        }
    }

    private func handleDragChanged(_ value: DragGesture.Value, size: CGSize) {
        if dragIgnored { return }
        // 亮度/音量/进度拖拽开始时立刻退出加速，避免 3 倍速和拖拽抢同一次触摸
        if speedBoostActive { endSpeedBoost() }
        if dragKind == .none {
            let dx = abs(value.translation.width)
            let dy = abs(value.translation.height)
            if dx > dy {
                // 直播不支持拖动进度
                if request.isLive { dragIgnored = true; return }
                dragKind = .seek
                dragStartTime = vm.currentTime
                dragPreviewTime = vm.currentTime
                hudSeekTime = vm.currentTime
                hudValue = vm.duration > 0 ? vm.currentTime / vm.duration : 0
            } else if value.startLocation.x < size.width / 2 {
                dragKind = .brightness
                dragStartValue = Double(UIScreen.main.brightness)
                hudValue = dragStartValue
            } else {
                dragKind = .volume
                AnimeSystemVolume.shared.attach()
                dragStartValue = Double(AnimeSystemVolume.shared.volume)
                hudValue = dragStartValue
            }
            hudKind = dragKind
            hudVisible = true
            vm.bumpInteraction()
        }

        switch dragKind {
        case .seek:
            let span = min(max(vm.duration * 0.3, 60), 300)
            let delta = Double(value.translation.width / max(size.width, 1)) * span
            dragPreviewTime = min(max(dragStartTime + delta, 0), max(vm.duration, 0))
            hudSeekTime = dragPreviewTime
            hudValue = vm.duration > 0 ? dragPreviewTime / vm.duration : 0
            vm.currentTime = dragPreviewTime
        case .brightness:
            let delta = Double(-value.translation.height / max(size.height, 1)) * 1.0
            let v = min(max(dragStartValue + delta, 0), 1)
            UIScreen.main.brightness = CGFloat(v)
            hudValue = v
            hudVisible = true
        case .volume:
            let delta = Double(-value.translation.height / max(size.height, 1)) * 1.0
            let v = min(max(dragStartValue + delta, 0), 1)
            AnimeSystemVolume.shared.set(Float(v))
            hudValue = v
            hudVisible = true
        case .none:
            break
        }
    }

    private func handleDragEnded() {
        if dragIgnored {
            dragIgnored = false
            return
        }
        if dragKind == .seek {
            vm.seek(to: dragPreviewTime)
        }
        dragKind = .none
        vm.bumpInteraction()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if self.dragKind == .none {
                withAnimation(.easeOut(duration: 0.2)) { hudVisible = false }
            }
        }
    }
}

// MARK: - 系统音量控制（隐藏 MPVolumeView）

final class AnimeSystemVolume {
    static let shared = AnimeSystemVolume()

    private let volumeView = MPVolumeView(frame: CGRect(x: -3000, y: -3000, width: 10, height: 10))

    private var slider: UISlider? {
        volumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    func attach() {
        guard volumeView.superview == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.volumeView.superview == nil else { return }
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
                window.addSubview(self.volumeView)
            }
        }
    }

    var volume: Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    func set(_ value: Float) {
        attach()
        slider?.setValue(min(max(value, 0), 1), animated: false)
    }
}

extension AnimePlayerView {
    /// 右上角 Greasy TV 水印（爱奇艺风格：绿色播放标识 + 白色粗体字，始终显示）
    private var playerWatermark: some View {
        Image("GreasyTVLogo")
            .resizable()
            .scaledToFit()
            .frame(height: 52)
            .opacity(0.98)
            .shadow(color: Color.black.opacity(0.55), radius: 4, x: 0, y: 1.5)
            .allowsHitTesting(false)
    }
}

/// AirPlay 投屏按钮（系统 AVRoutePickerView，点开选择 Apple TV / AirPlay 设备）
struct AnimeAirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        view.backgroundColor = .clear
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = .white
        uiView.activeTintColor = .white
    }
}

// MARK: - 可拖动进度条

struct AnimeSeekBar: View {
    let value: Double
    let total: Double
    let onEditingChanged: (Bool) -> Void
    let onChanged: (Double) -> Void

    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let ratio = min(1, max(0, value / max(total, 0.01)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: 4)
                Capsule()
                    .fill(AnimeColor.blue)
                    .frame(width: width * ratio, height: 4)
                Circle()
                    .fill(Color.white)
                    .frame(width: dragging ? 16 : 12, height: dragging ? 16 : 12)
                    .shadow(color: .black.opacity(0.35), radius: 4, x: 0, y: 2)
                    .offset(x: width * ratio - (dragging ? 8 : 6))
                    .animation(.easeOut(duration: 0.12), value: dragging)
            }
            .frame(height: 30)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let x = min(max(gesture.location.x, 0), width)
                        if !dragging {
                            dragging = true
                            onEditingChanged(true)
                        }
                        onChanged(Double(x / width) * total)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 44)
        .contentShape(Rectangle())
    }
}

/// 系统分享面板：用于把当前视频地址交给 VLC / Infuse / 文件等其他 App 打开
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
