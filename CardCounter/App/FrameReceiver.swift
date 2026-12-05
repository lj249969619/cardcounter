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
    /// 广播扩展的竖屏 buffer 里横屏内容被旋转 90°：判定出的正确方向（nil = 未定，true = 顺时针）
    private var fixedOrientation: Bool?
    /// v51：连续多少帧"这个方向根本认不出手牌"（锁错方向时靠它自愈）
    private var orientFailStreak = 0
    /// v51：上一帧是不是竖帧
    private var lastFrameWasPortrait = false
    /// v51：这一帧的方向没判出来（两个方向的手牌区都没有白牌）→ 跳过识别
    private var orientationUndecided = false
    /// 诊断：方向标签（"R+" 顺时针 / "R-" 逆时针 / "R?" 未定）
    private var orientationTag: String { fixedOrientation.map { $0 ? "R+" : "R-" } ?? "R?" }
    /// v52：上一次判定成功的方向。残局只剩一两张牌时手牌区白卡比例本来就低，
    /// 这时不该"待判 + 整帧跳过"，直接沿用上一次的方向。
    private var lastGoodOrientation: Bool?
    /// v52：手牌稳定性 —— 必须连续 3 次识别结果完全一致（或张数连续 4 帧不再增长）才算发牌结束
    private var handSig = ""
    private var handSigCount = 0
    /// 本局见过的最多张的那次手牌识别（发牌结束时用它锁定）
    private var handPeak: [String] = []
    private var handPeakCount = 0
    private var handFlatFrames = 0
    /// 上一帧的锁定状态（用于识别"新一局开牌"）
    private var lastLocked = false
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

    /// 方向自适应：竖帧 = 横屏内容被旋转 90° 装进了竖屏 buffer。
    ///
    /// v51 重写。旧版是「两个方向各跑一遍手牌识别，哪边分数高就用哪边，>0.5 就锁定」，
    /// 这里踩了一个致命坑：
    ///  · 0.55 这种脏分数两个方向都能拿到（桌面纹理、结算界面），于是可能锁错；
    ///  · 锁错之后永久 180° 反着认 —— 手牌 0 张、出牌 0 张、剩全是整副，
    ///    正是诊断行 `750x1334>1334x750 手0 分0.55 出0` 的样子；
    ///  · 未定时每帧还要多跑两遍手牌识别，CPU 直接翻三倍。
    /// 现在改成先算「手牌区白卡比例」：正确方向 0.57、反着的 0.07（同一张截图实测），
    /// 只认真正有牌的那一边；两边都没有牌就这一帧不判（也不识别，免得脏结果进状态）。
    private func autoOrient(_ image: UIImage) -> UIImage {
        orientationUndecided = false
        guard let cg = image.cgImage else { return image }
        if cg.width >= cg.height {
            fixedOrientation = nil      // 横屏帧，无需处理
            orientFailStreak = 0
            lastFrameWasPortrait = false
            return image
        }
        lastFrameWasPortrait = true
        // 已经判定过：只转需要的那一个方向（两个都转要多拷贝 4MB）
        if let dir = fixedOrientation {
            return UIImage(cgImage: rotatedCG(cg, clockwise: dir))
        }
        let cw = rotatedCG(cg, clockwise: true)
        let ccw = rotatedCG(cg, clockwise: false)
        let a = recognizer.handWhiteRatio(cw)
        let b = recognizer.handWhiteRatio(ccw)
        // 有一边明显看得见手牌（≥10% 白卡）才判定；发牌前/结算/残局剩一两张时都低于这个值
        if max(a, b) >= 0.10 {
            let dir = a >= b
            fixedOrientation = dir
            lastGoodOrientation = dir
            orientFailStreak = 0
            return UIImage(cgImage: dir ? cw : ccw)
        }
        // v52：两边都看不到手牌 —— 沿用上一次判定成功的方向继续认，**不再整帧跳过**。
        // 旧版在这里判定"待判"并跳过识别，而手牌一少（残局 1~2 张）白卡比例永远上不去，
        // 于是一局打到后半程就彻底卡死（用户截图里的"竖帧待判"）。
        // 只有从来没判定成功过（刚装好/刚重启）才跳过这一帧。
        orientationUndecided = (lastGoodOrientation == nil)
        let dir = lastGoodOrientation ?? true
        return UIImage(cgImage: dir ? cw : ccw)
    }

    /// v51/v52：锁错方向的自愈。只有"手牌区确实有白卡、却一张都认不出来"才算方向错；
    /// 手牌本来就空（残局/结算）时不算，否则会把已经判对的方向反复清掉。
    private func noteOrientationHealth(handBest: Float, handCount: Int, hasHand: Bool) {
        guard lastFrameWasPortrait else { orientFailStreak = 0; return }
        guard hasHand, handCount < 6, handBest < 0.62 else {
            orientFailStreak = 0
            return
        }
        orientFailStreak += 1
        if orientFailStreak >= 6 {
            fixedOrientation = nil
            orientFailStreak = 0
        }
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
        let image = autoOrient(raw)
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
        let needHand = lockedNow
            ? changed.hand > 0.020
            : (changed.hand > 0.020 || !handStable || frameIndex % 40 == 1)
        if needHand {
            let h = recognizer.recognizeHand(in: image)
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
            if h.count > handPeakCount {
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
            handStable = h.count >= 12 && (handSigCount >= 3 || handFlatFrames >= 4)
            if handStable { handCache = handPeak }    // 用见过的最全的那一帧当开局手牌
        }
        let handBest = recognizer.lastHandBest
        let hand = handCache
        // v51/v52：方向锁错的自愈（"手牌区有白卡却认不出"连续 6 帧 → 清掉方向重判）
        let whiteNow = image.cgImage.map { recognizer.handWhiteRatio($0) } ?? 0
        noteOrientationHealth(handBest: handBest, handCount: hand.count, hasHand: whiteNow > 0.15)
        // 锁定前要 >=6 张才算开局；锁定后只要还剩牌就仍在局中（残局剩 1~2 张不能停记）
        let inRoundNow = lockedNow ? (hand.count >= 1) : (hand.count >= 6)

        // 3) 出牌：只有对局中才算。
        //    v53：出牌区换成几何法（白卡簇宽度数张数 + 逐张角标），一帧不到 2ms，
        //    所以**每帧都扫**。旧版要等"桌面区差分 > 0.02"才扫，出牌快的时候
        //    牌刚放上去就被下一手盖掉，那一帧永远等不到 → 用户说的"出牌快了跟不上"。
        if inRoundNow {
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
        // v55 诊断：第一行 = 版本/方向/帧号/手牌构成/三家出牌；第二行 = 补王槽位顶边亮度 + 出牌分数
        // 手牌写成 "27=25+2"（总数=数字+王）：分不清是"少数了一张"还是"多记了王"时一眼定位。
        let dbg = "v55 \(orientationTag) \(recognizer.flipTag)/\(recognizer.lastPlayFlip) F\(frameIndex)"
            + " \(dims) \(ageStr)s 手\(hand.count)=\(recognizer.lastHandNumeric)+\(recognizer.lastHandJokers)"
            + " 出\(playTotal) L\(pShort(.left)) R\(pShort(.right)) P\(pShort(.partner))"
        let walk = recognizer.lastJokerWalk.map { String(format: "%.2f", $0) }.joined(separator: " ")
        // 闭包里引用 self 的属性要显式写 self.；这里先落成局部常量，闭包就不捕获 self
        let scores = recognizer.lastPlayScore
        let pScore = { (s: Seat) -> String in
            let v = scores[s] ?? 0
            return v > 0 ? String(format: "%.2f", v) : "-"
        }
        let dbg2 = "顶亮[\(walk)] 分 L\(pScore(.left)) R\(pScore(.right)) P\(pScore(.partner))"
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
            // v49 诊断：认不出手牌时，把"扩展真正送来的手牌区"缩成一条 288x22 的条画进悬浮窗。
            // 如果条上是牌（白块），说明帧没问题、是匹配参数不对；条上全是桌面纹理，
            // 说明录屏根本没把这块画面送过来（或画面整体偏移/缩放）。
            if hand.count < 12 {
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
        // v51：方向判定也一起清掉（换局/重连后设备方向可能变了）
        fixedOrientation = nil
        orientFailStreak = 0
        lastFrameWasPortrait = false
        orientationUndecided = false
        // v52：手牌稳定性一起清（下一局要重新等发牌结束）
        handSig = ""
        handSigCount = 0
        handPeak = []
        handPeakCount = 0
        handFlatFrames = 0
    }

    /// 把手牌区裁下来缩成一条，供悬浮窗显示（诊断"录屏到底送来了什么"）
    static func strip(_ image: UIImage, roi: CGRect) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                        width: roi.width * W, height: roi.height * H)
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
