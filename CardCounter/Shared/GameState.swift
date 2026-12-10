import Foundation
import UIKit

/// 全局记牌状态。按玩家分别记录出牌，剩余牌 = 整副牌 - 所有已见牌。
/// 主线程使用（SwiftUI @ObservableObject）。
final class GameState: ObservableObject {
    @Published var initialHand: [String] = []
    /// v28：最近一次从画面识别到的我方手牌（多重集）。准备/结算界面为空。
    /// 剩余牌用它计算——自己出牌后手牌变少，剩余自动正确减少，不必猜"我方出牌区"。
    @Published var currentHand: [String] = []
    /// v30：手牌锁定。开局识别到可信手牌后锁死，之后每帧识别只用于对局门控，
    /// 不再改动 currentHand —— 避免边缘头像偶发命中导致手牌抖动误认。
    /// 只有点"新局/刷新"（newGame）才解锁重认。
    @Published var handLocked = false
    /// v28：对局门控。只有识别到足够手牌才算"对局进行中"，
    /// 准备/结算画面（没有手牌）识别出的任何"出牌"都是背景纹理误报，一律不记。
    @Published var isInRound = false
    @Published var plays: [Seat: [PlayEvent]] = [
        .partner: [], .left: [], .selfPlayer: [], .right: []
    ]
    @Published var remaining: [String: Int] = Deck.full()
    /// v40：悬浮窗底部的诊断行（帧数/尺寸/手牌张数/分数/出牌命中数）。
    /// 出问题时用户截一张悬浮窗的图，就能立刻分辨是"没收到帧"还是"模板没匹配上"。
    @Published var dbg: String = ""
    /// v54：第二行诊断（手牌补王的槽位白占比 / 出牌各座位分数），塞不进第一行
    @Published var dbg2: String = ""
    /// v49 诊断：录屏帧里的"手牌区"缩略条。认不出手牌时挂上去，
    /// 让用户截一张悬浮窗就能看出"录屏到底有没有把手牌送过来"。
    @Published var handStrip: UIImage?
    @Published var isRecording = false
    /// v68：画面右侧被聊天窗/弹窗挡住（整帧丢弃中）。悬浮窗表头会变成红底提示。
    @Published var overlayBlocked = false
    @Published var lastUpdate: Date?
    /// 牌副数：1 = 54 张（单副），2 = 108 张（两副牌玩法，每点数 8 张、双王各 2 张）
    // 固定 2 副牌（108 张）
    @Published var deckCount = 2 {
        didSet { if deckCount != oldValue { newGame() } }
    }
    var totalCards: Int { 54 * deckCount }

    /// 按副数生成整副牌（统一走 Deck.full，避免又出现单副初始化）
    private func fullDeck() -> [String: Int] {
        return Deck.full(decks: deckCount)
    }

    /// 每个座位当前画面上的牌（签名），用于避免同一手牌停留时重复计数
    private var currentSignature: [Seat: [String]] = [:]
    /// 新签名必须连续稳定 N 帧才认定为真实出牌（识别抖动时签名每帧都变，避免误记）
    private var pendingSignature: [Seat: [String]] = [:]
    private var pendingFrames: [Seat: Int] = [:]
    /// 出牌记录后的冷却时间：出牌画面会停留多帧，冷却期内不再重复计入
    private var cooldownUntil: [Seat: TimeInterval] = [:]
    /// 某座位连续多少帧没有牌，才认为这一手翻篇、清掉"已记录签名"
    /// v53：录屏改成 4 帧/秒后，这个计数按时间算就是 1 秒。同一座位连着出两手同点数的牌
    /// （例如先后各一张 2）时，中间只要空出 1 秒就当成新的一手，不会被去重吞掉。
    private let clearSignatureAfterEmptyFrames = 4
    /// 各座位当前连续空帧数
    private var emptyFrames: [Seat: Int] = [:]
    /// v65：上一次记账实际追加了哪几条，用于"同一张牌被反复读错"时替换而不是追加。
    /// 实测：右家只出了一张 4♦，那张牌的角标分数骑在门槛附近，几帧分别读成 王 / 9 / 4，
    /// 每换一个读法就被当成"又出了一手"追加上去，最后记成 王×2 + 9 + 4，
    /// 剩余牌整排跟着错（王剩 1、9 剩 7）。牌一直摆在那儿没换过，就该以后一次读法为准。
    private var lastPlayEvents: [Seat: [PlayEvent]] = [:]
    /// 上一次记账的时刻。只有在这个窗口内的重读才算"同一张牌的另一个读法"，
    /// 隔得久了就是这家人家真的又出了一手，要追加而不是替换。
    private var lastPlayTime: [Seat: TimeInterval] = [:]
    private let rereadWindow: TimeInterval = 4.0
    /// v66：开局静默期。锁定手牌那一刻，牌其实还在从中央牌堆飞向四家，
    /// 飞行路径正好穿过上/左/右三条出牌带 —— 这些帧会把**飞过去的牌**当成"已经出了"。
    /// 实拍：刚发完牌、四家都还 27 张，面板已经记了右家「王1 + Q1」，剩余 79（应为 81）。
    /// 真出牌不可能发生在发完牌 1.5 秒内（要先理牌），所以这段时间整帧丢弃。
    private var roundStartAt: TimeInterval = 0
    private let armingDelay: TimeInterval = 1.5
    /// v53：4 帧/秒下 2 帧 = 0.5 秒就确认。出牌区已经改成几何法（先数张数再认点数），
    /// 单帧误报率极低，不需要再等 3 帧——等 3 帧正好会漏掉"只停一秒"的快牌。
    private let confirmFrames = 2
    /// v52：4.0 秒太长了 —— 一手牌在桌上停留也就 3 秒左右，冷却期一过下一手已经开始，
    /// 结果整手被吞掉。防重复已经由 currentSignature 负责，冷却只用于压住动画抖动。
    private let cooldown: TimeInterval = 0.8
    /// 2 副牌每个点数总共 8 张；同一座位同一点数绝不可能超过这个数。
    /// 超出的全部是重复计数（画面停留/识别抖动），直接丢弃。
    private let maxPerRankPerSeat = 8
    /// 两副牌玩法：同一点数全场共 8 张，一口气出 8 张同点数（两炸）是合法的，
    /// 只有超过 8 才必是误匹配。（旧值 4 是按单副牌写的，会导致合法两炸被整手丢弃）
    private let maxSameRankInOneHand = 8
    /// v28 牌型校验：两副牌一局中，同一座位单一点数最多 8 张（= 全副牌该点数张数）
    private let deckLimitPerRank = 8
    /// v28：手牌数达到这个门槛才算"对局中"（两帮开局 20+ 张，低于 6 必是准备/结算）
    private let minHandForRound = 6
    /// v49：锁定开局手牌的门槛。发牌动画途中只认出 6~10 张也会"凑够 6 张"，
    /// 旧版就此锁死 → 整局剩余数全是错的。两帮开局固定 27 张，认到 12 张以上才可信。
    private let minHandToLock = 12
    /// v63：**开新局**的手牌门槛。108 张四人平摊，每局开牌固定 27 张，
    /// 而发牌是分两批（13+14）下来的，中途会有一拍停在 13 张上。
    /// 实拍那局就是在这里锁死的：面板剩余 95 张（108-13）、「王」还剩 4 张，
    /// 用户看到的就是「手牌的王没有识别」。所以新局只认接近满手的手牌。
    private let minHandToStartRound = 24
    /// v63：真要在残局中途接管（比如换机、中途开录），张数停在 12~23 张
    /// 连续这么多帧（≈5 秒）也允许开记，免得整局什么都不记。
    private let startRoundFallbackFrames = 20
    private var startRoundFrames = 0
    /// v28：连续多少帧看不到手牌才退出对局。防止单帧识别抖动导致进出对局反复清空状态。
    /// v30：开局连续多少帧看到足够手牌才锁定。3 帧即可，太久会错过开局出牌。
    private let lockHandAfterFrames = 3
    /// v46：锁定后判断"手牌是不是真的没了"（退出对局用），连续 3 次空才退
    private var lowHandFrames = 0
    /// v72：本局我手上**出现过**的点数。一局之内手牌只会变少，绝不会冒出本局从没有过的点数；
    /// 而手牌匹配的假命中都贴着真牌角标（同一个点数），也不会凭空造出新点数。
    private var seenRanks: Set<String> = []
    /// v73：上一帧识别到的手牌张数。判"换了一局"要看**跃变**：
    /// 上一帧还是 0~5 张，这一帧突然 27 张 —— 那是发牌；多认两三张的漂移差值只有个位数。
    private var lastHandCount = 0
    /// v74：本局我的手牌**曾经**去过"几乎没有牌"（≤3 张）。
    /// 这是"这局我打完了"的证据 —— 真发新牌之前，手牌一定会先空掉；
    /// 而多认/少认造成的漂移永远到不了 3 张。
    /// 单看张数跃变还不够：结算页的亮色按钮会被误认成十几张牌，
    /// 于是"上一帧 20 张、这一帧 27 张"跳幅只有 7，跃变判据就不响了（用户实拍仍不刷新）。
    private var selfOut = false
    private var selfOutFrames = 0

    /// v60：这一局还能记几张"王"。
    /// 两副牌一共 4 张王，而我方开局手牌里的王已经先扣掉了。
    /// 出牌区的王没有角标模板，只能靠"白底、但对不上任何点数"来推断，
    /// 偶尔会把结算面板/按钮之类的东西算成一张（用户看到「右家凭空一张王」）。
    /// 用全局 4 张这个硬约束兜住：记满就不再收，剩余数永远不会被算穿。
    private var jokerRoom: Int {
        let mine = (initialHand.isEmpty ? currentHand : initialHand).filter { $0 == Deck.joker }.count
        var used = mine
        for seat in Seat.allCases where seat != .selfPlayer {
            used += (plays[seat] ?? []).filter { $0.rank == Deck.joker }.count
        }
        return max(0, 4 - used)
    }

    func newGame() {
        initialHand = []
        currentHand = []
        handLocked = false
        isInRound = false
        plays = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        remaining = fullDeck()
        currentSignature = [:]
        pendingSignature = [:]
        pendingFrames = [:]
        lastPlayEvents = [:]
        lastPlayTime = [:]
        emptyFrames = [:]
        cooldownUntil = [:]
        lowHandFrames = 0
        seenRanks = []
        lastHandCount = 0
        selfOut = false
        selfOutFrames = 0
        lastUpdate = nil
        handStrip = nil
    }

    /// 开局时设置自己的手牌（从首帧识别得到，或手动校正）
    func setInitialHand(_ raw: [String]) {
        // v50：BJ/SJ 统一归到"王"，不再分大小
        let ranks = Deck.norm(raw)
        initialHand = ranks
        currentHand = ranks
        handLocked = true
        isInRound = ranks.count >= minHandForRound
        recalculate()
    }

    /// v70：结算页出现 —— 这一局**确实**结束了，面板整盘归零，回到"开局前"。
    /// 判据来自画面（四条贯穿屏幕的名次长条），不是"手牌区空了"：
    /// 两帮四人里一个人出完牌后这一局还要接着打，手牌空只是"我打完了"。
    func endRound() {
        newGame()
        roundStartAt = 0
    }

    /// v70：开新一局 —— 清掉上一局的三家出牌与各种待确认状态，手牌解锁重认。
    /// （原来只写在 `if !isInRound` 里，现在"手牌区又出现满手牌"的兜底也要用同一套动作）
    private func armNewRound(_ ranks: [String]) {
        handLocked = false
        initialHand = []
        currentHand = ranks
        plays = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        currentSignature = [:]
        pendingSignature = [:]
        pendingFrames = [:]
        emptyFrames = [:]
        cooldownUntil = [:]
        lastPlayEvents = [:]
        lastPlayTime = [:]
        lowHandFrames = 0
        startRoundFrames = 0
        seenRanks = Set(ranks)
        lastHandCount = ranks.count
        selfOut = false
        selfOutFrames = 0
        isInRound = true
        roundStartAt = Date().timeIntervalSince1970
        recalculate()
    }

    /// v28：每帧更新识别到的当前手牌。
    /// 关键：手牌消失 = 自己出牌，剩余牌自动减少，不再依赖"我方出牌区"模板识别。
    /// v70：手牌消失**不再**退出对局 —— 两帮里出完牌这一局还要接着打，
    /// 退出只由结算页画面判据触发（endRound()）。
    /// v52：stable = 手牌已经连续若干次识别结果完全一致（发牌结束）。
    ///
    /// 旧版只要某帧认出 ≥12 张就锁，而发牌是分批发下来的：
    /// 实测锁在一手 16 张上，后面才发到的 9/8/6/3/5/2/王 就不在 initialHand 里，
    /// 剩余数对这些点数永远停在 8 —— 用户看到的就是"这些点数根本认不出来"。
    /// 现在必须等张数稳定下来再锁。
    func updateCurrentHand(_ raw: [String], stable: Bool = true) {
        let ranks = Deck.norm(raw)
        let canLock = ranks.count >= minHandToLock
        // v73：跃变量要在本帧覆盖之前算
        let prevHandCount = lastHandCount
        lastHandCount = ranks.count
        // v74：手牌"几乎为空"连续 2 帧 → 记下"这局我打完了"。放在所有早退之前，
        // 因为手牌全空时 ranks 是空数组，下面第一句 if 就会 return。
        if ranks.count <= 3 {
            selfOutFrames += 1
            if selfOutFrames >= 2 { selfOut = true }
        } else {
            selfOutFrames = 0
        }

        // v30 核心：手牌只在开局锁定一次。
        // 锁定后每帧识别仍继续（只为辨认"是不是换了一局"：手牌区重新出现满手牌），
        // 但绝不再改动 currentHand —— 边缘头像偶发命中导致的多认一张，不会再让剩余牌抖动。
        // 自己出的牌不再靠"手牌变少"扣减，而是和 cardRecorder 一样隐含在开局扣手里。
        if handLocked {
            // v70：手牌区空**不再**当作"这一局结束"。
            // 两帮是四人两帮，一个人把牌出完，这一局还要接着打（队友/对手还在出），
            // 而"手牌打空"恰恰就是出完牌之后的正常状态 —— v69 拿它当退局判据，
            // 用户刚出完最后两张、倒计时还剩 19 秒，面板就整盘归零了（实拍 T22）。
            // 退局改由画面判据驱动：结算页（四条贯穿屏幕的名次长条）出现 → endRound()。
            if ranks.isEmpty {
                // 画面里还有牌、只是这一帧没认出来（方向/翻转错、手指挡住）—— 什么都不做
                return
            }
            // 本局已经打了多久（秒）。开局静默期/早期补全都用它做门外。
            let roundAge = roundStartAt > 0 ? Date().timeIntervalSince1970 - roundStartAt : 999

            // v72：**开局头几秒补全手牌**（这条是 v72 的主要修法）。
            // 发牌分两批下，锁早了就会少算两三张，整局「剩余」跟着永久偏
            // （用户 v72 那局实拍：面板 王=4 而手上明明有 1 张王、4=7 而手上是 2 张 4，
            //  即锁定在 24 张上，真手牌 26 张）。这时画面里还没人出过牌，
            // 所以"来了一手更大的"只可能是后发的牌 —— 直接换掉，**不重开一局、
            // 不清出牌、不重启静默期**。
            //
            // 旧版走的是下面那条兜底（≥24 张就 armNewRound），于是开局这几秒反复重开：
            // 每重开一次清一次出牌 + 重启 1.5s 静默期，再锁一次又清一次
            //（用户："开牌能识别手牌，然后刷新重置了"→"又刷新，出牌不能识别了"）。
            let noPlaysYet = plays.values.allSatisfy { $0.isEmpty }
            if isInRound, roundAge <= 10, noPlaysYet,
               ranks.count > initialHand.count, ranks.count <= 27 {
                initialHand = ranks
                currentHand = ranks
                seenRanks.formUnion(ranks)
                recalculate()
                return
            }

            // v70 兜底：手牌区又出现"接近满手"的一手牌（≥24 张）= 新一局已经发完牌。
            // 结算页一闪而过没抓到、或者结算后秒点"继续"，靠这条把上一局清干净重开。
            //
            // v71/v72：光看张数会被骗死 —— 每局开牌本来就是 26~27 张，而手牌锁在 24 张时
            // 后两张一露头就变成"≥24 的新一手"，于是开局那几秒每 3 帧重开一次，
            // 三家出牌永远被清空（面板上/左/右三行全空，只剩手牌扣减）。
            //
            // v73：判据换成**跃变**（用户实拍：结算页点"继续"按得快，面板挂着上一局的数字
            // 一直到新一局发完牌都不刷新）。原来要求"手牌区先空 6 帧 + 本局已打 30 秒"，
            // 点得快时结算页可能只被采到 0~1 帧，空帧数永远到不了 6，兜底一次都不触发。
            // 现在只看：上一帧还是 0~11 张，这一帧突然 ≥24 张 —— 只有真发牌才有这么大的跳幅
            //（多认/少认的漂移只有 2~4 张，v71 那局恒 25 张的跳幅是 0）。
            let freshRanks = Set(ranks).subtracting(seenRanks)
            let jump = ranks.count - prevHandCount
            if ranks.count >= minHandToStartRound, (jump >= 12 || selfOut),
               roundAge >= 10, freshRanks.count >= 1 {
                // 当场重开，不再等第二帧：跃变本身就是"发牌"的独占特征
                //（假命中凑不出 24 张、多认漂移只有 2~4 张），
                // 而等第二帧时上一帧的张数已被覆盖、jump 归零，反而永远等不到。
                armNewRound(ranks)
                return
            }
            if !isInRound {
                // v52：上一局打完（手牌清空已退出对局），现在又看到一手牌 = 新一局开牌。
                // 必须解锁重认 —— 旧代码只有手动点"新局"才 handLocked = false，
                // 于是从第二局开始 initialHand 一直是上一局的手牌，
                // "剩余"整局都建立在别人的手牌上，用户看到的就是某些点数永远不减。
                // v58：还得是"真的一手牌"才认。残局剩 5 张被当成新局，整盘记录就全毁了。
                // v63：而且必须是**接近满手**（>=24）。发牌分两批，13 张那一拍
                // 旧代码照样开记，整局剩余就全错（实拍：剩余 95、王剩 4）。
                // 张数停在 12~23 连续 20 帧（≈5 秒）才当作"中途接手"放行。
                guard canLock else { startRoundFrames = 0; return }
                if ranks.count >= minHandToStartRound {
                    startRoundFrames = 0
                } else {
                    startRoundFrames += 1
                    guard startRoundFrames >= startRoundFallbackFrames else { return }
                }
                armNewRound(ranks)
                return
            }
            return
        }

        // 未锁定：等手牌张数稳定下来（连续几次识别结果一致）才锁定，
        // 避免发牌动画中途锁一手残牌，也避免结算界面一两帧误命中就锁死
        if canLock && stable {
            lowHandFrames += 1
            if lowHandFrames >= lockHandAfterFrames {
                // v72：**只有真换了一局**才清三家出牌、才重启开局静默期。
                // 旧版每次锁手牌都清一遍 —— 而 armNewRound 会把 handLocked 置回 false，
                // 于是"重开一局"之后必然再锁一次、把刚记的出牌又清一遍，
                // 两次 1.5s 静默期叠起来三秒不记牌
                //（用户："又刷新，识别了手牌出牌不能识别了"）。
                let freshRound = !isInRound
                if freshRound {
                    plays = [.partner: [], .left: [], .selfPlayer: [], .right: []]
                    currentSignature = [:]
                    lastPlayEvents = [:]
                    lastPlayTime = [:]
                    pendingSignature = [:]
                    pendingFrames = [:]
                    emptyFrames = [:]
                    cooldownUntil = [:]
                    roundStartAt = Date().timeIntervalSince1970
                }
                currentHand = ranks
                initialHand = ranks
                seenRanks = Set(ranks)
                handLocked = true
                isInRound = true
                lowHandFrames = 0
                recalculate()
            }
        } else {
            lowHandFrames = 0
        }
    }

    /// v52：多重集包含 —— a 里含 b 的每一种点数、且张数只多不少。
    /// 用来判断"同一手牌这次认到的张数比上次多"（叠牌第二张刚露出来）。
    private func isSuperset(_ a: [String], _ b: [String]) -> Bool {
        guard !b.isEmpty else { return false }
        var need: [String: Int] = [:]
        for r in b { need[r, default: 0] += 1 }
        for r in a {
            if let v = need[r], v > 0 { need[r] = v - 1 }
        }
        return need.values.allSatisfy { $0 == 0 }
    }

    /// v28 牌型校验：一手合法牌必须满足
    ///  - 张数 1...20（两副牌一次出 20 张已极端）
    ///  - 同一点数不超过 8（整副牌该点数的总张数）
    ///  - 王只能单出/对王（大王小王各 2 张，最多 4 张一起出）
    /// 明显不合法的整手丢弃，避免牌背纹理导致的乱记。
    private func isPlausiblePlay(_ ranks: [String]) -> Bool {
        guard !ranks.isEmpty, ranks.count <= 20 else { return false }
        var perRank: [String: Int] = [:]
        for r in ranks { perRank[r, default: 0] += 1 }
        return perRank.values.allSatisfy { $0 <= deckLimitPerRank }
    }

    /// v31 边沿触发记账：出牌区帧间差异从 0 跳变时调用。
    /// 与 ingest 的区别——不需要"3 帧确认 + 4 秒冷却"，因为差分本身已经是边沿：
    /// 静止期差异精确为 0，只有画面真变了才触发一次。仍保留去重、牌型校验、硬上限兜底。
    func ingestEdge(seat: Seat, ranks: [String], confidence: Float = 0, time: TimeInterval) {
        guard isInRound else { return }
        // v44：同样保留张数（对子/三张不能被去重成一张）
        let sig = Deck.norm(ranks).sorted()
        guard !sig.isEmpty else { return }
        guard isPlausiblePlay(sig) else { return }
        // 同一手牌停留期间画面静止、不产生差分，自然不会重复触发；
        // 这里再挡一次同签名，防止动画抖动导致的连击。
        guard sig != currentSignature[seat] else { return }

        var recorded = 0
        for r in sig {
            let already = plays[seat, default: []].reduce(0) { $0 + ($1.rank == r ? 1 : 0) }
            guard already < maxPerRankPerSeat else { continue }
            if r == Deck.joker && jokerRoom <= 0 { continue }   // v60：王记满 4 张为止
            plays[seat, default: []].append(
                PlayEvent(time: time, rank: r, confidence: confidence, seat: seat)
            )
            recorded += 1
        }
        if recorded > 0 {
            currentSignature[seat] = sig
            pendingSignature[seat] = nil
            pendingFrames[seat] = 0
            cooldownUntil[seat] = time + 1.5   // 短冷却：只防动画期间连跳，不再靠它防重复
            lastUpdate = Date()
            recalculate()
        }
    }

    /// 手动扣掉一张牌（识别错误时的兜底）。
    /// v48：我方不进 plays（会和 initialHand 双扣），直接改开局手牌。
    func manualRemove(_ rawRank: String, seat: Seat = .selfPlayer) {
        let rank = Deck.norm(rawRank)
        if seat == .selfPlayer {
            if let i = initialHand.firstIndex(of: rank) {
                initialHand.remove(at: i)
            } else if let i = currentHand.firstIndex(of: rank) {
                currentHand.remove(at: i)
            }
            recalculate()
            return
        }
        plays[seat, default: []].append(
            PlayEvent(time: Date().timeIntervalSince1970, rank: rank, confidence: 1, seat: seat)
        )
        recalculate()
    }

    /// 撤销某座位最后一次出牌
    func undoLast(seat: Seat) {
        guard var list = plays[seat], !list.isEmpty else { return }
        list.removeLast()
        plays[seat] = list
        recalculate()
    }

    /// 输入一帧里各座位打出的牌。
    /// 抗抖动：新签名要连续 confirmFrames 帧稳定、且不在冷却期内，才记为新的一手。
    func ingest(framePlays: [Seat: [String]], confidence: [Seat: Float] = [:], time: TimeInterval) {
        // v28 对局门控：没识别到手牌（准备界面/结算界面/切出游戏）时，
        // 出牌区里的一切命中都是背景/牌背纹理误报，整帧丢弃。
        guard isInRound else { return }
        // v66：开局静默期 —— 刚锁手牌那 1.5 秒里牌还在飞，飞过去的牌不算"出了"。
        guard time - roundStartAt >= armingDelay else { return }
        for seat in Seat.allCases {
            // v44：一手牌里的张数必须保留！旧代码用 Set 去重，出一对 2 只记 1 张、
            // 出三个 7 只记 1 张 —— 这是"出牌漏很多"的主因（比识别漏更致命）。
            // 同一张牌被模板重复命中由匹配端的 NMS(minDX) 负责，这里不再去重。
            let sig = Deck.norm(framePlays[seat] ?? []).sorted()

            if sig.isEmpty {
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                // v65：画面上这张牌已经没了 —— 这一手翻篇，下一次记账就是新的一手
                lastPlayEvents[seat] = nil
                lastPlayTime[seat] = nil
                // 某座位连续若干帧都没牌 = 这一手已经翻篇，清掉"已记录签名"。
                // 否则同一座位再出一手同点数的牌（例如先后各出一张 2）会被当成重复而漏记。
                let e = (emptyFrames[seat] ?? 0) + 1
                emptyFrames[seat] = e
                if e >= clearSignatureAfterEmptyFrames { currentSignature[seat] = nil }
                continue
            }
            emptyFrames[seat] = 0
            // 牌型校验：一手同点数最多 8 张（两副牌该点数总量），超了必是误匹配
            var perRank: [String: Int] = [:]
            for r in sig { perRank[r, default: 0] += 1 }
            guard perRank.values.allSatisfy({ $0 <= maxSameRankInOneHand }) else {
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                continue
            }
            // v28 牌型校验：明显不合法的一手整手丢弃
            guard isPlausiblePlay(sig) else {
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                continue
            }
            // v52：把"这一手已经记到哪"同时看 pending 和 currentSignature。
            // 叠牌时第二张时中时不中，签名会在 [2] / [2,2] 之间抖：
            // 旧逻辑要求连续 3 帧完全一致，抖一次就永远确认不了，整手丢掉
            // （用户报的"出 2 张只记 1 张、三张五张全不记"就是这么来的）。
            // 现在只要新签名包含旧签名（同点数只多不少），就当成同一手又露出来一张，直接记。
            let base = pendingSignature[seat] ?? currentSignature[seat]
            let growing = base.map { isSuperset(sig, $0) } ?? false
            // v65：这一次读法跟上一次记账是"同一张牌的另一个答案"吗？
            // 条件是：牌一直没被换掉（中间没有空帧 → lastPlayEvents 还在）、
            // 而且两次相隔不超过 rereadWindow。是的话就走替换，不追加。
            let recent = time - (lastPlayTime[seat] ?? -999) <= rereadWindow
            let reread = recent && !(lastPlayEvents[seat]?.isEmpty ?? true)
            // 冷却期内：只跟踪签名，不记牌（出牌画面会停留多帧）；但"张数变多"必须放行，
            // 否则第二张在冷却期里露出来就永久丢了。
            // v65：替换重读也放行 —— 替换不会让计数变多，只会让读法收敛到最新的那一帧。
            guard time >= (cooldownUntil[seat] ?? 0) || growing || reread else { continue }
            // 已是当前记录过的签名：不再记
            guard sig != currentSignature[seat] else { continue }

            if sig == pendingSignature[seat] {
                pendingFrames[seat, default: 0] += 1
            } else if growing, pendingSignature[seat] != nil || currentSignature[seat] != nil {
                // 张数变多：这一手还没记全，直接算作确认
                pendingSignature[seat] = sig
                pendingFrames[seat] = confirmFrames
            } else {
                pendingSignature[seat] = sig
                pendingFrames[seat] = 1
            }
            if (pendingFrames[seat] ?? 0) >= confirmFrames {
                let sig = pendingSignature[seat] ?? sig
                // v65：牌没换过（中间没有空帧）却又读出一个不同的结果 —— 这是同一张牌被重读，
                // 先撤掉上一次记的那几条，再用这次的读法重记。不这么做，一张 4♦ 会被记成
                // 王×2 + 9 + 4 四张牌。牌确实换过时（中间闪过空帧）上面已把记录清空，是追加。
                if reread, let prev = lastPlayEvents[seat], !prev.isEmpty,
                   let n = plays[seat]?.count, n >= prev.count {
                    plays[seat]?.removeLast(prev.count)
                }
                // 硬上限：每座位每点数最多 8 张（2 副牌的全部）。
                // 出牌画面停留时签名抖动会反复触发记账，没有上限就会记出 40 张这种荒谬值。
                var recorded = 0
                var fresh: [PlayEvent] = []
                for r in sig {
                    let already = plays[seat, default: []].reduce(0) { $0 + ($1.rank == r ? 1 : 0) }
                    guard already < maxPerRankPerSeat else { continue }
                    // v60：王只有 4 张，记满就丢（推测出来的王最容易多记）
                    if r == Deck.joker && jokerRoom <= 0 { continue }
                    let ev = PlayEvent(time: time, rank: r,
                                       confidence: confidence[seat] ?? 0, seat: seat)
                    plays[seat, default: []].append(ev)
                    fresh.append(ev)
                    recorded += 1
                }
                lastPlayEvents[seat] = fresh
                lastPlayTime[seat] = time
                currentSignature[seat] = recorded > 0 ? sig : []
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                cooldownUntil[seat] = time + cooldown
            }
        }
        lastUpdate = Date()
        recalculate()
    }

    /// 剩余 = 整副牌 - 开局手牌 - 三家出过的牌
    ///
    /// v48：剩余 = 整副 - 我的开局手牌（initialHand） - 上/左/右三家出的牌。
    /// 我方出牌不进 plays —— initialHand 本身就已经是"我还没出的牌"，
    /// 再记一遍就是双扣（v47 里 J 剩 4+2 张却显示 0 就是这么来的）。
    func recalculate() {
        var seen = fullDeck()
        func consume(_ r: String) {
            if seen[r, default: 0] > 0 { seen[r, default: 0] -= 1 }
        }
        for r in (initialHand.isEmpty ? currentHand : initialHand) { consume(r) }
        // 我方不出现在 plays 里：initialHand 就是"我还没出的全部牌"。
        // 再把 selfPlayer 的 plays 扣一遍就是双扣（v46~v47 剩余数偏少的根因）。
        for seat in Seat.allCases where seat != .selfPlayer {
            for e in plays[seat] ?? [] { consume(e.rank) }
        }
        remaining = seen
    }

    /// 某座位每个点数已经出了几张（悬浮窗按点数横排显示用）
    func playedCounts(seat: Seat) -> [String: Int] {
        var m: [String: Int] = [:]
        for e in plays[seat] ?? [] { m[e.rank, default: 0] += 1 }
        return m
    }

    var seenCount: Int {
        let all = plays.values.reduce(0) { $0 + $1.count }
        return currentHand.count + all
    }
}
