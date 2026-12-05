import Foundation
import CoreFoundation

/// v62：主 App 侧对"录屏广播"的控制。
///
/// iOS 没有公开 API 让主 App 直接停掉屏幕录制，能用的只有两条路：
///   1. 在 App Group 里写一个停止标记文件，扩展每帧检查一次（老办法，最多晚 0.25 秒）；
///   2. 发一条 Darwin 通知，扩展收到后立刻 finishBroadcast（新加，秒级生效）。
/// 两条同时用：哪条先到都能停，文件那条还能兜住"通知丢了"的情况。
enum BroadcastControl {

    /// 启动前调用：清掉上一次留下的停止标记，
    /// 否则新一次广播刚启动就读到旧标记、立刻自己停掉（会弹出"直播已停止"）
    static func clearStopRequest() {
        // v63：顺手把上一轮的所有临时文件清干净（含最新帧 JPEG），
        // 这样"关闭录屏后自动清理"在异常退出（被划掉/崩溃）时也能补上
        Cache.purge()
    }

    /// 请求扩展结束广播
    static func stop() {
        if let url = Config.stopRequestURL {
            try? "stop".write(to: url, atomically: true, encoding: .utf8)
        }
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Config.stopNotification as CFString),
            nil, nil, true)
        // v63：2 秒后把容器里的临时文件（最新帧 JPEG + 心跳 + 启动戳）清掉。
        // 不能立刻清：停止标记刚写下去，扩展可能还没读到，得留一点时间给它收尾。
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            Cache.purge()
        }
    }

    /// 心跳：悬浮窗每次重绘写一次时间戳（0.5 秒一次）。
    /// 扩展据此判断"主 App 还活着吗" —— 用户从后台把 App 划掉时，
    /// 心跳会停，扩展 45 秒后自己结束广播（否则红条会一直挂着）。
    static func ping() {
        guard let url = Config.appPingURL else { return }
        try? "\(Date().timeIntervalSince1970)".write(to: url, atomically: false, encoding: .utf8)
    }
}
