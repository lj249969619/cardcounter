import Foundation

enum Config {
    // 改成你自己的 App Group ID（主 App 和扩展都要填同一个）
    static let appGroupID = "group.com.example.cardcounter"

    /// App Group 容器：拿不到时返回 nil。
    /// 注意：扩展里绝不能 fatalError——那会直接崩掉广播进程（表现为录屏静默中断、收不到任何帧）
    static var container: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)
    }
    static var latestFrameURL: URL? { container?.appendingPathComponent("latest_frame.jpg") }
    /// 停止录屏请求：主 App 写入此文件，扩展读到后自行结束广播（iOS 无公开 API 从 App 端停止录屏）
    static var stopRequestURL: URL? { container?.appendingPathComponent("stop_request.txt") }
    /// v62：主 App 心跳（悬浮窗每重绘一次写一次时间戳）。
    /// 扩展靠它判断 App 是否还活着 —— 用户从后台划掉 App 时心跳停止，45 秒后自动结束录屏。
    static var appPingURL: URL? { container?.appendingPathComponent("app_ping.txt") }

    /// v59：悬浮窗调试区（两行诊断文字 + 手牌缩略条）总开关。
    /// 默认 false —— 正式用的时候悬浮窗只剩点数表，干净、字号能放大。
    /// 以后要排查（方向锁错 / 手牌读不出 / 出牌漏记）把它改成 true 重新构建即可，
    /// 诊断字符串的生成代码全部保留在 FrameReceiver 里，不需要改任何逻辑。
    static let debugOverlay = false

    // Darwin 通知名
    static let frameNotification = "com.example.cardcounter.newframe"
    /// v62：主 App「停止」时发这条通知，扩展收到后立刻 finishBroadcast，
    /// 不必等下一帧才读到停止标记文件
    static let stopNotification = "com.example.cardcounter.stopbroadcast"
    /// 扩展启动心跳：主 App 据此显示"扩展已启动"，区分"没用扩展录"与"扩展启动即崩"
    static let startedNotification = "com.example.cardcounter.started"
    static let finishedNotification = "com.example.cardcounter.finished"
}

// 主机位：四人两帮（我 + 对家 + 左家 + 右家），对家坐在正上方、牌出在中央上方那行
enum Seat: String, Codable, CaseIterable {
    case partner = "partner"      // 上家/对家：正上方，出牌在中央上方那一行
    case left = "left"
    case selfPlayer = "self"
    case right = "right"

    /// 需要识别出牌的三家（我方不记：手牌锁死后由手牌差额补）
    static var opponents: [Seat] { [.partner, .left, .right] }

    var label: String {
        switch self {
        case .partner: return "上家"
        case .left: return "左家"
        case .selfPlayer: return "我方"
        case .right: return "右家"
        }
    }
}

struct PlayEvent: Codable, Hashable {
    let time: TimeInterval
    let rank: String
    let confidence: Float
    let seat: Seat
}

enum Deck {
    static let ranks = ["3", "4", "5", "6", "7", "8", "9", "10", "J", "Q", "K", "A", "2"]
    /// v50：大小王合成一列（用户要求：不区分大小，4 张一列，放在"2"左边）。
    /// 这样识别端只要判断"这张是不是王"，不用再为红/黑判色，换皮肤也不会错位。
    static let joker = "王"
    /// 固定两副牌：每点数 8 张、王 4 张（2 大王 + 2 小王），共 108 张。
    /// 启动时 @Published var remaining 的初值直接读这里，绝不能再按单副 4 张初始化。
    static func full(decks: Int = 2) -> [String: Int] {
        var d = [String: Int]()
        for r in ranks { d[r] = 4 * decks }
        d[joker] = 2 * decks
        return d
    }
    /// 识别端仍会给出 BJ / SJ（红黑判色是现成的），统一归到"王"
    static func norm(_ r: String) -> String {
        (r == "BJ" || r == "SJ") ? joker : r
    }
    static func norm(_ rs: [String]) -> [String] { rs.map(norm) }
}
