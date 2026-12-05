import SwiftUI
import ReplayKit
import UIKit

/// v62：首页只留一个「启动 / 停止」大按钮。
/// 原来的「剩余牌」九宫格、上家/左家/我方/右家四张卡、手动记牌、新开一局全部从界面上去掉
/// —— 这些东西在悬浮窗里都有，主页面上纯属占地方（用户要求）。
/// 代码一行没删，统一收进 `Config.debugOverlay` 开关里，排查时打开就能回来。
struct ContentView: View {
    @StateObject private var state = GameState()
    @StateObject private var receiver: FrameReceiver
    @StateObject private var broadcastTrigger = BroadcastTrigger()
    @State private var overlay = OverlayPiPController()
    @State private var overlayOn = false
    @State private var showManual = false
    @State private var overlayStatus = "未启动"

    init() {
        let s = GameState()
        _state = StateObject(wrappedValue: s)
        _receiver = StateObject(wrappedValue: FrameReceiver(state: s))
    }

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 8)

                // 录屏控件：藏在屏幕外，点「启动」时由代码触发它弹出系统选择框。
                // 尺寸必须保持 44x44（系统推荐的点击区）：缩到 2x2 时控件内部按钮
                // 可能不参与布局，sendActions 就弹不出选择框了。
                BroadcastPicker(trigger: broadcastTrigger)
                    .frame(width: 44, height: 44)
                    .opacity(0.01)
                    .offset(x: -400, y: -400)

                Button(action: toggle) {
                    VStack(spacing: 14) {
                        Image(systemName: overlayOn ? "stop.fill" : "play.fill")
                            .font(.system(size: 58, weight: .bold))
                        Text(overlayOn ? "停止" : "启动")
                            .font(.system(size: 40, weight: .heavy))
                            .tracking(6)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 240)
                    .background(
                        RoundedRectangle(cornerRadius: 34)
                            .fill(
                                overlayOn
                                ? LinearGradient(colors: [Color(red: 0.86, green: 0.24, blue: 0.22),
                                                          Color(red: 0.68, green: 0.12, blue: 0.12)],
                                                 startPoint: .top, endPoint: .bottom)
                                : LinearGradient(colors: [Color(red: 0.20, green: 0.52, blue: 0.98),
                                                          Color(red: 0.10, green: 0.32, blue: 0.86)],
                                                 startPoint: .top, endPoint: .bottom)
                            )
                    )
                    .shadow(color: (overlayOn ? Color.red : Color.blue).opacity(0.28),
                            radius: 18, x: 0, y: 10)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 22)

                VStack(spacing: 6) {
                    Text(overlayStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("版本 \(versionText)")
                        .font(.caption2)
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .padding(.top, 16)

                Text("点启动后系统会弹一次确认框，选 CardCnt BC 再点「开始直播」\n这一步是 iOS 强制的，App 不能代点；启动后请切回游戏")
                    .font(.caption2)
                    .multilineTextAlignment(.center)
                    .foregroundColor(Color(.tertiaryLabel))
                    .padding(.horizontal, 30)
                    .padding(.top, 10)

                Spacer(minLength: 8)

                // 调试区：默认不显示（Config.debugOverlay = false）
                if Config.debugOverlay { debugPanel }

                // PiP 显示层的宿主视图：displayLayer 必须在视图层级中才会渲染
                PiPHost(host: overlay.hostView)
                    .frame(width: 2, height: 2)
            }
            .padding(.vertical, 12)
        }
        .sheet(isPresented: $showManual) { ManualEntryView(state: state) }
        .onAppear(perform: wire)
    }

    // MARK: - 启动 / 停止

    private func toggle() {
        if overlayOn {
            stopAll()
        } else {
            startAll()
        }
    }

    private func startAll() {
        // 关键：启动前清掉上次关闭时残留的停止标记，
        // 否则新一次广播一启动就读到它、立刻自己停掉（弹"直播已停止"）
        BroadcastControl.clearStopRequest()
        overlay.onStatus = { s in
            DispatchQueue.main.async { overlayStatus = s }
        }
        // 悬浮窗里点快进 = 新开一局（清空错牌重来）
        overlay.onNewRound = {
            state.newGame()
            receiver.reset()
        }
        // v62：用户把悬浮窗关掉（右上角 ×）= 这一局结束 → 录屏一起停
        overlay.onStopped = {
            DispatchQueue.main.async {
                guard overlayOn else { return }      // 自己点「停止」时已经处理过
                overlayOn = false
                overlayStatus = "悬浮窗已关闭，录屏同时结束"
                BroadcastControl.stop()
                // 隔一拍再收尾：在 PiP 的 delegate 回调里直接拆控制器容易打架
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { overlay.stop() }
            }
        }
        overlay.start(state: state)
        overlay.show()
        overlayOn = true
        // 一键拉起系统录屏（代码自动触发隐藏的 BroadcastPicker）
        broadcastTrigger.start()
    }

    private func stopAll() {
        overlayOn = false                    // 先落标志：避免 onStopped 重复进来
        overlay.stop()
        overlay.onStatus = nil
        overlayStatus = "已停止"
        // v62：显式通知扩展结束广播（写文件 + Darwin 通知，双保险）
        BroadcastControl.stop()
    }

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v)（\(b)）"
    }

    /// 把启动/停止回调重新挂一遍（避免重复 onAppear 反复设置）
    private func wire() {
        overlay.onStatus = { s in DispatchQueue.main.async { overlayStatus = s } }
    }

    // MARK: - 调试面板（Config.debugOverlay 打开才显示）

    @ViewBuilder private var debugPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("剩余牌 已见 \(state.seenCount)/\(state.totalCards)")
                .font(.caption).foregroundColor(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 4) {
                ForEach([Deck.joker] + Deck.ranks, id: \.self) { r in
                    VStack(spacing: 1) {
                        Text(r).font(.system(size: 9)).foregroundColor(.secondary)
                        Text("\(state.remaining[r] ?? 0)")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor((state.remaining[r] ?? 0) == 0 ? .red : .primary)
                    }
                }
            }
            ForEach(Seat.allCases, id: \.self) { seat in
                HStack {
                    Text(seat.label).font(.caption)
                    Spacer()
                    Text((state.plays[seat] ?? []).map { $0.rank }.joined(separator: " "))
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            Text("扩展\(receiver.extensionStarted ? "已启动" : "未启动") · \(receiver.framesReceived) 帧 · 手 \(receiver.lastHandCount) 张 · 分 \(String(format: "%.2f", receiver.handBestScore))")
                .font(.system(size: 9)).foregroundColor(.secondary)
            HStack {
                Button("手动记牌") { showManual = true }
                Button("新开一局") { state.newGame(); receiver.reset() }
            }
            .font(.caption)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        .padding(.horizontal, 22)
    }
}

/// 把 OverlayPiPController 的宿主视图挂进 SwiftUI 层级
struct PiPHost: UIViewRepresentable {
    let host: UIView
    func makeUIView(context: Context) -> UIView { host }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 自动拉起录屏：持有 RPSystemBroadcastPickerView 引用，
/// 点「启动」时代码触发其内部按钮，用户只需在系统弹框里点「开始直播」
final class BroadcastTrigger: ObservableObject {
    weak var picker: RPSystemBroadcastPickerView?
    private var fired = false

    func start() {
        // 首次点击时控件可能尚未完成布局，稍等一拍再触发
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let picker = self.picker else { return }
            Self.fire(picker)
        }
    }

    /// 递归找到 picker 内部的 UIControl 并发送 touchUpInside
    private static func fire(_ view: UIView) {
        if let ctrl = view as? UIControl {
            ctrl.sendActions(for: .touchUpInside)
            return
        }
        for sub in view.subviews { fire(sub) }
    }
}

/// RPSystemBroadcastPickerView 的 SwiftUI 包装
struct BroadcastPicker: UIViewRepresentable {
    @ObservedObject var trigger: BroadcastTrigger

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView()
        v.preferredExtension = "com.example.cardcounter.broadcast"
        v.showsMicrophoneButton = false
        trigger.picker = v
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct ManualEntryView: View {
    @ObservedObject var state: GameState
    @Environment(\.dismiss) private var dismiss
    @State private var seat: Seat = .selfPlayer

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Picker("玩家", selection: $seat) {
                    ForEach(Seat.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                    ForEach([Deck.joker] + Deck.ranks, id: \.self) { r in
                        Button(r) {
                            state.manualRemove(r, seat: seat)
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("手动记一张")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
