import AVKit
import AVFoundation
import CoreImage
import UIKit

/// 用画中画（PiP）把记牌器悬浮到游戏之上。
/// 这是非越狱环境下唯一能跨 App 悬浮的方案；TrollStore 签名同样可用。
/// 局限：PiP 窗口位置和大小由系统控制，不能精确盖住游戏自带记牌器，只能拖到顶部附近。
final class OverlayPiPController: NSObject, AVPictureInPictureControllerDelegate {
    private var pip: AVPictureInPictureController?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var source: AVPictureInPictureController.ContentSource?
    private var timer: Timer?
    private weak var state: GameState?
    private var session: AVAudioSession?
    private var possibilityObservation: NSKeyValueObservation?
    /// 幂等标志：防止重复点击把同一个 displayLayer 绑到多个 PiP 控制器（会崩溃）
    private var didStart = false
    /// 状态回调：把 PiP 启动进度显示在界面上，便于诊断"悬浮窗没出现"
    var onStatus: ((String) -> Void)?
    /// 新开一局回调：PiP 里点快进/跳过按钮时触发（PiP 窗口无法直接 tap，
    /// 但系统播放控件有「快进 10 秒」按钮，其 skipByInterval 回调可借用）
    var onNewRound: (() -> Void)?
    /// v62：悬浮窗被关闭（用户点右上角 ×，或被系统收起）时回调 ——
    /// 主界面据此把录屏一起停掉（用户要求：关了记牌器就别再录屏）
    var onStopped: (() -> Void)?
    /// 已经成功入队的帧数（用于诊断显示层是否真的在渲染）
    private var enqueuedFrames = 0
    /// 显示层被系统中断的次数（-11847 Operation Interrupted）
    private var failedCount = 0
    private var didReportRecovery = false
    /// 媒体时间轴起点：帧 PTS 用相对时间（elapsed），落在 timeRange 0~正无穷内
    private var mediaClockStart = CACurrentMediaTime()
    /// 静音音频保活：没有真实音频在播时，切后台几秒内系统会中断音频会话，
    /// 并连带打断视频解码会话（-11847）。无限循环静音可保会话存活。
    private let silence = SilencePlayer()
    /// 关键：displayLayer 必须挂在视图层级中，系统才认为"正在播放"。
    /// 孤立的 layer 不会被 Core Animation 渲染，isPictureInPicturePossible 永远 false。
    /// （所有生产实现均把 layer 设为某个 UIView 的图层/子图层）
    let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))

    deinit {
        stop()
    }

    func start(state: GameState) {
        self.state = state
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onStatus?("此设备不支持画中画")
            return
        }

        // 已启动过：只尝试显示，绝不重建控制器
        guard !didStart else {
            onStatus?("重新启动中…")
            show()
            return
        }
        didStart = true
        failedCount = 0
        didReportRecovery = false
        enqueuedFrames = 0
        mediaClockStart = CACurrentMediaTime()
        onStatus?("初始化音频会话…")

        // PiP 需要在后台继续渲染，用 playback 类别保活
        session = AVAudioSession.sharedInstance()
        try? session?.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? session?.setActive(true)
        // 关键：无限循环静音音频，让系统认为会话真的在用，切后台才不会被中断
        silence.start()

        // 把 displayLayer 挂进视图层级（幂等）：孤立 layer 不渲染，possible 永 false
        if displayLayer.superlayer == nil {
            displayLayer.frame = hostView.bounds
            hostView.layer.addSublayer(displayLayer)
        }

        // 先塞一帧：displayLayer 有内容后 ContentSource 才合法
        render()

        let src = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self)
        source = src

        let controller = AVPictureInPictureController(contentSource: src)
        controller.delegate = self
        // 切后台时允许系统自动把悬浮窗带起来（layer 无需在视图层级也兼容），
        // KVO 的手动启动逻辑仍然保留作为兜底
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pip = controller

        // 关键修复：等系统报告 PiP 可用后再启动，而不是创建完立刻 start
        possibilityObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial]) { [weak self] ctrl, _ in
            guard let self = self else { return }
            if ctrl.isPictureInPictureActive {
                self.onStatus?("悬浮中 ✅")
                return
            }
            if ctrl.isPictureInPicturePossible {
                self.onStatus?("系统已允许，启动画中画…")
                self.startPipOnMain(ctrl)
            } else {
                self.onStatus?("等待系统允许（请切到后台/游戏）…")
            }
        }

        timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.render()
        }
        RunLoop.main.add(timer!, forMode: .common)

        // 记录是否切过后台（诊断用）
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { _ in
            Self.wentBackground = true
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        possibilityObservation?.invalidate()
        possibilityObservation = nil
        if pip?.isPictureInPictureActive == true {
            pip?.stopPictureInPicture()
        }
        pip = nil
        source = nil
        didStart = false
        silence.stop()
        try? session?.setActive(false)
        session = nil
    }

    func show() {
        guard let pip = pip else { return }
        // possible 为 false 时不强行启动，等 KVO 回调
        guard pip.isPictureInPicturePossible, !pip.isPictureInPictureActive else { return }
        startPipOnMain(pip)
    }

    private func startPipOnMain(_ controller: AVPictureInPictureController) {
        if Thread.isMainThread {
            controller.startPictureInPicture()
        } else {
            DispatchQueue.main.async { controller.startPictureInPicture() }
        }
    }

    /// 把当前记牌状态画成一张紧凑的记牌器图（点数横排 + 每格张数，与游戏顶部记牌器同款），推给 PiP 显示层
    private func render() {
        guard let state = state else { return }
        // v62：心跳。悬浮窗每 0.5 秒重绘一次，这里顺手写一下时间戳；
        // 广播扩展读不到新心跳（= App 被划掉/挂掉）就自己结束录屏。
        BroadcastControl.ping()
        // 悬浮窗尺寸：300x80 —— 再大就挡住上家的牌（用户实测的边界）
        // v59：调试区（两行诊断 + 手牌缩略条）默认关闭，高度固定 80pt，
        // 空出来的 26pt 全部让给字号，点数表才看得清。
        // 调试开关打开时才加高（表格 0~77 + 两行诊断 + 缩略条），平时固定 80。
        let hasStrip = Config.debugOverlay && state.handStrip != nil
        let size = CGSize(width: 300,
                          height: Config.debugOverlay ? (hasStrip ? 132 : 106) : 80)
        // 与游戏自带记牌器一致：从大到小 2 A K Q J 10 9 8 7 6 5 4 3；
        // v50：王合成一列（4 张）放在最左边（用户要求："王 4 张一列，放到 2 的左边"）
        let displayRanks = [Deck.joker, "2", "A", "K", "Q", "J", "10", "9", "8", "7", "6", "5", "4", "3"]
        // v59：字号整体放大（表头 7.5→10，数字 9→13，标签 10→12）。
        // 14 列铺满 300pt：x0=20、列宽 19 → 最右列右缘 286，两侧留白均匀。
        let cellW: CGFloat = 19
        let x0: CGFloat = 20
        let labelY: CGFloat = 3
        // v47：四人两帮。第二行"上"= 对家（正上方那家），这正是用户要盯的一栏。
        // 我方不显示（不识别我方出牌，剩余里已按开局手牌扣过）。
        // v59：表头占 0~16，四行数字从 17 起、行距 15，最后一行落到 77（总高 80）。
        let rowY: [CGFloat] = [17, 32, 47, 62]
        let rowNames = ["", "上", "左", "右"]
        let rowSeats: [Seat?] = [nil, .partner, .left, .right]
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        // v59：2 倍像素渲染。以前 scale=1（300x80 的位图被 PiP 放大到屏幕上的
        // 四五百点宽，等于拿 1 倍图放大，笔画全糊），现在按 2x 出图（600x160），
        // 显示层按实际像素尺寸声明格式，解码后放大也锐利。
        // 注意：scale 本身不是黑屏的原因 —— 格式描述写成 300x80 而 JPEG 是 600x160
        // 那次才是（像素与声明不符会让 VideoToolbox 解不出帧），所以下面两处必须一致。
        let pxScale: CGFloat = 2
        let rfmt = UIGraphicsImageRendererFormat()
        rfmt.scale = pxScale
        rfmt.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: rfmt).image { ctx in
            // 必须完全不透明：JPEG 无 alpha 通道，半透明底色合成后可能输出纯黑帧
            UIColor(red: 0.04, green: 0.09, blue: 0.18, alpha: 1.0).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // 标题行已去掉（用户要求），只留牌面表格
            // v59：表头（王 2 A K Q…）和下面的数字必须一眼分得开 ——
            // 以前表头是 7.5pt 浅灰、紧贴第一行数字，在悬浮窗里糊成一片。
            // 现在：表头单独占一条略亮的底 + 淡青色 10pt 字 + 1pt 分隔线，
            // 数字行是 13pt 粗体（剩余黄、三家白），色/字号/底色三重区分。
            UIColor(red: 0.11, green: 0.18, blue: 0.31, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 16))
            UIColor(white: 1.0, alpha: 0.14).setFill()
            ctx.fill(CGRect(x: 0, y: 16, width: size.width, height: 1))
            // 点数表头（横排对齐）
            if state.overlayBlocked {
                // v68：被聊天窗挡住时，表头整条换成红底提示 —— 悬浮窗只有 300x80，
                // 没有多余的行可以加，正好用表头这一条（不占高度，一眼就能看见）。
                UIColor(red: 0.78, green: 0.16, blue: 0.16, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 16))
                ("右侧被聊窗挡住 · 暂停记牌" as NSString).draw(
                    in: CGRect(x: 0, y: 1, width: size.width, height: 14),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 11, weight: .bold),
                                     .foregroundColor: UIColor.white,
                                     .paragraphStyle: center])
            } else {
                for (i, r) in displayRanks.enumerated() {
                    let label = r
                    (label as NSString).draw(in: CGRect(x: x0 + CGFloat(i) * cellW, y: labelY, width: cellW, height: 12),
                        withAttributes: [.font: UIFont.systemFont(ofSize: 10, weight: .medium),
                                         .foregroundColor: UIColor(red: 0.62, green: 0.82, blue: 0.98, alpha: 1),
                                         .paragraphStyle: center])
                }
            }
            // 第一行=全局剩余（黄色数字，无标签）；后三行=上/左/右各点数出了几张（单字标签，只记张数）
            for (row, name) in rowNames.enumerated() {
                let y = rowY[row]
                if !name.isEmpty {
                    (name as NSString).draw(in: CGRect(x: 0, y: y + 1, width: 19, height: 14),
                        withAttributes: [.font: UIFont.systemFont(ofSize: 12, weight: .bold),
                                         .foregroundColor: UIColor.white])
                }
                let counts = rowSeats[row].map { state.playedCounts(seat: $0) } ?? [:]
                for (i, r) in displayRanks.enumerated() {
                    let n: Int
                    if row == 0 {
                        n = state.remaining[r] ?? 0
                    } else {
                        n = counts[r] ?? 0
                    }
                    // v48：剩余归零显示 "0"（用户要求），三家没出过的那格继续用 "·" 保持清爽
                    let text: String
                    if row == 0 {
                        text = "\(n)"
                    } else {
                        text = n == 0 ? "·" : "\(n)"
                    }
                    let color: UIColor
                    if row == 0 {
                        color = n == 0 ? .systemRed : .systemYellow   // 全局剩余：黄字，归零红色
                    } else {
                        color = .white
                    }
                    // 13pt 粗体：PiP 里要能被一眼扫到（张数最多两位数，19pt 格子放得下）
                    (text as NSString).draw(in: CGRect(x: x0 + CGFloat(i) * cellW, y: y, width: cellW, height: 15),
                        withAttributes: [.font: UIFont.systemFont(ofSize: 13, weight: .bold),
                                         .foregroundColor: color, .paragraphStyle: center])
                }
            }
            // v59：整块调试区（诊断两行 + 手牌缩略条）默认不画，见 Config.debugOverlay。
            // 代码保留在这里，开关一开就原样恢复，方便以后排查。
            if Config.debugOverlay {
            // v40：底部诊断行。F=已处理帧数（0 说明没收到录屏帧）、后面是帧尺寸、
            // 手=识别到的手牌张数、分=手牌最高 NCC（<0.6 说明画面/模板不对）、出=出牌命中数。
            if !state.dbg.isEmpty {
                (state.dbg as NSString).draw(in: CGRect(x: 2, y: 82, width: size.width - 4, height: 10),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 7),
                                     .foregroundColor: UIColor(white: 0.62, alpha: 1)])
            }
            if !state.dbg2.isEmpty {
                (state.dbg2 as NSString).draw(in: CGRect(x: 2, y: 93, width: size.width - 4, height: 10),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 7),
                                     .foregroundColor: UIColor(white: 0.55, alpha: 1)])
            }
            // v49 诊断条：这就是录屏帧里"手牌区"那一条带子的真实内容。
            // 有白卡 = 帧没问题；全是桌面纹理 = 录屏没送这块画面/画面整体偏移。
            if let strip = state.handStrip {
                UIColor(white: 0.25, alpha: 1).setFill()
                ctx.fill(CGRect(x: 1, y: 104, width: size.width - 2, height: 26))
                strip.draw(in: CGRect(x: 2, y: 106, width: size.width - 4, height: 22))
            }
            }
        }

        // 关键：JPEG 是压缩帧（PiP 的 displayLayer 只可靠支持压缩帧）。
        // v59：格式描述必须写**实际像素**尺寸（300x80 pt × 2 = 600x160 px），
        // 写错（声明 300x80 而数据是 600x160）VideoToolbox 解不出帧，悬浮窗就是黑屏。
        let pxSize = CGSize(width: size.width * pxScale, height: size.height * pxScale)
        guard let jpeg = image.jpegData(compressionQuality: 0.8),
              let sample = sampleBufferFromJPEG(jpeg, size: pxSize) else {
            onStatus?("帧编码失败")
            return
        }
        // 显示层解码会话被系统中断（-11847）时，flush 重建会话并继续供帧即可恢复
        if displayLayer.status == .failed {
            failedCount += 1
            displayLayer.flush()
            onStatus?("显示层被系统中断，正在恢复（第 \(failedCount) 次）…")
        }
        // 背压检查（critical）：layer 忙时丢帧，防止堆积压垮解码队列
        guard displayLayer.isReadyForMoreMediaData else { return }
        displayLayer.enqueue(sample)
        enqueuedFrames += 1
        // 每 4 秒刷新一次诊断信息（PiP 已悬浮后不再刷，避免覆盖"悬浮中 ✅"）
        if pip?.isPictureInPictureActive == true { return }
        if failedCount > 0 {
            if !didReportRecovery {
                didReportRecovery = true
                onStatus?("渲染已恢复，等待系统允许画中画…")
            }
        } else if enqueuedFrames == 1 {
            onStatus?("首帧已渲染，等待系统允许…")
        }
        if enqueuedFrames % 8 == 0 {
            let sn: String
            switch displayLayer.status {
            case .unknown: sn = "未渲染"
            case .rendering: sn = "渲染中"
            case .failed: sn = "失败"
            @unknown default: sn = "未知"
            }
            let can = pip?.isPictureInPicturePossible == true ? "是" : "否"
            onStatus?("诊断：\(sn) · 帧数\(enqueuedFrames) · 允许\(can) · 已切后台\(Self.wentBackground ? "是" : "否")")
        }
    }

    /// 是否发生过切后台（配合通知观察，诊断用）
    static var wentBackground = false

    /// 把 UIImage 编码成 JPEG 压缩帧，用 CMSampleBufferCreateReady 包装（参考官方 PiP 实现）
    private func sampleBufferFromJPEG(_ jpegData: Data, size: CGSize) -> CMSampleBuffer? {
        var format: CMFormatDescription?
        let st = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_JPEG,
            width: Int32(size.width), height: Int32(size.height),
            extensions: nil, formatDescriptionOut: &format)
        guard st == noErr, let fmt = format else { return nil }

        let data = NSMutableData(data: jpegData)
        var source = CMBlockBufferCustomBlockSource()
        source.refCon = Unmanaged.passRetained(data).toOpaque()
        source.FreeBlock = { refCon, _, _ in
            guard let rc = refCon else { return }
            Unmanaged<NSMutableData>.fromOpaque(rc).release()
        }
        var block: CMBlockBuffer?
        let bs = withUnsafeMutablePointer(to: &source) { src in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: data.mutableBytes,
                blockLength: data.length,
                blockAllocator: kCFAllocatorNull,
                customBlockSource: src,
                offsetToData: 0, dataLength: data.length, flags: 0,
                blockBufferOut: &block)
        }
        guard bs == kCMBlockBufferNoErr, let bb = block else { return nil }

        // 直播模式（生产标准）：单调递增的相对 PTS + DisplayImmediately。
        // 纯 invalid PTS 在部分系统上 PiP 解码后输出黑屏；
        // PTS 必须落在 timeRangeForPlayback 报告的 0~正无穷 范围内。
        let elapsed = CACurrentMediaTime() - mediaClockStart
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: CMTime(seconds: elapsed, preferredTimescale: 600),
            decodeTimeStamp: .invalid)
        var sampleSize = jpegData.count
        var sample: CMSampleBuffer?
        let ss = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample)
        guard ss == noErr, let sample = sample else { return nil }

        // 关键：附加 DisplayImmediately 标记，收到即渲染。
        // 用 Core Foundation 原生 API 改字典——Swift 桥接转换 (as? NSMutableDictionary)
        // 在真机上可能静默失败导致标记丢失、PiP 黑屏
        let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)!
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }
}

extension OverlayPiPController {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStatus?("悬浮中 ✅")
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStatus?("已停止（点按钮可重新启动）")
        // v62：用户把悬浮窗关掉 = 收工，通知主界面一起停掉录屏
        onStopped?()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        onStatus?("启动失败：\(error.localizedDescription)")
    }
}

extension OverlayPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController) -> CMTimeRange {
        // 直播标准做法：0 到正无穷。
        // 返回 invalid 时间范围会让 PiP 认为"无内容可播放"，窗口只显示转圈。
        // 注意：部分 iOS 16 版本对 kCMTimePositiveInfinity 有 AVTimer 死循环 bug（异常发热），
        // iOS 17+ 才恢复用正无穷，16.x 用 24 小时时长替代。
        if #available(iOS 17.0, *) {
            return CMTimeRange(start: .zero, duration: .positiveInfinity)
        } else {
            return CMTimeRange(start: .zero, duration: CMTime(value: 3600 * 24, timescale: 1))
        }
    }
    func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        // 借用 PiP 的「快进 10 秒」按钮作为「新开一局」刷新（PiP 窗口无法直接点按）
        if skipInterval.seconds > 0 {
            DispatchQueue.main.async { [weak self] in self?.onNewRound?() }
        }
        completionHandler()
    }
}

/// 无限循环播放静音音频，保住 AVAudioSession 不被系统中断。
/// 没有真实音频在播时，playback 会话切后台几秒内会被系统回收，
/// 连带打断 PiP 显示层的视频解码（-11847 Operation Interrupted）。
final class SilencePlayer {
    private var player: AVAudioPlayer?

    func start() {
        guard player == nil else { return }
        guard let p = try? AVAudioPlayer(data: Self.silentWavData(seconds: 2)) else { return }
        p.numberOfLoops = -1      // 无限循环
        p.volume = 0.01           // 极小音量，避免被当作完全无声优化掉
        p.prepareToPlay()
        p.play()
        player = p
    }

    func stop() {
        player?.stop()
        player = nil
    }

    /// 程序生成一段全 0 的 16-bit 单声道 WAV
    private static func silentWavData(seconds: Int) -> Data {
        let sampleRate = 44100
        let dataSize = sampleRate * seconds * 2
        var data = Data()
        func appendStr(_ s: String) { data.append(s.data(using: .ascii)!) }
        func appendU32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func appendU16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        appendStr("RIFF"); appendU32(UInt32(36 + dataSize)); appendStr("WAVE")
        appendStr("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(UInt32(sampleRate)); appendU32(UInt32(sampleRate * 2))
        appendU16(2); appendU16(16)
        appendStr("data"); appendU32(UInt32(dataSize))
        data.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        return data
    }
}
