import ReplayKit
import Foundation
import UIKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Broadcast Upload Extension：只做采集 + 降采样 + 落盘，OCR 一律留给主 App。
/// 注意：扩展内存上限约 50MB，禁止在扩展里跑 Vision / 大缓存。
final class SampleHandler: RPBroadcastSampleHandler {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var lastSent: TimeInterval = 0
    /// v53：0.5 -> 0.25 秒。出牌区识别已经降到 2ms 以内，瓶颈在"多久看到一帧"：
    /// 一手牌在桌上通常停留 1~2 秒，0.5 秒一帧只剩 2~4 次机会，加上确认帧就漏了。
    /// 4 帧/秒后同一手牌能拿到 4~8 次确认，快节奏也跟得上。
    private let minInterval: TimeInterval = 0.25
    /// v45：改成 1.0（不再降采样）。出牌区的王只有 ~10x36 的竖排 JOKER，
    /// 降到 0.75（1001 宽）后字宽只剩 7px、分数掉到 0.89 认不出来；
    /// 模板匹配的网格是固定的，帧变大只是 JPEG 编码略贵，识别开销不变。
    private let scale: CGFloat = 1.0              // 1334x750 原样

    /// v62：本次广播的启动时刻，用于「主 App 还在吗」的看门狗
    private var startedAt = Date()
    /// v62：Darwin 停止通知是否已注册（结束时记得移除，否则回调会打到已释放的实例上）
    private var observingStop = false

    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        lastSent = 0
        startedAt = Date()
        // 双保险：广播启动时清掉上一次关闭时残留的停止标记，
        // 避免新广播刚启动就读到旧标记、立刻自己停掉（弹"直播已停止"）
        // v63：顺手清掉上一轮残留的最新帧图片/心跳，容器里不留旧数据
        Cache.purge()
        // v62：主 App「停止」时会发这条通知 —— 收到就立刻结束，不必等下一帧
        if !observingStop {
            observingStop = true
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                { _, observer, _, _, _ in
                    guard let observer = observer else { return }
                    let handler = Unmanaged<SampleHandler>
                        .fromOpaque(observer).takeUnretainedValue()
                    handler.finish(reason: "录屏已停止")
                },
                Config.stopNotification as CFString, nil, .deliverImmediately)
        }
        // 心跳：通知主 App "扩展已启动"，用于诊断"已收 0 帧"是没用扩展还是扩展崩了
        if let url = Config.container?.appendingPathComponent("broadcast_started.txt") {
            try? "started \(Date().timeIntervalSince1970)"
                .write(to: url, atomically: true, encoding: .utf8)
        }
        post(Config.startedNotification)
    }

    override func broadcastPaused() {}

    override func broadcastResumed() {}

    override func broadcastFinished() {
        if observingStop {
            observingStop = false
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(Config.stopNotification as CFString), nil)
        }
        // v63：录屏结束（用户点停止 / 关悬浮窗 / 看门狗超时）就把容器里的临时文件清空。
        // 只删 JPEG 和三个文本标记，不动 App Group 里别的东西。
        Cache.purge()
        post(Config.finishedNotification)
    }

    /// 结束广播。RPBroadcastSampleHandler 没有公开的 finishBroadcast()，
    /// 扩展内主动结束只能走 finishBroadcastWithError。
    private func finish(reason: String) {
        DispatchQueue.main.async {
            self.finishBroadcastWithError(NSError(
                domain: "CardCounter", code: 0,
                userInfo: [NSLocalizedFailureReasonErrorKey: reason]))
        }
    }

    /// v62 看门狗：主 App 被划掉/挂掉时心跳会停，这里自己收尾，
    /// 免得录屏红条一直挂着、用户还得去控制中心手动停。
    /// 只有「心跳文件曾经存在」才判 —— 没写过心跳（比如从控制中心直接开的广播）一律不管。
    private func appStillAlive() -> Bool {
        guard let url = Config.appPingURL,
              let attr = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attr[.modificationDate] as? Date else { return true }
        return Date().timeIntervalSince(mtime) < 45
    }

    private func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString), nil, nil, true)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }   // 忽略音频

        // 主 App「关闭悬浮」时写入停止标记：扩展读到后自行结束广播
        if let stopURL = Config.stopRequestURL,
           FileManager.default.fileExists(atPath: stopURL.path) {
            try? FileManager.default.removeItem(at: stopURL)
            finish(reason: "录屏已停止")
            return
        }

        // v62 看门狗：开播 45 秒后，主 App 心跳超过 45 秒没更新 = App 已经被划掉，
        // 这里自己结束，别让录屏红条一直挂着
        if Date().timeIntervalSince(startedAt) > 45, !appStillAlive() {
            finish(reason: "记牌器已关闭，录屏自动停止")
            return
        }

        let now = CACurrentMediaTime()
        guard now - lastSent >= minInterval else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastSent = now

        autoreleasepool {
            let image = CIImage(cvPixelBuffer: pixelBuffer)
            let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return }

            guard let url = Config.latestFrameURL else { return }  // App Group 不可用时静默丢帧，不崩
            // v49 关键修复：必须原子写。
            // 旧版用 CGImageDestinationCreateWithURL 直接往目标文件里写，而主 App 每 0.5 秒就在读同一个文件 ——
            // 读到"写了一半的 JPEG"时 ImageIO 照样能解出一张图（尺寸没变，缺的部分填灰），
            // 下半张（正是手牌区）变成一片灰 → 手牌一张都认不出、最高分只有 0.55 上下，
            // 而且这种坏帧会一直重复出现。改成先写临时文件再原子改名，读到的永远是完整帧。
            guard let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.75) else { return }
            do {
                try jpeg.write(to: url, options: .atomic)
            } catch {
                return
            }

            // 通知主 App 来读帧（Darwin 通知不携带数据，只发信号）
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(Config.frameNotification as CFString),
                nil, nil, true)
        }
    }
}
