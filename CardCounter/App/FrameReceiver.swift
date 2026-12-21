import Foundation
import UIKit
import Combine

/// 监听扩展的 Darwin 通知，读取 App Group 里的最新帧，跑识别，喂给 GameState。
///
/// v40 重写（"啥都不会读取了"）：
///  1. 单帧识别很重（几十万窗口 × 13 模板），而帧每 0.5s 来一张。
///     旧实现每次都往串行队列里塞任务，队列永远追不上实时画面 → 手牌锁不上、出牌记不到。
///     现在同一时刻只处理一帧，处理期间的触发只记一个"待办"，做完立刻补最新帧，绝不堆积。
///  2. 识别改成事件驱动：每帧只算手牌区/桌面区的降采样差分（约 1ms），
///     画面变了才跑模板匹配；静止时几乎不耗 CPU。
final class FrameReceiver: ObservableObject {
    let state: GameState
    /// 诊断：累计处理的帧数（0 = 录屏没启动或扩展没跑）
    @Published var framesReceived = 0
    /// 诊断：最近一帧识别到的手牌张数
    @Published var lastHandCount = 0
    /// 诊断：录屏扩展是否启动过
    @Published var extensionStarted = false
    /// 诊断：最近一帧的像素尺寸（如 "1001x563"）
    @Published var frameDims = ""
    /// 诊断：手牌模板匹配最高分（阈值 0.80）
    @Published var handBestScore: Float = 0
    /// 诊断：已加载模板个数
    @Published var tplCount = 0
    /// 诊断：历史最高分
    @Published var bestScoreEver: Float = 0
    /// 诊断：历史最高分那一帧的画面快照
    @Published var previewImage: UIImage?
    @Published var bestFrameDims = ""
    @Published var inRound = false
    @Published var handCountNow = 0

    private let recognizer = CardRecognizer()
    private var observerTokens: [Any] = []
    /// 观察者指针（CFNotificationCenter 按这个指针注销）
    private var observerPtr: UnsafeMutableRawPointer?
    /// 帧的旋转方式（v56）。
    ///
    /// 旧版是 Bool?（顺/逆 90°），只能表达"竖帧里的两种可能"。可是横屏帧也有两种：
    /// 设备翻到另一侧横屏时，缓冲尺寸还是 1334x750、内容却整体倒了 180°。
    /// 用户这次报的「崩了」就是这一种 —— 诊断行是
    /// `手0=0+0 出0 剩全整副 手分0.55`，手牌区落在了画面上半部分（顶部 K 线/对家牌背）。
    /// 离线把同一张截图转 180° 复跑，最大分正好 0.584、0 命中，和现场一模一样。
    enum FrameRot: Equatable {
        case r0      // 原样用（横屏、方向正确）
        case r90     // 顺时针 90°
        case r270    // 逆时针 90°
        case r180    // 倒 180°
    }
    private var rot: FrameRot?
    /// v52：上一次判定成功的方向。残局只剩一两张牌时手牌区白卡比例本来就低，
    /// 这时不该"待判 + 整帧跳过"，直接沿用上一次的方向。
    private var lastGoodRot: FrameRot?
    /// v51：连续多少帧"这个方向根本认不出手牌"（锁错方向/画面倒置时靠它重新探测）
    private var orientFailStreak = 0
    /// v51：这一帧的方向没判出来（两个方向的手牌区都没有白牌）→ 跳过识别
    private var orientationUndecided = false
    /// v56：上次探测方向时的帧号（另外每 60 帧无条件复核一次，手牌锁定后换手方向也能纠正）
    private var lastProbeFrame = -1000
    /// 诊断：方向标签（R0 原样 / R90 / R-90 / R180 / R? 未定）
    private var orientationTag: String {
        switch rot {
        case .r0?:   return "R0"
        case .r90?:  return "R90"
        case .r270?: return "R-90"
        case .r180?: return "R180"
        case nil:    return "R?"
        }
    }
    /// v52：手牌稳定性 —— 必须连续 3 次识别结果完全一致（或张数连续 4 帧不再增长）才算发牌结束
    private var handSig = ""
    private var handSigCount = 0
    /// 本局见过的最多张的那次手牌识别（发牌结束时用它锁定）
    private var handPeak: [String] = []
    private var handPeakCount = 0
    private var handFlatFrames = 0
    /// v58：手牌连续多少帧读不出来（读失败的帧不再清空 handCache，见 processLatestFrame）
    private var handMissFrames = 0
    /// 上一帧的锁定状态（用于识别"新一局开牌"）
    private var lastLocked = false
    /// v72：锁定之后过了多少帧。开局头 10 秒强制重读手牌 ——
    /// 发牌分两批，锁早了会少算两三张，而手牌区一旦静止就不再重读，
    /// 那样"补全"永远等不到后发的那两张（整局剩余跟着偏）。
    private var framesSinceLock = 0
    /// v75：结算页一帧即退局，不再做多帧确认（settleFrames 已删除）
    private let queue = DispatchQueue(label: "counter.recognize", qos: .userInitiated)

    /// 单帧在飞标志 + 待办标志（只在主线程读写）
    private var busy = false
    private var pending = false

    /// 识别缓存（只在识别队列读写）
    private var handCache: [String] = []
    private var playsCache: [Seat: [String]] = [.partner: [], .left: [], .selfPlayer: [], .right: []]
    /// 手牌是否已经稳定认出来（稳定后只在画面变化时重认）
    private var handStable = false
    private var frameIndex = 0
    /// 历史最高分（识别队列使用，主线程只读）
    private var bestScoreInternal: Float = 0

    init(state: GameState) {
        self.state = state
        setupObserver()
    }

    deinit {
        guard let ptr = observerPtr else { return }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveObserver(center, ptr, nil, nil)
    }

    private func setupObserver() {
        // C 回调不能捕获 self，用 opaque 指针传 self
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        observerPtr = ctx
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let token = CFNotificationCenterAddObserver(
            center, ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                receiver.onFrame()
            },
            Config.frameNotification as CFString, ctx,
            .deliverImmediately)
        observerTokens.append(token)
        // 扩展启动/结束心跳
        let token2 = CFNotificationCenterAddObserver(
            center, ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { receiver.extensionStarted = true }
            },
            Config.startedNotification as CFString, ctx,
            .deliverImmediately)
        observerTokens.append(token2)
        let token3 = CFNotificationCenterAddObserver(
            center, ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { receiver.extensionStarted = false }
            },
            Config.finishedNotification as CFString, ctx,
            .deliverImmediately)
        observerTokens.append(token3)
    }

    /// 方向自适应：横屏内容可能被旋转 90° 装进竖屏 buffer，也可能整帧倒了 180°。
    ///
    /// v51 重写、v56 再改。历史教训：
    ///  · 0.55 这种脏分数两个方向都能拿到（桌面纹理、结算界面），于是可能锁错；
    ///  · 锁错之后永久反着认 —— 手牌 0 张、出牌 0 张、剩全是整副，
    ///    正是诊断行 `手0 分0.55 出0` 的样子；
    ///  · v51 的自愈要"手牌区确实有白卡"才触发，可方向错的时候手牌区恰恰看不见白卡，
    ///    于是永远自愈不了，直接卡死一局 —— 用户这次「崩了」就是卡在这里。
    ///
    /// v56 的做法：
    ///  · 候选方向按帧的宽高来定：竖帧 [90°, -90°]，横帧 [0°, 180°]；
    ///  · 判定只用「手牌区白卡比例」，且要求赢家**明显**更白（≥18% 且是另一边 1.5 倍），
    ///    避免发牌前/结算界面的脏分数把方向锁错；
    ///  · 已锁定的方向不再是"永久"，两种情况会重新探测：
    ///    a) 连续 6 帧一张手牌都认不出来（orientFailStreak）；
    ///    b) 每 60 帧无条件复核一次（手牌锁定后用户换手持方向也能纠正）。
    private func autoOrient(_ image: UIImage) -> UIImage {
        orientationUndecided = false
        guard let cg = image.cgImage else { return image }
        let portrait = cg.height > cg.width
        let cands: [FrameRot] = portrait ? [.r90, .r270] : [.r0, .r180]

        // v58：方向一旦定下来就**极难**改。v56 每 60 帧无条件复核一次，
        // 可残局只剩 5 张牌时手牌区白占比只有 0.20 上下，两个方向都能过 0.18 的门槛，
        // 于是复核就把方向切反了 —— 用户那帧诊断是 R90/手0（上一帧还是 R-90/手27），
        // 手牌读不到 → 出牌门控关闭 → 右边那手 666 整手丢掉。
        // 现在只有"连续 6 帧一张手牌都认不出"才复核，且要求候选方向明显更白
        //（绝对 ≥0.30 且是另一个的 1.8 倍）—— 26 张时 0.57 vs 0.07，5 张时两边都到不了 0.30，
        // 正好只在真的换了持机方向时才切。
        if let r = rot, cands.contains(r) {
            let stalled = orientFailStreak >= 6 && frameIndex - lastProbeFrame >= 6
            let periodic = frameIndex - lastProbeFrame >= 300
            if !stalled && !periodic { return UIImage(cgImage: rotate(cg, to: r)) }
        }

        // 探测：手牌区的白卡比例
        lastProbeFrame = frameIndex
        var best: FrameRot = cands[0]
        var bestV: Float = -1
        var worstV: Float = 9
        for c in cands {
            let v = recognizer.handWhiteRatio(rotate(cg, to: c))
            if v > bestV { bestV = v; best = c }
            worstV = min(worstV, v)
        }
        if bestV >= 0.30 && bestV >= worstV * 1.8 {
            if rot != best {
                rot = best
                recognizer.invalidateOrientation()   // 方向变了，翻转/尺度缓存作废
            }
            lastGoodRot = best
            return UIImage(cgImage: rotate(cg, to: best))
        }
        // 两边都看不到手牌（发牌前 / 结算 / 残局剩一两张）：沿用上一次判定，不整帧跳过
        if let r = rot, cands.contains(r) {
            return UIImage(cgImage: rotate(cg, to: r))
        }
        if let r = lastGoodRot, cands.contains(r) {
            rot = r
            return UIImage(cgImage: rotate(cg, to: r))
        }
        // 从来没判定成功过（刚装好/刚重启）：这一帧先跳过识别，免得脏结果进状态
        orientationUndecided = true
        return UIImage(cgImage: rotate(cg, to: cands[0]))
    }

    /// v56：按判定结果旋转像素
    private func rotate(_ cg: CGImage, to r: FrameRot) -> CGImage {
        switch r {
        case .r0:   return cg
        case .r90:  return rotatedCG(cg, clockwise: true)
        case .r270: return rotatedCG(cg, clockwise: false)
        case .r180: return rotated180(cg)
        }
    }

    /// 倒 180°（宽高不变）
    private func rotated180(_ cg: CGImage) -> CGImage {
        let w = cg.width, h = cg.height
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.translateBy(x: CGFloat(w), y: CGFloat(h))
        ctx.rotate(by: .pi)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage() ?? cg
    }

    /// 真正旋转像素（宽高互换）
    private func rotatedCG(_ cg: CGImage, clockwise: Bool) -> CGImage {
        let w = cg.height, h = cg.width
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        ctx.rotate(by: clockwise ? -.pi / 2 : .pi / 2)
        ctx.draw(cg, in: CGRect(x: -CGFloat(cg.width) / 2, y: -CGFloat(cg.height) / 2,
                                width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return ctx.makeImage() ?? cg
    }

    /// 帧通知可能来自任意线程：统一回主线程做「单帧在飞」调度
    private func onFrame() {
        DispatchQueue.main.async { [weak self] in
            self?.schedule()
        }
    }

    private func schedule() {
        guard !busy else {
            pending = true        // 只记一个待办，不排队
            return
        }
        busy = true
        queue.async { [weak self] in
            guard let self = self else { return }
            autoreleasepool { self.processLatestFrame() }
            DispatchQueue.main.async {
                self.busy = false
                if self.pending {
                    self.pending = false
                    self.schedule()
                }
            }
        }
    }

    /// 只读最新一帧：中间积压的帧直接跳过（上一帧过期就没意义，还会让结果滞后几秒）
    private func processLatestFrame() {
        guard let url = Config.latestFrameURL, let raw = UIImage(contentsOfFile: url.path) else { return }
        // v49 诊断：帧的"年龄"。录屏扩展停写、或主 App 读到的其实是上一次残留的文件时，
        // 悬浮窗上这个数会一直涨 —— 一眼就能分清"帧是新的但内容不对"和"帧根本不更新"。
        var ageStr = "?"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let md = attrs[.modificationDate] as? Date {
            ageStr = String(format: "%.1f", max(0, Date().timeIntervalSince(md)))
        }
        // v49 诊断：录屏原始帧尺寸（自动旋转前）。竖帧/旋转方向判断出错时会和后面那个不一样。
        let rawDims = "\(raw.cgImage?.width ?? 0)x\(raw.cgImage?.height ?? 0)"

        // v75：结算页判定挪到**所有门控之前**，而且直接判未旋转的原始帧。
        // 结算页没有手牌、玩家可能还开着聊天窗、方向判定也可能停在"待判"——
        // 这三个门（竖帧待判 / 被聊天窗遮挡 / 手牌空）都会把这一帧整帧丢掉，
        // 退局于是永远等不到。色带判据只看颜色在横向上占多宽，跟方向、遮挡都无关。
        if let rcg = raw.cgImage, recognizer.settleScreen(rcg) {
            frameIndex += 1
            let idx = frameIndex
            let rows = recognizer.lastSettleRows
            let tag = orientationTag
            // 上一局的一切都在这里断干净，下一局开牌从零开始
            handCache = []
            handSig = ""
            handSigCount = 0
            handPeak = []
            handPeakCount = 0
            handFlatFrames = 0
            handMissFrames = 0
            handStable = false
            lastLocked = false
            framesSinceLock = 0
            playsCache = [.partner: [], .left: [], .selfPlayer: [], .right: []]
            DispatchQueue.main.async {
                self.framesReceived = idx
                self.frameDims = rawDims
                self.state.overlayBlocked = false
                self.state.dbg = "v75 \(tag) F\(idx) \(rawDims) 结算页 \(rows)行 → 新一局"
                self.state.endRound()
            }
            return
        }

        var image = autoOrient(raw)
        frameIndex += 1
        let dims = "\(image.cgImage?.width ?? 0)x\(image.cgImage?.height ?? 0)"

        // v51：竖帧但两个方向都看不到手牌 —— 这一帧不识别（脏结果会污染手牌缓存和方向判定）
        if orientationUndecided {
            let idx = frameIndex
            let dbg = "v52 \(orientationTag) F\(idx) \(rawDims)>\(dims) \(ageStr)s 竖帧待判（看不到手牌）"
            DispatchQueue.main.async {
                self.framesReceived = idx
                self.frameDims = dims
                self.state.dbg = dbg
            }
            return
        }

        // v68：聊天窗把右家出牌区和手牌右半整个盖住 —— 这一帧里那一片画面不存在。
        // 硬着头皮跑识别，只会把聊天气泡和白色文字当成牌记进去（实拍：开着聊天打一局，
        // 面板整排变 0、三家凭空记了一堆）。这里整帧丢弃：不记出牌、不判手牌空、不退局，
        // 等聊天窗收起来自动接着记。被挡住这段时间别人出的牌会漏，这是画面没了的物理限制。
        let covered = image.cgImage.map { recognizer.overlayCovered($0) } ?? false
        if covered {
            let idx = frameIndex
            DispatchQueue.main.async {
                self.framesReceived = idx
                self.frameDims = dims
                self.state.overlayBlocked = true
            }
            return
        }

        // 结算页判定已上移到本方法最前面（v75）：那里用未旋转的原始帧，不受
        // "竖帧待判 / 被聊天窗遮挡" 这两个门控影响。

        // 1) 极轻量变化检测（v41：只在白卡区域上比，倒计时/头像动画不再触发）
        let changed = recognizer.sceneChanged(in: image)

        // 2) 手牌：未稳定/画面变化/每 40 帧兜底 时重认
        //    v46：锁定之后手牌不再参与记牌（整局只认出牌区），所以也不主动重认了，
        //    只有手牌区真的变了才看一眼 —— 那一眼只用来判断"手牌是不是没了"（结束对局的门控）。
        let lockedNow = state.handLocked
        // v52：从"已锁定"回到"未锁定" = 新一局开牌，稳定性统计必须清零重来，
        // 否则上一局的 handPeak（那手旧牌）会被当成新一局的开局手牌。
        if !lockedNow && lastLocked {
            handSig = ""
            handSigCount = 0
            handPeak = []
            handPeakCount = 0
            handFlatFrames = 0
            handCache = []
            handStable = false
        }
        lastLocked = lockedNow
        // v72：锁定后头 40 帧（约 10 秒）不论画面变没变都重读手牌，
        // 给"开局补全"（GameState 里那条：来了一手更大的就换掉 initialHand）机会
        if lockedNow { framesSinceLock += 1 } else { framesSinceLock = 0 }
        let warmHand = lockedNow && framesSinceLock <= 40
        let needHand = (lockedNow
            ? (changed.hand > 0.020 || warmHand)
            : (changed.hand > 0.020 || !handStable || frameIndex % 40 == 1))
            || handMissFrames > 0          // v58：上一帧读失败就立刻重试（静止画面也不会卡住）
        var handReadFailed = false
        if needHand {
            var h = recognizer.recognizeHand(in: image)
            // v58：方向救回 —— 当前方向一张手牌都认不出来时，用"真的跑一遍识别"去验另一个候选方向。
            // 白占比判定在残局不可靠（见 autoOrient），这里用命中张数说话：
            // 另一个方向能认出 ≥3 张才切换，切完把方向/翻转缓存全部作废重来。
            if h.isEmpty, let cur = rot, orientFailStreak >= 1 {
                let portrait = image.cgImage.map { $0.height > $0.width } ?? false
                let others = (portrait ? [FrameRot.r90, FrameRot.r270] : [FrameRot.r0, FrameRot.r180])
                    .filter { $0 != cur }
                for o in others {
                    guard let rcg = raw.cgImage else { break }
                    let alt = UIImage(cgImage: rotate(rcg, to: o))
                    let h2 = recognizer.recognizeHand(in: alt)
                    if h2.count >= 3 {
                        rot = o
                        lastGoodRot = o
                        lastProbeFrame = frameIndex
                        orientFailStreak = 0
                        recognizer.invalidateOrientation()
                        image = alt
                        h = h2
                        break
                    }
                }
            }
            if h.isEmpty {
                // v58：这一帧读失败（方向/翻转错、手指挡住、发牌动画）不再把上一手清空。
                // 旧版 handCache = h 直接抹成 0 张 → inRoundNow 变 false → 出牌区整帧不扫，
                // 别人这一手就永远丢了（用户报的「右边 3 个 6 没识别出来」就是这一帧手0 造成的）。
                // 只有"手牌区真的一张白卡都没有"（结算/换局）才认为手真的空了。
                handMissFrames += 1
                handReadFailed = true
                // v70：不再用"手牌区亮不亮"判断手牌有没有了 —— 实测这个量完全不靠谱：
                // 残局只剩 2 张牌时白比例 0.056（看着像"没有牌"），
                // 而结算页底部全是亮色按钮，白比例 0.786（看着像"满手牌"）。
                // 只按"连续 6 帧认不出来"清缓存，剩下的交给结算页判据。
                if handMissFrames >= 6 {
                    handCache = []
                    handMissFrames = 0
                }
            } else {
                handMissFrames = 0
                handCache = h
                // v52：手牌必须"连续 3 次结果完全一致"才算发牌结束。
                // 发牌是分批发下来的，以前凑够 12 张就锁，锁在一手 16 张的残牌上，
                // 后面才发到的 9/8/6/3/5/2/王 全被算成"还在牌堆里"，剩余数对这些点数永远是 8。
                let sig = h.sorted().joined(separator: "|")
                if !h.isEmpty && sig == handSig {
                    handSigCount += 1
                } else {
                    handSig = sig
                    handSigCount = 1
                }
                // 发牌过程中张数只增不减，先记住"见过的最全的那一次"
                // v77：张数**相同**时也要换成最新一帧 —— 原来要求严格更多（>），
                // 发牌中途误认成 27 张的那一帧（王×3、4×1）会把 handPeak 永久占住，
                // 之后真正的 27 张（王×2、4×2）张数没变多就永远替不进来，整局剩余偏成 王-1、4+1。
                // 改成 >= 后，张数一样多时以最后一帧为准，真正的满手牌能覆盖掉中途的错认。
                if h.count >= handPeakCount {
                    handPeak = h
                    handPeakCount = h.count
                }
                // 张数不再增长（没超过历史最多）就累加；一旦又涨就清零重来
                if h.count >= 12 && h.count <= handPeakCount {
                    handFlatFrames += 1
                } else {
                    handFlatFrames = 0
                }
                // 锁定的两个条件满足任一即可：
                //  · 连续 3 次识别结果完全相同；或
                //  · 连续 4 帧张数不再增长（识别偶尔抖一两张时也能锁，不至于卡死不记牌）
                //
                // v63：**必须见过接近满手（>=24 张）才允许锁**。
                // 这游戏一副 108 张、四人平摊，每局开牌固定 27 张，而发牌是分两批下的：
                // 先 13 张、停一拍、再 14 张。旧门槛只要"认得 12 张 + 4 帧不涨"就锁 ——
                // 正好卡在 13 张那一拍上，整局的「剩余」全建立在一手半牌上：
                // 实拍那局面板显示 剩余 95 张（108-13），「王」显示 4 张（手里那张没算进去），
                // 用户看到的就是「手牌的王也没有识别」。用历史最多张数（handPeakCount）判，
                // 只要后面发到 27 张就会自动跟上，不会被半手牌钉死。
                handStable = handPeakCount >= 24 && (handSigCount >= 3 || handFlatFrames >= 4)
                if handStable { handCache = handPeak }    // 用见过的最全的那一帧当开局手牌
            }
        }
        let handBest = recognizer.lastHandBest
        let hand = handCache
        // v51/v52：方向锁错的自愈（"手牌区有白卡却认不出"连续 6 帧 → 清掉方向重判）
        // v56：连续认不出手牌就记一笔 —— autoOrient / 方向救回 靠它触发。
        // v58：判据从 hand.isEmpty 换成"这一帧真的没认出来"（handCache 现在会保留上一手，
        // 否则读失败的帧永远不计数，方向再也纠不回来）。
        if handReadFailed {
            orientFailStreak += 1
        } else {
            orientFailStreak = 0
        }
        // 锁定前要 >=6 张才算开局；锁定后只要还剩牌就仍在局中（残局剩 1~2 张不能停记）
        let inRoundNow = lockedNow ? (hand.count >= 1) : (hand.count >= 6)

        // 3) 出牌：只有对局中才算。
        //    v53：出牌区换成几何法（白卡簇宽度数张数 + 逐张角标），一帧不到 2ms，
        //    所以**每帧都扫**。旧版要等"桌面区差分 > 0.02"才扫，出牌快的时候
        //    牌刚放上去就被下一手盖掉，那一帧永远等不到 → 用户说的"出牌快了跟不上"。
        //    v58：门控改成「本帧手牌够 或 对局状态还在」。手牌单帧读失败不该让出牌区停摆。
        if inRoundNow || state.isInRound {
            playsCache = recognizer.recognizePlays(in: image)
        } else {
            playsCache = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        }
        let plays = playsCache
        let playTotal = plays.values.reduce(0) { $0 + $1.count }
        // v53 诊断：把三家各自认到的牌直接打出来（左-右-上），出错时一眼能看出是漏张还是错点数
        let pShort = { (s: Seat) -> String in
            let a = plays[s] ?? []
            return a.isEmpty ? "-" : a.joined(separator: "")
        }
        // v58 诊断：第一行 = 版本/方向/帧号/手牌构成(数字+王)/补王/三家出牌；第二行 = 槽位白占比 + 出牌分数
        // 手牌写成 "26=26+0"（总数=数字+王）：分不清是"少数了一张"还是"多记了王"时一眼定位。
        let slots = recognizer.lastPlaySlots
        let slotsStr = [Seat.left, .right, .partner]
            .map { "\(slots[$0] ?? 0)" }.joined(separator: "/")
        let dbg = "v72 \(orientationTag) \(recognizer.flipTag)/\(recognizer.lastPlayFlip) F\(frameIndex)"
            + " \(dims) \(ageStr)s 手\(hand.count)=\(recognizer.lastHandNumeric)+\(recognizer.lastHandJokers)"
            + " 王模\(recognizer.lastTemplJokers)"
            + (handReadFailed ? " 读失!" : "")
            + " 出\(playTotal) L\(pShort(.left)) R\(pShort(.right)) P\(pShort(.partner))"
            + " 槽\(slotsStr)"
        let walk = recognizer.lastJokerWalk.map { String(format: "%.2f", $0) }.joined(separator: " ")
        // 闭包里引用 self 的属性要显式写 self.；这里先落成局部常量，闭包就不捕获 self
        let scores = recognizer.lastPlayScore
        let pScore = { (s: Seat) -> String in
            let v = scores[s] ?? 0
            return v > 0 ? String(format: "%.2f", v) : "-"
        }
        let dbg2 = "顶白[\(walk)] 分 L\(pScore(.left)) R\(pScore(.right)) P\(pScore(.partner))"
            + " 手分\(String(format: "%.2f", handBest))"

        // 诊断：历史最高分那一帧的画面（切回 App 后不会被覆盖）
        let isBest = handBest > bestScoreInternal
        if isBest { bestScoreInternal = handBest }
        // 闭包里显式取值：Swift 要求跨线程闭包里的 self 成员写 self.，
        // 先落到局部常量既满足语义也更安全
        let idx = frameIndex
        let bestNow = bestScoreInternal

        DispatchQueue.main.async {
            self.framesReceived = idx
            self.frameDims = dims
            self.tplCount = self.recognizer.templateCount
            self.lastHandCount = hand.count
            self.handCountNow = hand.count
            self.handBestScore = handBest
            self.state.dbg = dbg
            self.state.dbg2 = dbg2
            self.state.overlayBlocked = false
            // v49 诊断：认不出手牌时，把"扩展真正送来的手牌区"缩成一条 288x22 的条画进悬浮窗。
            // 如果条上是牌（白块），说明帧没问题、是匹配参数不对；条上全是桌面纹理，
            // 说明录屏根本没把这块画面送过来（或画面整体偏移/缩放）。
            // v59：调试关掉时连缩略条都不生成（每帧裁剪+缩放是这个开关唯一的开销）
            if Config.debugOverlay && hand.count < 12 {
                self.state.handStrip = Self.strip(image, roi: self.recognizer.lastHandROI)
            } else {
                self.state.handStrip = nil
            }
            if isBest {
                self.bestScoreEver = bestNow
                self.bestFrameDims = dims
                self.previewImage = image
            }
            self.state.updateCurrentHand(hand, stable: self.handStable || self.state.handLocked)
            self.state.ingest(framePlays: plays, time: Date().timeIntervalSince1970)
            self.inRound = self.state.isInRound
        }
    }

    func reset() {
        handCache = []
        framesSinceLock = 0
        playsCache = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        handStable = false
        frameIndex = 0
        bestScoreInternal = 0
        recognizer.resetDiffs()
        bestScoreEver = 0
        previewImage = nil
        bestFrameDims = ""
        inRound = false
        handCountNow = 0
        state.handStrip = nil
        // v51/v56：方向判定也一起清掉（换局/重连后设备方向可能变了）
        rot = nil
        lastGoodRot = nil
        orientFailStreak = 0
        lastProbeFrame = -1000
        orientationUndecided = false
        // v52：手牌稳定性一起清（下一局要重新等发牌结束）
        handSig = ""
        handSigCount = 0
        handPeak = []
        handPeakCount = 0
        handFlatFrames = 0
        handMissFrames = 0
    }

    /// 把手牌区裁下来缩成一条，供悬浮窗显示（诊断"录屏到底送来了什么"）
    static func strip(_ image: UIImage, roi: CGRect) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // v75：roi 是基准 1334x750 像素坐标，走自适应映射（1334x750 时恒等）
        let px = CardRecognizer.fit(roi, W: W, H: H)
        guard px.width > 8, px.height > 8, let crop = cg.cropping(to: px) else { return nil }
        let size = CGSize(width: 288, height: 22)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            UIImage(cgImage: crop).draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
