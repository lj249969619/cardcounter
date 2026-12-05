import SwiftUI
import UIKit

/// v62：App 即将退出（系统回收、用户从多任务里划掉前）时，顺手把录屏也停掉。
/// 注意：从多任务界面「上滑强杀」不会走 applicationWillTerminate，
/// 那种情况由广播扩展里的心跳看门狗兜底（45 秒无心跳即自行结束）。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        BroadcastControl.stop()
    }
}

@main
struct CardCounterApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
