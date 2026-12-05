import Foundation

/// v63：App Group 容器里的临时文件清理。
///
/// 这个 App 不写文档、不录视频、不建缓存目录，容器里只有四个小文件：
///   · latest_frame.jpg        —— 扩展每 0.25 秒覆盖一帧（100~200KB），识别完就没用了
///   · app_ping.txt            —— 悬浮窗心跳时间戳（几十字节）
///   · broadcast_started.txt   —— 扩展启动时间戳（几十字节）
///   · stop_request.txt        —— 主 App 请求停止的标记（4 字节）
/// 它们不会越积越大（都是覆盖写），但会跟着 App 一起留在沙盒里。
/// 用户要求"关闭录屏就自动清掉"，所以停止/结束时清一遍、下次启动前也清一遍。
enum Cache {

    /// 全部临时文件名（相对 App Group 容器）
    static let names = ["latest_frame.jpg",
                        "app_ping.txt",
                        "broadcast_started.txt",
                        "stop_request.txt"]

    /// 清掉上面这些文件 + 原子写留下的 .tmp 残渣。
    /// - Parameter includeStopRequest: 主 App 停止时这个标记还要留给扩展读，传 false；
    ///   扩展收尾/App 重启时传 true。
    static func purge(includeStopRequest: Bool = true) {
        guard let base = Config.container else { return }
        for n in names {
            if !includeStopRequest && n == "stop_request.txt" { continue }
            try? FileManager.default.removeItem(at: base.appendingPathComponent(n))
        }
        // .atomic 写在极端情况下（断电/被杀）会留下 xxx.tmp，一起扫掉
        if let list = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: nil) {
            for u in list {
                let n = u.lastPathComponent
                if n.hasSuffix(".tmp") || n.hasPrefix("latest_frame") {
                    try? FileManager.default.removeItem(at: u)
                }
            }
        }
    }
}
