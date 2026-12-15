import Foundation
import UIKit

/// 牌面识别：三份模板（手牌 / 出牌 / 大小王），每份都是 24x24 角标。
///
/// 算法核心与 OpenCV 的 TM_CCOEFF_NORMED 等价：灰度 -> 缩放到模板网格
/// -> 零均值单位方差 -> 逐窗归一化互相关。
///
/// v41（算力重做）：之前一帧要算 5 亿次乘加，真机单帧好几秒，帧却每 0.5 秒来一张，
/// 识别队列永远堵死 —— 表现就是"啥都不会读取"。
/// 参考 Android 版 cardRecorder 的做法（OpenCV matchTemplate + pyrDown + 只截小块），
/// 这里用同样的思路重写：
///
///  1. **金字塔粗筛**：每个窗口先缩成 6x6（16 次块和，走积分图），只跟 13 个 6x6 模板
///     算 36 次乘加，分数够高才用 24x24 精算。窗口级成本从 13x576 降到约 500。
///  2. **粗候选聚类**：把相邻的粗命中合并成一个簇，每簇只做一次 ±2 格 × top3 点数精算，
///     候选数从几千降到几十。
///  3. **局部均值/方差走积分图**：O(1) 拿到窗口的 sum / sumSq，24x24 内循环只剩一次乘加。
///  4. **搜索带收窄**：手牌角标只出现在一条横带上（实测 24 张全部同一 y），
///     出牌区去掉了下方永远不会有牌的一段。
///  5. **差分只看白卡**：倒计时数字、头像动画都在深色底上，按"白底区域"比较后它们不再
///     触发重扫 —— 否则每帧都在重算，事件驱动形同虚设。
///
/// 实测（离线复现用户实机帧）：手牌 24/24、出牌 3♥0.952 / 7♥0.909，
/// 乘加从 527M 降到约 14M（30 倍）。
final class CardRecognizer {

    // MARK: - 模板

    /// 同一批点数的两个尺度：24x24 精匹配、6x6 粗筛。扁平存储避免嵌套数组的开销。
    ///
    /// v44：另存一份「掩膜版」——只保留第 2..19 列（数字本身），把它们重新归一化，
    /// 其余列清零。桌面上的牌是叠着摆的，除最右边那张，每张只露出约 19px 的窄条，
    /// 整窗模板（数字+花色）去比必然对不齐；只比数字列就稳得多。
    private struct TemplateSet {
        let ranks: [String]
        let full: [Float]        // ranks.count * 576
        let coarse: [Float]      // ranks.count * 36
        let masked: [Float]      // ranks.count * 576（仅 2..18 列非零，且按这 384 像素归一化）
        let coarseMasked: [Float] // ranks.count * 36（掩膜区域按 3x4 块平均）
        /// v53：更窄的掩膜（只 2..16 列 = 14 列 ≈ 16px）。
        /// 叠牌时被压住的牌只露出一个牌距（实测 19px），28px 窗口里右半边是下一张牌的牌面，
        /// 只有最左边这一窄条一定是"自己的数字"。给一个 13 列版本做双保险：
        /// 露得少的两者都能过阈值，露得多的用宽模板分更高，取 max 即可。
        let maskedN: [Float]
        var count: Int { ranks.count }

        static let empty = TemplateSet(ranks: [], full: [], coarse: [],
                                       masked: [], coarseMasked: [], maskedN: [])

        static func build(_ dict: [String: [Float]]) -> TemplateSet {
            // 必须按 key 排序后再扁平化：match 里用「数组下标 × 576」定位模板，
            // 下标和 ranks 一旦错位，认出来的点数会整体串位
            let keys = dict.keys.sorted()
            var used: [String] = []
            var full = [Float]()
            var coarse = [Float]()
            var masked = [Float]()
            var coarseMasked = [Float]()
            var maskedN = [Float]()
            full.reserveCapacity(keys.count * 576)
            coarse.reserveCapacity(keys.count * 36)
            masked.reserveCapacity(keys.count * 576)
            coarseMasked.reserveCapacity(keys.count * 36)
            maskedN.reserveCapacity(keys.count * 576)
            for k in keys {
                guard let t = dict[k], t.count == 576 else { continue }
                // v48：允许一个点数带多份模板（相位不同）。key 写成 "10|2"，
                // 上半段才是真实点数名 —— 桌面上两张同点数牌的字形相位差 4~6px 就能让
                // NCC 从 0.95 掉到 0.6，单模板永远只认得出其中一张。
                let rankName = k.split(separator: "|").first.map(String.init) ?? k
                used.append(rankName)
                full.append(contentsOf: t)
                coarse.append(contentsOf: pool6(t))
                masked.append(contentsOf: maskedNorm(t, 2, 18))
                coarseMasked.append(contentsOf: pool6Masked(t))
                maskedN.append(contentsOf: maskedNorm(t, 2, 16))
            }
            return TemplateSet(ranks: used, full: full, coarse: coarse,
                               masked: masked, coarseMasked: coarseMasked, maskedN: maskedN)
        }

        /// 只对第 c0..<c1 列（共 (c1-c0) × 24 像素）做零均值单位方差，其余置 0。
        /// 这样精算时只需要在这些像素上算 cross，就等价于「只比数字」的 NCC。
        ///
        /// v50：从 2..20 收到 2..18。28px 的窗口里，叠牌只露出约 19px，
        /// 原来的 18 列（≈21px）把下一张牌的牌缝也算了进去，所以"被压住的牌"最高只能到
        /// 0.77~0.81，正好压在 0.75 阈值上——这就是"叠 4 张只认出 3 张"的根因。
        /// 收窄后同一批牌实测：0.78 -> 0.89（4 张 9 全部 0.894~0.906），
        /// 而整张全露的那张仍保持 0.91，跨点数的误检（把 9 认成 10 / 4）同时消失。
        private static func maskedNorm(_ t: [Float], _ c0: Int, _ c1: Int) -> [Float] {
            let n = Float((c1 - c0) * 24)
            var out = [Float](repeating: 0, count: 576)
            var sum: Float = 0
            for j in 0..<24 {
                for i in c0..<c1 { sum += t[j * 24 + i] }
            }
            let mean = sum / n
            var acc: Float = 0
            for j in 0..<24 {
                for i in c0..<c1 {
                    let d = t[j * 24 + i] - mean
                    acc += d * d
                }
            }
            let sd = sqrt(acc / n) + 1e-6
            for j in 0..<24 {
                for i in c0..<c1 { out[j * 24 + i] = (t[j * 24 + i] - mean) / sd }
            }
            return out
        }

        /// 掩膜区域的 6x6 缩略：列 2..19 每 3 列一块、行每 4 行一块，再归一化。
        private static func pool6Masked(_ t: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: 36)
            for j in 0..<6 {
                for i in 0..<6 {
                    var s: Float = 0
                    for y in 0..<4 {
                        let row = (j * 4 + y) * 24 + 2 + i * 3
                        for x in 0..<3 { s += t[row + x] }
                    }
                    out[j * 6 + i] = s / 12
                }
            }
            var mean: Float = 0
            for v in out { mean += v }
            mean /= 36
            var acc: Float = 0
            for v in out { acc += (v - mean) * (v - mean) }
            let sd = sqrt(acc / 36) + 1e-6
            for i in 0..<36 { out[i] = (out[i] - mean) / sd }
            return out
        }

        /// 24x24 -> 6x6 块平均，再零均值单位方差。
        /// 窗口侧同样先做 4x4 块和再归一化，两边尺度一致，粗筛分数才有意义。
        private static func pool6(_ t: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: 36)
            t.withUnsafeBufferPointer { p in
                guard let b = p.baseAddress else { return }
                for j in 0..<6 {
                    for i in 0..<6 {
                        var s: Float = 0
                        for y in 0..<4 {
                            let row = (j * 4 + y) * 24 + i * 4
                            for x in 0..<4 { s += b[row + x] }
                        }
                        out[j * 6 + i] = s * 0.0625      // /16
                    }
                }
            }
            var mean: Float = 0
            for v in out { mean += v }
            mean /= 36
            var acc: Float = 0
            for v in out { acc += (v - mean) * (v - mean) }
            let sd = sqrt(acc / 36) + 1e-6
            for i in 0..<36 { out[i] = (out[i] - mean) / sd }
            return out
        }
    }

    private let hand = TemplateSet.build(CardRecognizer.load("hand_templates"))
    /// v63：手牌里只含王的模板（"王" 彩绘 / "王|2" 线稿），给「王的补扫」用
    private let handJoker = TemplateSet.build(
        CardRecognizer.load("hand_templates").filter { $0.key.hasPrefix(Deck.joker) })
    private let played = TemplateSet.build(CardRecognizer.load("played_templates"))
    /// v63：出牌区王的角标单独一份文件（竖排 JOKER 贴着牌沿）。
    /// 不并进 played_templates：那份模板每一份都要参与"逐张认点数"的内循环，
    /// 多塞几张近似王模板只会把点数阈值搅乱；王反正也过不了几何关卡，走单独通道。
    private let playedJoker = TemplateSet.build(CardRecognizer.load("played_joker_templates"))
    /// v63：不含王的出牌模板 —— 王判据里"这个位置不是任何一个点数"要用它
    private let playedNumeric = TemplateSet.build(
        CardRecognizer.load("played_templates").filter { !$0.key.hasPrefix(Deck.joker) })

    /// 诊断：最近一次 match 扫到的全局最高分
    private(set) var lastBestScore: Float = 0
    /// 诊断：最近一次手牌匹配的最高分（王那次匹配会覆盖 lastBestScore，单独留一份）
    private(set) var lastHandBest: Float = 0
    /// 诊断：最近一次出牌识别命中数
    private(set) var lastPlayCount = 0
    /// v54 诊断：每个出牌位的平均 NCC（0 = 这个位没牌）。用来看"认错点数"是不是分数不够。
    private(set) var lastPlayScore: [Seat: Float] = [:]
    /// v69 诊断：簇宽反解出的槽位数（这张截图上是几张牌）。出牌被记成"多了/少了"时，
    /// 一眼就能分清是**数错张数**（slot=2）还是**同一手被记了两次**（slot=1 却记了 2 条）。
    private(set) var lastPlaySlots: [Seat: Int] = [:]
    /// v54 诊断：出牌区最终采用的方向
    private(set) var lastPlayFlip = "?"
    /// v54 诊断：手牌里数字牌 / 王的张数（总张数 = 两者之和）
    private(set) var lastHandNumeric = 0
    private(set) var lastHandJokers = 0
    /// v57 诊断：其中由「王角标模板」直接认出来的张数（其余是点阵兜底补的）
    private(set) var lastTemplJokers = 0
    /// v54 诊断：补王时往左走的 4 个槽位的顶部白占比（停在哪个槽一眼可见）
    private(set) var lastJokerWalk: [Float] = []

    /// v56：帧的方向判定变了（0° / ±90° / 180° 互换）时调用。
    /// 之前锁下来的"像素要不要翻转""牌面尺度"都是**在那个方向上**测出来的，
    /// 方向一变就全部作废；否则新方向的头几帧会沿用旧方向的结论继续错。
    func invalidateOrientation() {
        vFlipDecided = nil
        scaleLocked = nil
        flipTag = "?"
        badHandFrames = 0
        lastPlayFlip = "?"
    }

    /// 实测的像素方向：true = 需要补偿翻转，nil = 还没测出来。
    /// 第一次认手牌时两个方向都试一遍，选中的缓存下来，之后只跑一遍。
    private var vFlipDecided: Bool?
    /// 诊断：给悬浮窗看的当前方向（"F1" / "F0" / "?"）
    private(set) var flipTag = "?"
    /// v49：实测的牌面尺度（1.0 = 按 1334x750 原生标定）。
    /// 采集链路一旦出现缩放（换机型 / 录屏分辨率变化 / 竖帧旋转），窗口大小就会差 10%~20%，
    /// NCC 会从 0.98 掉到 0.55 左右且一张都命中不了 —— 这时按 ±11% / ±20% 重跑一遍即可救回。
    private(set) var scaleLocked: Float?
    /// 诊断：最近一次认手牌用的尺度
    private(set) var lastHandScale: Float = 1.0
    /// 诊断：最近一次认手牌用的 ROI（悬浮窗画"手牌区缩略条"用）—— 基准 1334x750 像素坐标
    private(set) var lastHandROI = CGRect(x: 0.075 * 1334, y: 0.636 * 750, width: 0.915 * 1334, height: 0.112 * 750)
    /// 连续多少帧认不出手牌了（用来决定"清掉方向和尺度缓存"）
    private var badHandFrames = 0
    /// 手牌张数达到这个数才认为"真的认出来了"（两帮开局 27 张，发牌动画中途会只认出 6~10 张）
    private let solidHandCount = 12

    // MARK: - 区域

    /// v75：**自适应坐标映射**（基准 1334x750 画面 → 当前帧像素）。
    ///
    /// 换机型之所以会"全部认不出"：下面所有 ROI、出牌带、模板窗口都是按 1334x750 标定的
    /// 绝对像素，旧代码一律乘 `W/1334`。19.5:9 的机器上帧是 2556x1179，`W/1334 = 1.916`
    /// 而高度实际只放大 `1179/750 = 1.572` —— 纵向坐标被多放大 22%，手牌带直接掉到牌面外。
    ///
    /// 游戏画面是 16:9、**高度撑满、水平居中**（两侧黑边，不拉伸），所以：
    ///   缩放 `k = H/750`；横向以屏幕中线为锚 `x' = W/2 + (x-667)·k`；纵向 `y' = y·k`。
    /// 在 1334x750 的机器上 k=1、W/2=667：`x' = x、y' = y`，**逐像素恒等** ——
    /// 已标定的一切行为一点不变；只有别的宽高比才真正生效。
    @inline(__always)
    static func fit(_ r: CGRect, W: CGFloat, H: CGFloat) -> CGRect {
        let k = H / 750.0
        return CGRect(x: W / 2 + (r.minX - 667) * k, y: r.minY * k,
                      width: r.width * k, height: r.height * k)
    }

    /// 手牌区（差分 + 兜底全扫用）—— 基准 1334x750 的像素坐标（原 0.075/0.622/0.915/0.312 分数）
    private let handRegion = CGRect(x: 0.075 * 1334, y: 0.622 * 750, width: 0.915 * 1334, height: 0.312 * 750)
    /// v41：手牌角标横带。实测一副 24 张牌的点数角标全部落在同一条 ~0.10 高的带上，
    /// 原来在 0.31 高的范围内扫，八成窗口是永远不可能有角标的牌面/桌面。
    /// 上边界留到 0.636 是为了兜住"选中的牌会往上弹"那一下。
    private let handBand = CGRect(x: 0.075 * 1334, y: 0.636 * 750, width: 0.915 * 1334, height: 0.112 * 750)
    /// v41：出牌区。用户红框的 y 到 0.625，但下半部分（0.48 以下）从来没出现过牌，
    /// 纯属白扫；收窄后面积少三成。
    private let tableRegion = CGRect(x: 0.187 * 1334, y: 0.178 * 750, width: 0.625 * 1334, height: 0.320 * 750)

    /// 差分基准（只在白底区域上比，见 diffRatio）
    private var prevHandGrid: [Float]?
    private var prevTableGrid: [Float]?

    // MARK: - 加载

    private static func load(_ name: String) -> [String: [Float]] {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        // JSON 里模板可能是嵌套数组（24 行 × 24 列）或扁平数组（576 个数），两种都兼容
        var out: [String: [Float]] = [:]
        for (key, value) in obj {
            var arr: [Float]?
            if let flat = value as? [Double] {
                arr = flat.map(Float.init)
            } else if let rows = value as? [[Double]] {
                arr = rows.flatMap { $0.map(Float.init) }
            }
            guard let a = arr, a.count == 576 else { continue }
            let mean = a.reduce(0, +) / Float(a.count)
            let std = sqrt(a.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(a.count)) + 1e-6
            out[key] = a.map { ($0 - mean) / std }
        }
        return out
    }

    /// 诊断：已加载的手牌模板个数（0 = JSON 没加载成功）
    var templateCount: Int { hand.count }

    // MARK: - 变化检测（每帧只跑这个）

    /// 手牌区 / 桌面出牌区的变化比例（0...1）。
    /// v41：只在"白卡"格子上比较。倒计时数字、头像、飘分动画都在深色底上，
    /// 老实现把它们的变化也算进去，于是出牌区每帧都被判为"变了"，模板匹配从未停过。
    func sceneChanged(in image: UIImage) -> (hand: Float, table: Float) {
        guard let cg = image.cgImage else { return (1, 1) }
        let h = diffRatio(cg, roi: handRegion, w: 128, h: 26, prev: &prevHandGrid)
        let t = diffRatio(cg, roi: tableRegion, w: 96, h: 40, prev: &prevTableGrid)
        return (h, t)
    }

    func resetDiffs() {
        prevHandGrid = nil
        prevTableGrid = nil
    }

    /// 白底区域上的帧间变化比例。`total` 只数「这一帧或上一帧是白卡」的格子，
    /// 深色底上的 UI 动画因此完全不参与。
    private func diffRatio(_ cg: CGImage, roi: CGRect,
                           w: Int, h: Int, prev: inout [Float]?) -> Float {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = Self.fit(roi, W: W, H: H)
        guard let crop = cg.cropping(to: px),
              let g = rawGray(crop, width: w, height: h) else { return 1 }
        let old = prev
        prev = g
        guard let p = old, p.count == g.count else { return 1 }   // 首帧：当作有变化
        var changed = 0
        var total = 0
        for i in 0..<g.count {
            // 0.62 与白卡判定的阈值一致：>= 它是纸牌白底，下面是桌面/牌背/背景
            guard g[i] > 0.62 || p[i] > 0.62 else { continue }
            total += 1
            if abs(g[i] - p[i]) > 0.16 { changed += 1 }
        }
        guard total > 8 else { return 0 }
        return Float(changed) / Float(total)
    }

    // MARK: - 对外接口

    /// 识别底部手牌（开局用），返回点数数组（左到右）
    ///
    /// v49 重写选优逻辑。旧版是「谁先凑够 6 张就用谁」就 break：
    ///  1. 发牌动画到一半时也能凑够 6 张 → 锁在一手残缺的牌上，整局剩余全错；
    ///  2. 方向翻转错了时，8/10/9 这种近似轴对称的字形照样能凑到 6 张 → 锁在错误方向上，
    ///     之后每帧都只跑那个错误方向，再也回不来（悬浮窗上是 F1 + 手6）。
    ///     （实测这份牌面：正确方向 26 张/0.98，错误方向恰好 6 张/0.95 —— 门槛 6 太危险）
    ///  3. 尺度一旦和标定不符（录屏分辨率变化），分只有 0.55 上下、一张都命中不了，
    ///     旧版没有任何兜底，只能一直空转。
    /// 现在改成：把所有（ROI × 方向 × 尺度）组合都算完，按「张数优先、分数其次」选最优，
    /// 并且只有张数 >= 12 才认定为"真的认出来了"，才允许缓存方向与尺度。
    func recognizeHand(in image: UIImage) -> [String] {
        var bestHits: [Hit] = []
        var bestFlip: Bool?
        var bestScale: Float = 1.0
        var bestROI = handBand
        var bestScore: Float = 0
        var bestHitsScore: Float = -9

        let flips: [Bool] = vFlipDecided.map { [$0] } ?? [true, false]
        let primaryScale: Float = scaleLocked ?? 1.0

        func attempt(_ roi: CGRect, _ flip: Bool, _ k: Float) -> (hits: [Hit], score: Float) {
            let h = match(image: image, roi: roi, set: hand,
                          size: CGSize(width: 36 * CGFloat(k), height: 40 * CGFloat(k)),
                          // v64：0.84 -> 0.70。
                          //
                          // v53 当初抬到 0.84 是为了挡"把 JOKER 竖排字认成 4/J"的假命中。
                          // 但那个假命中的根因是手牌模板集里根本没有王 —— 现在有了（v63 补的
                          // "王"/"王|2" 两个键），同一个窗口王模板能打到 0.91，argmax 自然选王，
                          // 不再落到 4/J 上。也就是说 0.84 这道防线现在挡的东西已经被上游解决了。
                          //
                          // 而它挡坏的东西很实在：27 张摊开时牌距只有 26px，除最右边那张，
                          // 每张左侧角标都被邻牌压掉一截，真牌分数从 0.95 掉到 0.72。
                          // 实测一局 27 张的手牌：0.84 只认出 23 张 —— 少一张 6、一张 10、
                          // 一张 3、一张 4，剩余牌整排跟着错（10 多 1、3 多 1）。
                          //
                          // 0.70 是拿 107 张历史截图扫出来的：0.84 时只有 4 张图能到 27 张，
                          // 0.70 时有 27 张图到 27 张，且没有任何一张超过 27（即没有多认）。
                          threshold: 0.70, minDX: 26, minDY: 40,
                          flipV: flip, radius: 2)
            return (h, lastBestScore)
        }

        func consider(_ r: (hits: [Hit], score: Float), _ roi: CGRect, _ flip: Bool, _ k: Float) {
            bestScore = max(bestScore, r.score)
            // v53：张数差 1 以内改用分数决胜。
            // 旧版严格"张数多者胜"，而 0.89 这个非标定尺度会多刷 1 张假牌（手 26 而不是 25），
            // 于是每次都锁在错误尺度上：位置整体偏 4~5px，王那格被判成"没有空槽"。
            let delta = r.hits.count - bestHits.count
            let better: Bool
            if delta > 1 { better = true }
            else if delta < -1 { better = false }
            else { better = r.score > bestHitsScore }
            guard better else { return }
            bestHits = r.hits
            bestFlip = flip
            bestScale = k
            bestROI = roi
            bestHitsScore = r.score
        }

        // 第一轮：角标横带（快），方向未定时两个方向都试
        for roi in [handBand, handRegion] {
            for flip in flips {
                consider(attempt(roi, flip, primaryScale), roi, flip, primaryScale)
            }
            if bestHits.count >= solidHandCount { break }
        }

        // 第二轮：尺度兜底（只在第一轮明显不行时才跑，正常路径不增加开销）
        if bestHits.count < solidHandCount {
            for k in [0.89 as Float, 1.12, 0.80, 1.22] where k != primaryScale {
                for flip in flips {
                    consider(attempt(handBand, flip, k), handBand, flip, k)
                }
                if bestHits.count >= solidHandCount { break }
            }
        }

        // v57：王 现在有了自己的角标模板（hand_templates.json 里的 "王" / "王|2"），
        // 大王（彩绘小丑）和小王（线稿小丑）各一份，实测命中分 0.89~0.94，
        // 与最近的点数模板（0.04~0.25）拉开 4 倍以上，不再靠"缺哪个槽"去猜。
        // 点阵补王只作为兜底：当王被左侧头像压住、模板认不出来时仍然按白条补。
        let templJokers = bestHits.reduce(0) { $0 + ($1.rank == Deck.joker ? 1 : 0) }
        lastHandJokers = templJokers
        lastTemplJokers = templJokers
        lastJokerWalk = []
        // v58：点阵补王只在「模板已经认出一张王」时才继续往左接。
        // v57 是无条件从最左那个命中往左外推一格：左侧玩家的头像（白头盔 + 浅灰气泡）
        // 白占比 0.79，正好过线，于是开局凭空多出一张王 ——
        // 用户这帧 手27=26+1、王模0，实际 26 张、一张王都没有，面板「王」就凭空少了一张
        //（用户："开牌王就省3张了"）。王在这游戏里永远连排在整手最左，
        // 所以"接在已认出的王后面"就够用，不会再把头像/桌面算成一张。
        if let f = bestFlip, templJokers > 0 {
            let jokerXs = bestHits.filter { $0.rank == Deck.joker }.map { $0.centerX }
            let leftJoker = jokerXs.min() ?? 0
            // 兜底补王不能无限补：整副 108 张四人平摊，一手最多 27 张
            let room = min(4 - templJokers, max(0, 27 - bestHits.count))
            handJokersByLattice(image: image, roi: bestROI, flipV: f, hits: bestHits,
                                startLeftOf: leftJoker, limit: room, into: &bestHits)
        }
        // v63：王的补扫。0.84 的通用门槛对王来说太贴脸上了 ——
        // 王永远排在整手最左，而最左那张又最常被左侧头像压掉小半张，
        // 实测这一帧王的分数是 0.844（就压在门槛上），换个角度就掉到 0.83 → 少一张王。
        // 这里用王专用模板、门槛放到 0.80 再扫一遍，但**只认"在所有已认出的牌左边"的那张**：
        // 这游戏里王一定连排在整手最左，别的位置一律不补，
        // 也就不会再出现 v57 那种"把头像当王、凭空多一张"的事。
        if let f = bestFlip, templJokers == 0, bestHits.count >= solidHandCount,
           let firstX = bestHits.map({ $0.centerX }).min() {
            let jh = match(image: image, roi: bestROI, set: handJoker,
                           size: CGSize(width: 36 * CGFloat(bestScale),
                                        height: 40 * CGFloat(bestScale)),
                           threshold: 0.80, minDX: 20, minDY: 30,
                           flipV: f, radius: 3)
            // 归一化坐标里一格牌距约 0.03，留 0.008 的余量就是"明确在左边一格以上"
            let room = max(0, min(4, 27 - bestHits.count))
            var added = 0
            for h in jh.sorted(by: { $0.centerX < $1.centerX }) {
                if added >= room { break }
                guard h.centerX < firstX - 0.008 else { continue }
                bestHits.append(Hit(rank: Deck.joker, score: h.score,
                                    centerX: h.centerX, centerY: h.centerY,
                                    gx: h.gx, gy: h.gy))
                added += 1
            }
            if added > 0 {
                lastHandJokers += added
                lastTemplJokers += added
            }
        }
        lastHandNumeric = max(0, bestHits.count - lastHandJokers)

        // 只有"真的认出来了"才缓存方向/尺度；单帧失败不再立刻清缓存（发牌动画、切后台都会单帧失败）
        if bestHits.count >= solidHandCount, let f = bestFlip {
            vFlipDecided = f
            scaleLocked = bestScale
            flipTag = f ? "F1" : "F0"
            badHandFrames = 0
        } else {
            badHandFrames += 1
            if badHandFrames >= 3, vFlipDecided != nil {
                vFlipDecided = nil
                scaleLocked = nil
                flipTag = "?"
            }
        }
        lastHandScale = bestScale
        lastHandROI = bestROI
        lastHandBest = bestScore
        return bestHits.sorted { $0.centerX < $1.centerX }.map { $0.rank }
    }

    /// v57：手牌里的王 —— **两条路**，模板优先、点阵兜底。
    ///
    /// 第一条（主）：v57 给王做了自己的角标模板（`hand_templates.json` 里的
    /// "王" = 彩绘小丑版、"王|2" = 线稿小丑版），王跟数字牌一样被 `match()`
    /// 直接认出来，命中分 0.89~0.94，而同一窗口里最近的点数模板只有 0.04~0.25。
    /// 这类"把王也当成一个点数"的做法比以前所有几何猜法都稳。
    ///
    /// 第二条（兜底）：王被左侧头像压住、模板给不出分时，才回到点阵。
    /// 手牌是等距排开的一条，点数字形只会出现在槽位上；先用命中的 x 拟合等距点阵
    /// （带离群点剔除），再从**已经认出来的那张王**往左接（这游戏的王总连排在整手牌最左），
    /// 槽里是「竖着一条白卡」却没有点数 -> 王。
    ///
    /// v57 把槽位判据从「顶部平均灰度」换成「白像素占比 + 整体白占比」：
    /// 平均灰度会被中性灰的桌面/气泡骗过（实测桌面也有 0.55），白占比不会。
    private func handJokersByLattice(image: UIImage, roi: CGRect, flipV: Bool,
                                     hits: [Hit], startLeftOf: CGFloat,
                                     limit: Int, into out: inout [Hit]) {
        guard limit > 0, hits.count >= 8, let cg = image.cgImage else { return }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // v75：s 由高度定（基准 1334x750），ROI 走自适应映射（1334x750 时恒等）
        let s = H / 750.0
        let roiPx = Self.fit(roi, W: W, H: H)
        let roiW = roiPx.width
        var xs = hits.map { $0.centerX * roiW }.sorted()
        var diffs: [CGFloat] = []
        for i in 1..<xs.count { diffs.append(xs[i] - xs[i - 1]) }
        guard diffs.count >= 4 else { return }
        diffs.sort()
        // 牌距初值：中位数（王留下的空槽是双倍间距，中位数不会被它带偏）
        var pitch = diffs[diffs.count / 2]
        guard pitch > 24 * s, pitch < 90 * s else { return }

        // 迭代拟合 x0/pitch，同时剔掉离群命中（两侧头像、气泡上的误匹配）
        var x0 = xs[0]
        var kept = xs
        for _ in 0..<2 {
            var ks: [CGFloat] = []
            var rxs: [CGFloat] = []
            for x in kept {
                let k = ((x - x0) / pitch).rounded()
                if abs(x - (x0 + k * pitch)) < 0.3 * pitch {
                    ks.append(k); rxs.append(x)
                }
            }
            guard rxs.count >= 8 else { return }
            var sk: CGFloat = 0, sx: CGFloat = 0, skk: CGFloat = 0, skx: CGFloat = 0
            for (k, x) in zip(ks, rxs) { sk += k; sx += x; skk += k * k; skx += k * x }
            let n = CGFloat(ks.count)
            let den = n * skk - sk * sk
            guard abs(den) > 1e-6 else { return }
            let b = (n * skx - sk * sx) / den
            let a = (sx - b * sk) / n
            guard b > 24 * s, b < 90 * s else { return }
            pitch = b
            x0 = a
            kept = rxs
        }

        // 角标窗口的顶边：用命中自己的 y 反推（同一手牌所有角标共用一个 y）
        let top = roiPx.minY + hits[0].centerY * roiPx.height - 20 * s
        var count = 0
        // v58：从「已认出的那张王」的左边一格开始接，而不是从点阵最左端凭空外推
        var sx = startLeftOf * roiW - pitch
        lastJokerWalk = []
        while count < limit, count < 4, sx > 0 {
            // 角标的 y 允许上下晃 4px（发牌动画/选中上弹都会让整条手牌轻微位移），
            // 取几个位置里的最高分：宁可"像数字"也不冤枉记成王
            var best: Float = -9
            var white: Float = 0
            for dy in [-4, 0, 4] as [CGFloat] {
                // hits 的 centerX 是相对 ROI 的，bestRankAt 要的是整图像素坐标
                let r = bestRankAt(cg, x: roiPx.minX + sx + 4 * s, y: top + dy,
                                   winW: 36 * s, winH: 40 * s, set: hand, flipV: flipV)
                best = max(best, r.score)
                if dy == 0 { white = r.white }
            }
            // v57：判据从「顶部平均亮度」换成「白像素占比」。
            // v55 用的是顶边 36x12 的平均灰度：桌面/气泡那种中性灰也有 0.55 的亮度，
            // 于是这一个槽位（左侧头像右缘）被当成第二张王 —— 用户这帧 手28=26+2，
            // 实际 27=26+1，面板「王」少记一张。
            // 白像素占比（灰度 > 158）把两者彻底分开，同一帧实测：
            //   数字牌  顶部 0.74~0.99 / 整个角标窗 0.73~0.83
            //   真王    顶部 0.93      / 整个角标窗 0.61
            //   头像    顶部 0.00      / 整个角标窗 0.26~0.34
            // 再叠加"角标窗整体也要够白"，两头都留了安全余量。
            let bands = slotWhiteBands(cg, x: roiPx.minX + sx + 4 * s, y: top,
                                       w: 34 * s, h: 150 * s, flipV: flipV)
            lastJokerWalk.append(bands.top)
            if best >= 0.72 || bands.top < 0.55 || bands.all < 0.40 || white < 0.30 { break }
            let cx = (sx + 18 * s) / roiW
            out.append(Hit(rank: Deck.joker, score: 0.5, centerX: cx,
                           centerY: hits[0].centerY, gx: 0, gy: 0))
            count += 1
            sx -= pitch
        }
        lastHandJokers += count
    }

    /// v57：槽位的两个白占比 —— 顶部 12px（牌沿必须整片白卡）与整个角标窗。
    /// 数字牌和王牌都有"一条竖直白条"，头像/气泡/桌面没有；
    /// 用白像素占比而不是平均灰度，中性灰的桌面纹理不会再骗过阈值。
    private func slotWhiteBands(_ cg: CGImage, x: CGFloat, y: CGFloat,
                                w: CGFloat, h: CGFloat, flipV: Bool) -> (top: Float, all: Float) {
        let px = CGRect(x: x, y: y, width: w, height: h).integral
        guard px.minX >= 0, px.minY >= 0,
              px.maxX <= CGFloat(cg.width), px.maxY <= CGFloat(cg.height),
              let crop = cg.cropping(to: px),
              let g = buildGrids(crop, width: 12, height: 24, withBright: true, flipV: flipV)
        else { return (0, 0) }
        var top: Float = 0, all: Float = 0
        g.bright.withUnsafeBufferPointer { bp in
            guard let b = bp.baseAddress else { return }
            top = Float(rectSum(b, 13, 0, 0, 12, 2)) / 24
            all = Float(rectSum(b, 13, 0, 0, 12, 24)) / 288
        }
        return (top, all)
    }


    /// v53：在一个指定像素位置上把 14 个点数各打一次分，返回最佳点数 / 分数 / 白占比。
    /// 只裁 36x40 的小块，一次网格化 24x24，几万次乘加 —— 手牌只在锁定时跑，够用。
    private func bestRankAt(_ cg: CGImage, x: CGFloat, y: CGFloat,
                            winW: CGFloat, winH: CGFloat,
                            set: TemplateSet, flipV: Bool) -> (rank: String, score: Float, white: Float) {
        let px = CGRect(x: x, y: y, width: winW, height: winH).integral
        guard px.minX >= 0, px.minY >= 0,
              px.maxX <= CGFloat(cg.width), px.maxY <= CGFloat(cg.height),
              let crop = cg.cropping(to: px),
              let g = buildGrids(crop, width: 24, height: 24, withBright: true, flipV: flipV)
        else { return ("", -1, 0) }
        var best: Float = -9
        var name = ""
        g.buf.withUnsafeBufferPointer { bp in
            set.full.withUnsafeBufferPointer { tp in
                guard let b = bp.baseAddress, let t = tp.baseAddress else { return }
                for k in 0..<set.count {
                    let sc = ncc24(b, 24, 0, 0, t + k * 576)
                    if sc > best { best = sc; name = set.ranks[k] }
                }
            }
        }
        var white: Float = 0
        g.bright.withUnsafeBufferPointer { bp in
            guard let b = bp.baseAddress else { return }
            white = Float(rectSum(b, 25, 0, 0, 24, 24)) / 576
        }
        return (name, best, white)
    }

    /// v51：手牌区「白卡比例」—— 只回答"这块画面里有没有一排白牌"。
    ///
    /// 用来判竖帧的旋转方向：正确方向实测 0.57，180° 反着的只有 0.07（同一张截图量的），
    /// 差了两个数量级；而跑一遍模板匹配要几十毫秒，这个只要一次 80x12 降采样。
    func handWhiteRatio(_ cg: CGImage, roi: CGRect? = nil) -> Float {
        let r = roi ?? lastHandROI
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = Self.fit(r, W: W, H: H)
        guard px.width >= 8, px.height >= 4, let crop = cg.cropping(to: px) else { return 0 }
        let gw = 80, gh = 12
        guard let g = rawGray(crop, width: gw, height: gh) else { return 0 }
        var n = 0
        for v in g where v > 0.68 { n += 1 }
        return Float(n) / Float(gw * gh)
    }

    /// v68：画面右侧是不是被聊天窗/弹窗盖住了。
    ///
    /// 游戏内的聊天面板从屏幕中线拉出来，一整块**米色底 + 浅蓝气泡**，
    /// 正好盖住右家整条出牌带和手牌右半 —— 那一片画面根本不存在，谁也认不出来，
    /// 硬认只会把气泡和白色文字当成牌记进去（用户实拍：开着聊天打，面板整排变 0）。
    /// 牌桌是深蓝格子布、牌面是中性白、按钮是红/蓝纯色，都不会出现大面积暖米色；
    /// 实测：聊天窗 0.18、正常牌局 0.01、结算页 0.02，用一个 0.10 的门槛分得开。
    /// 判成"被挡"以后整帧丢弃：不记出牌、不判手牌空、不退局，等聊天窗收起来再接着记。
    func overlayCovered(_ cg: CGImage) -> Bool {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // v75：基准坐标（原 0.36~0.82W × 0.18~0.80H），走自适应映射
        let base = CGRect(x: 0.36 * 1334, y: 0.18 * 750, width: 0.46 * 1334, height: 0.62 * 750)
        let r = Self.fit(base, W: W, H: H).integral
        guard r.width > 8, r.height > 8, let crop = cg.cropping(to: r) else { return false }
        let gw = 80, gh = 48
        guard let px = rawRGBA(crop, width: gw, height: gh) else { return false }
        var beige = 0
        for i in stride(from: 0, to: gw * gh * 4, by: 4) {
            let rr = Int(px[i]), gg = Int(px[i + 1]), bb = Int(px[i + 2])
            if rr > 185, gg > 165, bb > 135, rr - bb > 22, gg - bb > 8 { beige += 1 }
        }
        return Float(beige) / Float(gw * gh) >= 0.10
    }

    /// v75：这一帧是不是**结算页**（名次列表）—— 按真机截图重新标定。
    ///
    /// 退局判据必须是画面，不能是"手牌区空了"——两帮四人，一个人出完牌这一局还在打，
    /// 手牌空只是"我打完了"，用它退局就会在残局把整盘记录清掉（实拍：出完最后两张、
    /// 倒计时还剩 19 秒，面板直接归零）。
    ///
    /// v70 那版是"左上角一块 ROI 里橙+青的占比 ≥0.30"，真机 1334x750 结算页实测只有
    /// **0.477**（橙 0.29 + 青 0.19），余量太薄：手指搭在上面、聊天窗露一点、结算长条
    /// 还在飞入动画里、或者换个机型长条位置偏一点，就掉到门槛以下 → 退局丢帧 → 用户
    /// 说的"点继续点快了就不刷新"。
    ///
    /// v75 改成**逐行扫描长条结构**，不再依赖任何固定坐标：
    /// 把整帧压到 96x54，对每一行统计"横向一段（6%~56% 宽）里橙/青像素的占比"。
    /// 结算页是四条**横贯屏幕**的名次长条（亮橙 ≈ RGB 233,166,59 / 青绿 ≈ RGB 47,127,142），
    /// 所以对应行几乎整行都是橙或青；牌桌是深蓝格纹布、牌是中性白、按钮是小块纯色，
    /// 都凑不出"整行都是橙/青"。
    ///
    /// 真机截图实测（96x54 网格、门槛 0.55）：结算页 **23 行**命中（占比 0.55~0.99），
    /// 64 张历史牌局/面板/残局帧全部 **0 行**。判据取 10 行 —— 约 2.5 条长条的高度。
    /// 只扫左半幅是为了扛住"开着聊天窗"：右侧被米色聊窗整块盖掉时，左半幅的长条还在。
    /// 竖着存进来的帧（没旋转的原始 buffer）自动把判据转 90° 再判。
    private(set) var lastSettleRows = 0

    func settleScreen(_ cg: CGImage) -> Bool {
        let gw = 96, gh = 54
        guard let px = rawRGBA(cg, width: gw, height: gh) else { lastSettleRows = 0; return false }
        // 长条沿"屏幕宽"方向铺开：横帧是行，竖帧是列
        let portrait = cg.height > cg.width
        func isBand(_ x: Int, _ y: Int) -> Bool {
            let i = (y * gw + x) * 4
            let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
            let cyan = g > 95 && b > 95 && r < 90 && abs(g - b) < 75
            let amber = r > 165 && g > 110 && g < 215 && b < 105
            return cyan || amber
        }
        var rows = 0
        if portrait {
            let y0 = Int(Double(gh) * 0.06), y1 = Int(Double(gh) * 0.56)
            for x in 0..<gw {
                var hit = 0
                for y in y0..<y1 where isBand(x, y) { hit += 1 }
                if Float(hit) / Float(max(1, y1 - y0)) >= 0.55 { rows += 1 }
            }
        } else {
            // v75：横向范围按"游戏画面"算（基准 0.06~0.56 × 1334），不按整帧宽 ——
            // 19.5:9 的机器两侧有黑边，按整帧取会把黑边算进分母、把占比拉低。
            // 1334x750 上就是原来的 Int(gw*0.06)=5 … Int(gw*0.56)=53。
            let W = CGFloat(cg.width), H = CGFloat(cg.height), k = H / 750.0
            let ax = (W / 2 + (0.06 * 1334 - 667) * k) / W * CGFloat(gw)
            let bx = (W / 2 + (0.56 * 1334 - 667) * k) / W * CGFloat(gw)
            let x0 = max(0, Int(ax)), x1 = min(gw, Int(bx))
            for y in 0..<gh {
                var hit = 0
                for x in x0..<x1 where isBand(x, y) { hit += 1 }
                if Float(hit) / Float(max(1, x1 - x0)) >= 0.55 { rows += 1 }
            }
        }
        lastSettleRows = rows
        return rows >= 10
    }

    /// 80x48 的 RGBA 降采样（判断"这块画面是什么颜色"用，只需几十微秒）
    private func rawRGBA(_ cg: CGImage, width: Int, height: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        return ok ? buf : nil
    }

    // MARK: - 出牌区（v53：几何法）

    /// 三个出牌位的「牌面横带」（像素坐标，按 1334x750 标定）。
    /// 只框住牌面本身：牌背堆、得分气泡、过牌按钮都在带外。
    /// 实测三帧原始 1334x750：
    ///   对家 1/2/4 张：整簇居中在 x=667，x 594~740，y 158~281
    ///   左家 1/4 张：  左沿固定 269，往右长，y 246~369
    ///   右家 1 张：    x 978~1064，y 246~369
    private let playBands: [Seat: CGRect] = [
        .partner: CGRect(x: 450, y: 158, width: 464, height: 120),
        .left:    CGRect(x: 240, y: 246, width: 344, height: 120),
        // v63：916 -> 886。这一手是「王 + 4 张 10」共 5 张，簇宽 165px，
        // 而这一家的牌是**从右往左**长的（最右那张固定），5 张时最左一张的牌沿
        // 落在 893 附近 —— 旧带的左边界 916 正好把王和第一张牌切掉，
        // 于是那手牌只认出 4 张、王彻底看不见（用户：「右方的王没有识别」）。
        // 往左让 30px 只是多扫一块空桌面，不会引入别的白卡。
        .right:   CGRect(x: 886, y: 246, width: 250, height: 120)
    ]
    /// 牌面几何（1334x750 标定）：卡宽 88、叠牌牌距 19.3
    private let playedCardW: CGFloat = 88
    private let playedPitch: CGFloat = 19.3

    /// v53：出牌区识别（几何法），替代原来的「全带滑窗 NCC + NMS」。
    ///
    /// 旧版为什么叠牌认不全：每张被压住的牌只露出一个牌距（实测 19.3px），
    /// 28px 窗口里右半边是下一张牌的牌面，分数骑在 0.75 阈值上；
    /// 于是「出 555 只认 2 张」「出 KK 一张都不认」（用户三帧实拍复现）。
    ///
    /// 现在两件事分开做，都不依赖「同一张牌被命中多次」：
    ///  1) **数张数**：只看牌面横带里的白卡列剖面，最宽的连续段就是这一手牌。
    ///     簇宽 = 卡宽 + (N-1)×牌距，反解 N。叠牌张数从此与模板无关，
    ///     4 张 555、2 张 KK、4 张 QQQQ 全部一次算准。
    ///  2) **认点数**：每张牌只在自己的左沿 ±4 格、顶边 +1..+4 格里打分，
    ///     14 个点数取最大；≥0.75 就是它，全都不到但确实是张牌 → 王。
    ///     （王的角标是竖排 JOKER 字母，任何点数模板都给不出高分，实测最高 0.44，
    ///      而真牌 0.88~0.98，两者的间隔足够大。）
    func recognizePlays(in image: UIImage) -> [Seat: [String]] {
        var result: [Seat: [String]] = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        guard let cg = image.cgImage else { return result }
        let flips: [Bool] = vFlipDecided.map { [$0] } ?? [true, false]
        var total = 0
        for seat in [Seat.partner, .left, .right] {
            guard let band = playBands[seat] else { continue }
            // v54：不再「第一个非空就 break」。
            // v53 加了「都不像就记王」的兜底以后，**方向反了也会返回非空**（王王），
            // 于是第一次尝试就 break，正确的方向根本没被试到 —— 用户看到的
            // 「出 KK 认成王王」就是这么来的。现在两个方向都算，按质量取高的那个。
            var bestRanks: [String] = []
            var bestQ: Float = -1
            var bestSlots = 0
            var bestHitXs: [Int] = []
            var bestFree = 0
            var bestFlip = flips[0]
            for f in flips {
                let (ranks, q, slots, hxs, freeLead) = ranksInBand(cg, band: band, flipV: f)
                if q > bestQ {
                    bestQ = q; bestRanks = ranks; bestFlip = f
                    bestSlots = slots; bestHitXs = hxs; bestFree = freeLead
                }
            }
            // 方向已锁的情况：如果锁定方向只认出一堆"王"（平均分很低），
            // 说明方向其实锁反了 —— 再试一次反方向，谁像真牌用谁。
            if flips.count == 1, !bestRanks.isEmpty,
               bestQ / Float(max(bestRanks.count, 1)) < 0.78 {
                let (ranks, q, slots, hxs, freeLead) = ranksInBand(cg, band: band, flipV: !flips[0])
                if q > bestQ {
                    bestQ = q; bestRanks = ranks; bestFlip = !flips[0]
                    bestSlots = slots; bestHitXs = hxs; bestFree = freeLead
                }
            }
            // v63：王走单独通道。几何法（白列剖面）对王是结构性失效，
            // 所以这里再问一次「这条带子的牌沿上有没有竖排 JOKER」。
            // 只有几何法一个王都没认出来时才补，避免同一次出牌被记两次。
            //
            // v67：原来的条件只有「没认出王」——**任何含数字牌的一手都会进来**，
            // 而王模板在数字牌的角标上也能打到 0.90（实拍：左家出单张 ♣8，
            // 面板同时记成「王 1 + 8 1」，王的总数凭空多一张，用户两帧连拍）。
            // 现在改成两条硬门：
            //   1) 只有簇里还有**没认主的槽位**才可能是王（5 张牌只认出 4 个点数）；
            //      簇宽反解出的每张都被点数占满，就说明这手没有王，不再问。
            //   2) 即使有空槽，王候选也不能落在**已认出点数的那张牌**的左沿上。
            let needJoker = bestSlots <= 0 || bestRanks.count < bestSlots
            if needJoker, !bestRanks.contains(Deck.joker) {
                var (jn, jhits) = jokersInBand(cg, band: band, flipV: bestFlip, takenXs: bestHitXs)
                if jn == 0, flips.count == 1 {
                    (jn, jhits) = jokersInBand(cg, band: band, flipV: !bestFlip, takenXs: bestHitXs)
                }
                // v74：结构补全。王永远在这一手的最左端，实拍「王王 + 999」共 5 张：
                // 簇宽反解 5 格、点数只认出 3 个（999），左端连续空 2 格；
                // 而第二张王的竖排 JOKER 只露 16px、字形被压得对不上模板，
                // 模板只认到最左那张 → 面板少记一张王（用户：右家 2 王记成 1 张）。
                // 判据：① 有点数认出来（全空说明是糊帧，不能瞎补）；
                //      ② 左端连续空槽 ≥2；③ 王证据落在所有已认点数的最左边；
                //      ④ 空槽数不超过"缺的张数"，且 ≤4。
                let missing = max(0, bestSlots - bestRanks.count)
                if jn >= 1, bestFree >= 2, missing >= 2,
                   let firstHit = bestHitXs.min(),
                   jhits.contains(where: { $0 < firstHit }) {
                    jn = min(bestFree, min(4, missing))
                }
                if jn > 0 {
                    bestRanks.append(contentsOf: [String](repeating: Deck.joker, count: jn))
                }
            }
            result[seat] = bestRanks
            lastPlaySlots[seat] = bestSlots
            total += bestRanks.count
            if !bestRanks.isEmpty {
                lastPlayScore[seat] = bestQ / Float(bestRanks.count)
            } else {
                lastPlayScore[seat] = 0
            }
            if seat == .partner { lastPlayFlip = bestFlip ? "F1" : "F0" }
        }
        lastPlayCount = total
        return result
    }

    /// v63：出牌区的王 —— 单独一条通道，和「白列剖面数张数」那条完全解耦。
    ///
    /// 几何法对王是结构性失效，两种情形都覆盖不到：
    ///  1. **王单出**：牌面被彩绘小丑占满，逐列白占比在 0.49~0.62 之间抖，
    ///     连通段碎成好几小段（实测 8 段），最大簇宽只有 29px，被 70px 门槛判成「这里没牌」；
    ///  2. **王跟别的牌一起出**：王叠在最左边，被后几张压住，只露一条 19px 的窄边，
    ///     白行高度也够不到 85px。
    /// 所以王只能看它自己的指纹 —— 角标是**竖排 JOKER 字母、贴着牌的最左沿**，
    /// 而任何点数都印在牌沿往里约 7px 处，两者位置和形状都不一样：
    ///   1) 王模板 ≥0.90（用户实拍两帧真王 0.94 / 1.00，其余 7 个出牌位最高 0.85）；
    ///   2) 同一位置 + 右边 8 列、下边 3 行内，任何点数模板都打不到 0.62。
    /// 第 2 条是关键：叠着的王右边紧贴着下一张牌，点数就印在那儿，
    /// 一条"竖向花体 + 右边马上出现大点数"的白卡边，只可能是王。
    /// 用户三帧实拍回归：2 张真王全命中，7 个出牌位 0 误检。
    private func jokersInBand(_ cg: CGImage, band: CGRect, flipV: Bool,
                              takenXs: [Int] = []) -> (Int, [Int]) {
        guard playedJoker.count > 0, playedNumeric.count > 0 else { return (0, []) }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // v75：比例由高度定 + 出牌带走自适应映射（1334x750 时与原式恒等）
        let s = H / 750.0
        let px = Self.fit(band, W: W, H: H).integral
        guard px.width > 80, px.height > 50,
              px.maxX <= CGFloat(cg.width), px.maxY <= CGFloat(cg.height),
              let crop = cg.cropping(to: px) else { return (0, []) }
        let gw = Int(24 * px.width / (28 * s))
        let gh = Int(24 * px.height / (34 * s))
        guard gw > 40, gh > 40,
              let grids = buildGrids(crop, width: gw, height: gh,
                                     withBright: true, flipV: flipV),
              let nbGrid = buildNeutralGrid(crop, width: gw, height: gh, flipV: flipV)
        else { return (0, []) }
        let stride = gw + 1
        // 廉价前置：整带白像素不到 3% 就不可能有牌（空桌面/读秒/按钮）
        var whiteRatio: Float = 0
        grids.bright.withUnsafeBufferPointer { bp in
            guard let b = bp.baseAddress else { return }
            whiteRatio = Float(rectSum(b, stride, 0, 0, gw, gh)) / Float(gw * gh)
        }
        guard whiteRatio >= 0.03 else { return (0, []) }

        let base = grids.buf
        let jCount = playedJoker.count
        let nCount = playedNumeric.count
        // 牌只会摆在带子的最上面一行（出牌区上边界就是牌沿），只看顶部 12 行：
        // 再往下是牌面中段，那里的花色图案也能凑出"竖排花体"的形状，就是误检来源。
        let yMax = min(12, gh - 24)
        guard yMax >= 0 else { return (0, []) }
        var hitXs: [Int] = []
        base.withUnsafeBufferPointer { bp in
          nbGrid.withUnsafeBufferPointer { sp in
            playedJoker.full.withUnsafeBufferPointer { jp in
              playedNumeric.masked.withUnsafeBufferPointer { mp in
                playedNumeric.maskedN.withUnsafeBufferPointer { np in
                  guard let gb = bp.baseAddress, let S = sp.baseAddress,
                        let J = jp.baseAddress, let M = mp.baseAddress,
                        let N = np.baseAddress else { return }
                  for y in 0...yMax {
                    for x in 0...(gw - 24) {
                      // 王的角标压在牌沿白底上：中性白不足就不可能是它
                      let nb = Float(rectSum(S, stride, x + 2, y, 16, 24)) / 384
                      if nb < 0.40 { continue }
                      var jbest: Float = -9
                      for t in 0..<jCount {
                        let sc = ncc24(gb, gw, x, y, J + t * 576)
                        if sc > jbest { jbest = sc }
                      }
                      if jbest < 0.90 { continue }
                      // 邻域内出现任何点数 —— 这不是王，是某张数字牌的左边沿
                      var rbest: Float = -9
                      let xEnd = min(x + 8, gw - 24)
                      let yEnd = min(y + 3, gh - 24)
                      for yy in y...yEnd {
                        for xx in x...xEnd {
                          for t in 0..<nCount {
                            let s1 = nccCols(gb, gw, xx, yy, M + t * 576, 2, 18)
                            let s2 = nccCols(gb, gw, xx, yy, N + t * 576, 2, 16)
                            let sc = s1 > s2 ? s1 : s2
                            if sc > rbest { rbest = sc }
                          }
                        }
                      }
                      if rbest >= 0.62 { continue }
                      // v67：这个位置已经站着**一张认出了点数的牌**，王就不在这儿。
                      // 王的竖排 JOKER 贴在牌的最左沿，数字牌的左沿也在同一列，
                      // 于是王模板会在数字牌的角标上打出 0.90 —— 同一张牌被数成两张。
                      // 一格的牌距是 19.3px ≈ 16.6 格，真王与邻牌至少隔这么远，5 格内必然是同一张。
                      if takenXs.contains(where: { abs($0 - x) <= 5 }) { continue }
                      hitXs.append(x)
                    }
                  }
                }
              }
            }
          }
        }
        guard !hitXs.isEmpty else { return (0, []) }
        // 同一张王会在相邻几列/几行连续命中，按 12px（≈10 格）归并成"张"
        hitXs.sort()
        let gap = max(2, Int(12 * s / (28 * s / 24)))
        var groups = 0
        var last = -9999
        for x in hitXs where x - last > gap {
            groups += 1
            last = x
        }
        return (min(groups, 4), hitXs)
    }

    /// 一个出牌位：白卡列剖面定簇 -> 簇宽数张数 -> 逐张角标 -> 无点数即王。
    /// 返回 (认到的牌, 质量)。质量 = 每张牌最佳 NCC 之和，只用于「哪个翻转方向更像真牌」的比较。
    /// v67：返回值多了 `slots`（簇宽反解出的槽位数）和 `hitXs`（**认出点数**的槽的左沿格坐标）。
    /// 前者用来判断"这一簇的每一张是不是都有主了"，后者用来挡"同一张牌被数成两张"。
    private func ranksInBand(_ cg: CGImage, band: CGRect, flipV: Bool)
        -> ([String], Float, Int, [Int], Int) {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // v75：比例由高度定 + 出牌带走自适应映射（1334x750 时与原式恒等）
        let s = H / 750.0
        let px = Self.fit(band, W: W, H: H).integral
        guard px.width > 80, px.height > 50,
              px.maxX <= CGFloat(cg.width), px.maxY <= CGFloat(cg.height),
              let crop = cg.cropping(to: px) else { return ([], -1, 0, [], 0) }

        // 28x34 的牌角窗口映射成 24x24 网格（与出牌模板同一标定）
        let gw = Int(24 * px.width / (28 * s))
        let gh = Int(24 * px.height / (34 * s))
        guard gw > 40, gh > 40,
              let grids = buildGrids(crop, width: gw, height: gh,
                                     withBright: true, flipV: flipV)
        else { return ([], -1, 0, [], 0) }
        let buf = grids.buf
        let bright = grids.bright
        let stride = gw + 1

        // 1) 列白占比：牌面那一竖条一定以白为主，牌缝只有 1~2 列
        var whiteCol = [Float](repeating: 0, count: gw)
        bright.withUnsafeBufferPointer { bp in
            guard let b = bp.baseAddress else { return }
            for x in 0..<gw {
                whiteCol[x] = Float(rectSum(b, stride, x, 0, 1, gh)) / Float(gh)
            }
        }
        var runs: [(Int, Int)] = []
        var i = 0
        while i < gw {
            if whiteCol[i] < 0.55 { i += 1; continue }
            var j = i
            while j + 1 < gw && whiteCol[j + 1] >= 0.55 { j += 1 }
            runs.append((i, j))
            i = j + 1
        }
        // v66：先丢掉细窄的白条，再合并。
        // 左家/右家的出牌带必然与**自己那叠 27 张牌堆**贴在一起，牌堆的亮边只有 2~4 格宽。
        // 旧代码先合并（间距 <= 3 列）再取最宽簇，于是牌堆亮边会被并进出牌簇：
        // 实拍图里左家出一张 K，簇宽从 86px 变成 105px → 反解成 2 张 →
        // 多出来那一格在牌堆位置、打不出任何点数，走"记王"兜底 →
        // 用户看到的就是「每出一手牌，王就凭空多一张」（面板：左家 王1 + K1）。
        // 先把 <4 格的细条剔掉，牌堆亮边就再也进不了簇。
        let solidRuns = runs.filter { run in run.1 - run.0 + 1 >= 4 }
        // 叠牌之间那条 1~2px 的深色牌缝会把一簇切成几段，按间距 <= 3 列合并
        var merged: [(Int, Int)] = []
        for r in solidRuns {
            if let last = merged.last, r.0 - last.1 <= 3 {
                merged[merged.count - 1].1 = r.1
            } else {
                merged.append(r)
            }
        }
        guard let span = merged.max(by: { ($0.1 - $0.0) < ($1.1 - $1.0) }) else { return ([], -1, 0, [], 0) }

        // 2) 簇宽反解张数：宽 = 卡宽 + (N-1)×牌距
        let cellW = 28 * s / 24
        let clusterW = CGFloat(span.1 - span.0 + 1) * cellW

        // v55 硬校验 1：一张牌就是 88px 宽。
        // v53 只要有一簇白列就当"这里有牌"，于是左家牌堆的亮边、读秒/剩余张数
        // 角标的窄白条都会被当成 1 张牌；认不出点数就走"记王"兜底 ——
        // 用户报的「没出牌却识别出一张」就是这么来的。窄于 70px 直接判空。
        guard clusterW >= 70 * s else { return ([], -1, 0, [], 0) }

        // v55 硬校验 2：牌竖着是 110px 连续白卡，同时把「牌顶行」量出来。
        //  · 读秒数字/剩余角标在带内只占 50~60px，过不了这一关；
        //  · 出牌动画会把牌抬高 5~10px，旧代码只搜「带顶 +1..4 格」，
        //    实测 6♣ 就是因为差了这 9px 拿到 0.48 而被记成王的。
        let spanW = span.1 - span.0 + 1
        var whiteRows = 0
        var topRow = -1
        bright.withUnsafeBufferPointer { bp in
            guard let b = bp.baseAddress else { return }
            for j in 0..<gh {
                let n = Float(rectSum(b, stride, span.0, j, spanW, 1)) / Float(spanW)
                if n >= 0.45 { whiteRows += 1 }
                if topRow < 0, n >= 0.5 { topRow = j }
            }
        }
        guard CGFloat(whiteRows) * (34 * s / 24) >= 85 * s else { return ([], -1, 0, [], 0) }
        let cardTop = max(0, topRow)

        // v61：几何关卡过了，再要一张"颜色"通行证。
        // 上面的白行/白列只看灰度（>158 就算白），而结算面板的橙金横条
        // （#E8A33D → 灰度 172）也是"亮"的，整块面板会被当成一叠白卡；
        // 逐张对不上任何点数，就走"记王"兜底 ——
        // 用户看到的「结算时右家凭空一张王」就是这么来的。
        // 这里数的是"亮且中性"(R≈G≈B)的像素：牌面白底占比很高，
        // 橙金面板/按钮全是饱和色，中性白只有 0.01~0.04。
        guard let nbGrid = buildNeutralGrid(crop, width: gw, height: gh, flipV: flipV)
        else { return ([], -1, 0, [], 0) }

        // v69：数张数的门槛从"四舍五入"抬到 0.7。
        // 牌距 19.3px、单张卡宽 88px，簇宽只要多量出 10px（牌边阴影、缩放误差、桌面水印粘上），
        // (98-88)/19.3 = 0.52 就被 round 成 2 张 —— 实拍：对家单出一张 4♠，面板记成「4 4」。
        // 真实叠牌的簇宽是 88 + (n-1)×19.3 的整数倍，多 0.3 再截断不会伤到它们：
        // 2 张要 105px 才算得出，4 张 5555（143px）仍是 4 张。
        var n = Int((clusterW - playedCardW * s) / (playedPitch * s) + 0.3) + 1
        n = max(1, min(n, 20))

        // 3) 逐张认点数
        let ranks = played.ranks
        let cnt = ranks.count
        var out: [String] = []
        var hitXs: [Int] = []
        var quality: Float = 0
        buf.withUnsafeBufferPointer { bp in
            bright.withUnsafeBufferPointer { wp in
                played.masked.withUnsafeBufferPointer { mp in
                    played.maskedN.withUnsafeBufferPointer { np in
                      nbGrid.withUnsafeBufferPointer { sp in
                        guard let base = bp.baseAddress, let B = wp.baseAddress,
                              let M = mp.baseAddress, let N = np.baseAddress,
                              let S = sp.baseAddress else { return }
                        for k in 0..<n {
                            let cx = span.0 + Int((CGFloat(k) * playedPitch * s / cellW).rounded())
                            var best: Float = -9
                            var name = ""
                            // v55：纵向按「量出来的牌顶行」搜（-1..3 格），横向放宽到 ±7 格
                            for dy in -1...3 {
                                for dx in -7...7 {
                                    let xx = cx + dx, yy = cardTop + dy
                                    guard xx >= 0, yy >= 0,
                                          xx + 24 <= gw, yy + 24 <= gh else { continue }
                                    // 只可能印在牌面白底上：中性亮占比不够就跳过。
                                    // v61：这一条同时替代了旧的「白>=0.42」和「饱和<=0.45」。
                                    // 实测红桃/方块角标的饱和占比 0.43~0.50（旧阈值 0.45 会误杀），
                                    // 但中性白仍有 0.55+；橙金面板只有 0.01~0.04。
                                    let nb = Float(rectSum(S, stride, xx + 2, yy, 16, 24)) / 384
                                    if nb < 0.32 { continue }
                                    for t in 0..<cnt {
                                        let s1 = nccCols(base, gw, xx, yy, M + t * 576, 2, 18)
                                        let s2 = nccCols(base, gw, xx, yy, N + t * 576, 2, 16)
                                        let sc = s1 > s2 ? s1 : s2
                                        if sc > best {
                                            best = sc; name = ranks[t]
                                        }
                                    }
                                }
                            }
                            quality += max(best, 0)
                            // v66：删掉「都对不上点数 → 记王」的兜底。
                            // 这条兜底的代价比收益大：它是**任何低分窗口**的出口，
                            // 于是出牌动画帧、被邻牌压住的窄边、牌堆亮边——
                            // 只要够白（nb>=0.50）就被记成一张王。
                            // 实拍连拍三帧：右家只出一张 4♦，面板记成「王2 + Q + 4」；
                            // 左家出一张 K，记成「王 + K」。
                            // 而王现在有 jokersInBand 独立通道（v63，竖排 JOKER 模板
                            // 0.90 + 邻域无点数 0.62），牌局内 3/3 真王全中，
                            // 不再需要这条靠"白"猜的退路。认不出就空着，宁漏不错。
                            if best >= 0.75 {
                                out.append(name)
                                hitXs.append(cx)
                            }
                        }
                    }
                    }
                }
            }
        }
        // v74：簇里最左边那几张「没有主」的槽位有几张。
        // 游戏里王永远压在这一手的最左端（王王999、王+4张10 都是这样），
        // 所以「左端连续的空槽」就是王 —— 这条比再去找第二张王的角标可靠：
        // 实拍 5 张（王王999），第二张王的竖排 JOKER 只露 ~16px、被压得看不出字形，
        // 模板只认到第一张（0.90 以上只有它），面板就少记了一张王。
        var leadingFree = 0
        if n > 0, !hitXs.isEmpty {
            let sortedHits = hitXs.sorted()
            for k in 0..<n {
                let cx = span.0 + Int((CGFloat(k) * playedPitch * s / cellW).rounded())
                if sortedHits.contains(where: { abs($0 - cx) <= 5 }) { break }
                leadingFree += 1
            }
        }
        return (out, quality, n, hitXs, leadingFree)
    }

    // MARK: - 核心匹配

    private struct Hit {
        let rank: String
        let score: Float
        let centerX: CGFloat   // 归一化 0...1（相对 ROI）
        let centerY: CGFloat
        let gx: Int            // 窗口左上角在网格里的列
        let gy: Int
    }

    /// 6x6 点积：粗筛唯一的乘加热点，36 次乘加。
    @inline(__always)
    private func dot36(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>) -> Float {
        var s0: Float = 0, s1: Float = 0, s2: Float = 0, s3: Float = 0
        for i in stride(from: 0, to: 36, by: 4) {
            s0 += a[i] * b[i]
            s1 += a[i + 1] * b[i + 1]
            s2 += a[i + 2] * b[i + 2]
            s3 += a[i + 3] * b[i + 3]
        }
        return (s0 + s1) + (s2 + s3)
    }

    /// 24x24 单窗 NCC。模板已零均值单位方差，窗口在函数内自己归一化。
    /// 内循环走 UnsafePointer：Swift Array 下标每步带边界检查，这里是全流程唯一的热点。
    @inline(__always)
    private func ncc24(_ b: UnsafePointer<Float>, _ gw: Int, _ x: Int, _ y: Int,
                       _ t: UnsafePointer<Float>) -> Float {
        var sum: Float = 0
        var sumSq: Float = 0
        var cross: Float = 0
        var row = y * gw + x
        var ti = 0
        for _ in 0..<24 {
            for i in 0..<24 {
                let v = b[row + i]
                sum += v
                sumSq += v * v
                cross += v * t[ti + i]
            }
            row += gw
            ti += 24
        }
        let mean = sum / 576
        let variance = sumSq / 576 - mean * mean
        if variance <= 1e-6 { return -1 }
        return cross / 576 / sqrt(variance)
    }

    private typealias Int32Ptr = UnsafePointer<Int32>

    /// 掩膜版单窗 NCC：只比第 2..17 列（16 × 24 = 384 像素），窗口在这 384 像素上自己归一化。
    /// 模板（TemplateSet.masked）已经按同样的 384 像素做过零均值单位方差，所以
    /// `cross / 384 / sqrt(var)` 就是标准相关系数；被排除的右侧列不参与，
    /// 叠牌时下一张牌压上来的那几列不会再拖低分数。
    @inline(__always)
    private func nccMasked(_ b: UnsafePointer<Float>, _ gw: Int, _ x: Int, _ y: Int,
                           _ t: UnsafePointer<Float>) -> Float {
        var sum: Float = 0
        var sumSq: Float = 0
        var cross: Float = 0
        var row = y * gw + x + 2
        var ti = 2
        for _ in 0..<24 {
            for i in 0..<16 {
                let v = b[row + i]
                sum += v
                sumSq += v * v
                cross += v * t[ti + i]
            }
            row += gw
            ti += 24
        }
        let mean = sum / 384
        let variance = sumSq / 384 - mean * mean
        if variance <= 1e-6 { return -1 }
        return cross / 384 / sqrt(variance)
    }

    /// v53：任意列区间的单窗 NCC（掩膜模板专用）。
    /// 模板那一份已经只按 c0..<c1 列归一化，窗口也只在同样的像素上归一化，
    /// 所以 cross / n / sqrt(var) 就是标准相关系数。
    @inline(__always)
    private func nccCols(_ b: UnsafePointer<Float>, _ gw: Int, _ x: Int, _ y: Int,
                         _ t: UnsafePointer<Float>, _ c0: Int, _ c1: Int) -> Float {
        let cols = c1 - c0
        let n = Float(cols * 24)
        var sum: Float = 0
        var sumSq: Float = 0
        var cross: Float = 0
        var row = y * gw + x + c0
        var ti = c0
        for _ in 0..<24 {
            for i in 0..<cols {
                let v = b[row + i]
                sum += v
                sumSq += v * v
                cross += v * t[ti + i]
            }
            row += gw
            ti += 24
        }
        let mean = sum / n
        let variance = sumSq / n - mean * mean
        if variance <= 1e-6 { return -1 }
        return cross / n / sqrt(variance)
    }

    /// 积分图矩形和（w x h），O(1)。
    @inline(__always)
    private func rectSum(_ I: Int32Ptr, _ stride: Int, _ x: Int, _ y: Int,
                         _ w: Int, _ h: Int) -> Int32 {
        let x2 = x + w, y2 = y + h
        return I[y2 * stride + x2] - I[y * stride + x2]
             - I[y2 * stride + x] + I[y * stride + x]
    }

    /// 金字塔匹配主流程：6x6 粗筛 -> 聚类 -> ±radius 邻域 24x24 精算 -> NMS。
    private func match(image: UIImage,
                       roi: CGRect,
                       set: TemplateSet,
                       size: CGSize,
                       threshold: Float,
                       minDX: CGFloat,
                       minDY: CGFloat,
                       requireWhiteCard: Bool = false,
                       coarseThreshold: Float = 0.50,
                       flipV: Bool = true,
                       masked: Bool = false,
                       radius: Int = 2,
                       radiusX: Int? = nil) -> [Hit] {
        lastBestScore = 0
        guard let cg = image.cgImage, set.count > 0 else { return [] }

        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // v75：ROI 是基准 1334x750 像素坐标，走自适应映射（1334x750 时与原式恒等）
        let px = Self.fit(roi, W: W, H: H)
        guard px.width > 32, px.height > 32, let crop = cg.cropping(to: px) else { return [] }

        // 模板按 1334x750 标定；缩放比例由**高度**定（k = H/750）：
        // 换到 19.5:9 的机器上画面高度撑满、两侧黑边，按宽度算会把纵向多放大 20%+
        let s = H / 750.0
        let gw = Int(24 * px.width / (size.width * s))
        let gh = Int(24 * px.height / (size.height * s))
        guard gw > 30, gh > 30 else { return [] }

        // 一次绘制同时得到：归一化浮点缓冲（精算用）+ 定点积分图（块和 / 均值 / 方差）
        guard let grids = buildGrids(crop, width: gw, height: gh,
                                     withBright: requireWhiteCard, flipV: flipV)
        else { return [] }
        let buf = grids.buf
        let integral = grids.integral
        let bright = grids.bright

        let stride = gw + 1
        let ranks = set.ranks
        let n = ranks.count

        // 掩膜参数：只统计列 2..19 时，块宽 3；整窗时块宽 4
        let c0 = masked ? 2 : 0
        let cw = masked ? 18 : 24
        let blockW = cw / 6
        let blockNorm = 1 / Float(blockW * 4 * 255)
        // 掩膜后窗口变窄，白卡占比门槛要跟着放宽（K 那两张叠在一起时只有 0.60）
        let whiteRatio: Float = masked ? 0.45 : 0.65
        let coarseTpl = masked ? set.coarseMasked : set.coarse

        var coarseScore: [Float] = []
        var coarseX: [Int] = []
        var coarseY: [Int] = []
        var coarseIdx: [Int32] = []      // 每项 3 个 top rank 下标
        coarseScore.reserveCapacity(4096)
        coarseX.reserveCapacity(4096)
        coarseY.reserveCapacity(4096)
        coarseIdx.reserveCapacity(4096 * 3)

        // 粗候选点的 6x6 向量：堆上分配一次复用，避免每窗建数组 + 取地址
        let v6 = UnsafeMutablePointer<Float>.allocate(capacity: 36)
        v6.initialize(repeating: 0, count: 36)
        defer {
            v6.deinitialize(count: 36)
            v6.deallocate()
        }

        buf.withUnsafeBufferPointer { bp in
            integral.withUnsafeBufferPointer { ip in
                bright.withUnsafeBufferPointer { wip in
                    coarseTpl.withUnsafeBufferPointer { cp in
                        guard let base = bp.baseAddress,
                              let I = ip.baseAddress,
                              let T = cp.baseAddress else { return }
                        let WI: Int32Ptr? = requireWhiteCard ? wip.baseAddress : nil

                        var y = 0
                        while y + 24 <= gh {
                            var x = 0
                            while x + 24 <= gw {
                                // 白卡预筛：出牌只可能印在牌面白底上，先排除桌面/牌背/头像
                                if let wi = WI {
                                    let cnt = rectSum(wi, stride, x + c0, y, cw, 24)
                                    if Float(cnt) / Float(cw * 24) <= whiteRatio { x += 2; continue }
                                }
                                // 块和 -> 36 维缩略。积分图存的是 0...255 原值，
                                // 块和除以 blockW*4*255 才回到 0...1 灰度
                                var m: Float = 0
                                for j in 0..<6 {
                                    for i in 0..<6 {
                                        let sm = rectSum(I, stride, x + c0 + i * blockW, y + j * 4, blockW, 4)
                                        let v = Float(sm) * blockNorm
                                        v6[j * 6 + i] = v
                                        m += v
                                    }
                                }
                                m /= 36
                                var acc: Float = 0
                                for i in 0..<36 {
                                    let d = v6[i] - m
                                    acc += d * d
                                }
                                if acc <= 1e-8 { x += 2; continue }
                                let inv = 1 / sqrt(acc / 36)
                                for i in 0..<36 { v6[i] = (v6[i] - m) * inv }

                                // 与全部点数模板做 36 维点积，取前 3
                                var b1: Float = -9, b2: Float = -9, b3: Float = -9
                                var i1: Int32 = -1, i2: Int32 = -1, i3: Int32 = -1
                                var k = 0
                                while k < n {
                                    let sc = dot36(T + k * 36, UnsafePointer(v6))
                                    if sc > b1 {
                                        b3 = b2; i3 = i2
                                        b2 = b1; i2 = i1
                                        b1 = sc; i1 = Int32(k)
                                    } else if sc > b2 {
                                        b3 = b2; i3 = i2
                                        b2 = sc; i2 = Int32(k)
                                    } else if sc > b3 {
                                        b3 = sc; i3 = Int32(k)
                                    }
                                    k += 1
                                }
                                if b1 >= coarseThreshold && i1 >= 0 {
                                    coarseScore.append(b1)
                                    coarseX.append(x)
                                    coarseY.append(y)
                                    coarseIdx.append(i1)
                                    coarseIdx.append(i2)
                                    coarseIdx.append(i3)
                                }
                                x += 2
                            }
                            y += 2
                        }
                    }
                }
            }
        }

        guard !coarseScore.isEmpty else { return [] }

        // 聚类：按分数从高到低，与已保留簇距离不足就并入。
        // 手牌/出牌的点数间隔都远大于 minDX/2，不会把相邻的牌并掉。
        let order = coarseScore.indices.sorted { coarseScore[$0] > coarseScore[$1] }
        let rx = Float(minDX * s / 2)
        let ry = Float(minDY * s / 2)
        var clusterScore: [Float] = []
        var clusterX: [Int] = []
        var clusterY: [Int] = []
        var clusterIdx: [[Int32]] = []
        clusterScore.reserveCapacity(order.count / 4)

        for oi in order {
            let x = Float(coarseX[oi]), y = Float(coarseY[oi])
            var merged = false
            for c in 0..<clusterScore.count {
                if abs(x - Float(clusterX[c])) < rx && abs(y - Float(clusterY[c])) < ry {
                    merged = true
                    break
                }
            }
            guard !merged else { continue }
            clusterScore.append(coarseScore[oi])
            clusterX.append(coarseX[oi])
            clusterY.append(coarseY[oi])
            clusterIdx.append([coarseIdx[oi * 3], coarseIdx[oi * 3 + 1], coarseIdx[oi * 3 + 2]])
        }

        // 邻域精算
        var hits: [Hit] = []
        hits.reserveCapacity(clusterScore.count)
        let r = radius
        let rxr = radiusX ?? radius
        // v50：邻域放大后（出牌区 ±6 格）每个簇的开销是原来的 6 倍多。
        // 簇是按粗筛分从高到低排的，真牌面一定排在前面，所以只精算前 140 个，
        // 保证一帧的计算量有上界（约 140 x 507 x 384 ≈ 2700 万次乘加）。
        let refineCount = min(clusterScore.count, 140)

        buf.withUnsafeBufferPointer { bp in
            let fullTpl = masked ? set.masked : set.full
            fullTpl.withUnsafeBufferPointer { fp in
                guard let base = bp.baseAddress, let F = fp.baseAddress else { return }
                for c in 0..<refineCount {
                    var bestScore: Float = -9
                    var bestRank = -1
                    var bx = 0
                    var by = 0
                    for dy in -r...r {
                        for dx in -rxr...rxr {
                            let xx = clusterX[c] + dx
                            let yy = clusterY[c] + dy
                            if xx < 0 || yy < 0 || xx + 24 > gw || yy + 24 > gh { continue }
                            for idx in clusterIdx[c] where idx >= 0 {
                                let sc = masked
                                    ? nccMasked(base, gw, xx, yy, F + Int(idx) * 576)
                                    : ncc24(base, gw, xx, yy, F + Int(idx) * 576)
                                if sc > bestScore {
                                    bestScore = sc
                                    bestRank = Int(idx)
                                    bx = xx
                                    by = yy
                                }
                            }
                        }
                    }
                    if bestScore > lastBestScore { lastBestScore = bestScore }
                    guard bestRank >= 0, bestScore >= threshold else { continue }
                    hits.append(Hit(rank: ranks[bestRank], score: bestScore,
                                    centerX: (CGFloat(bx) + 12) / CGFloat(gw),
                                    centerY: (CGFloat(by) + 12) / CGFloat(gh),
                                    gx: bx, gy: by))
                }
            }
        }

        // NMS：同一张牌只保留一个点数
        hits.sort { $0.score > $1.score }
        var kept: [Hit] = []
        kept.reserveCapacity(hits.count)
        for h in hits {
            let clash = kept.contains { k in
                abs(h.centerX - k.centerX) * px.width < minDX * s &&
                abs(h.centerY - k.centerY) * px.height < minDY * s
            }
            if !clash { kept.append(h) }
        }
        return kept.sorted { $0.centerX < $1.centerX }
    }

    // MARK: - 像素到网格

    /// 一次绘制拿到三份网格数据：
    ///  - buf     : 0...1 灰度（精算 NCC 用，窗口内再各自归一化）
    ///  - integral: 0...255 灰度原值的 Int32 积分图（块和 / 窗口均值方差用）
    ///  - bright  : 「raw > 158」的二值积分图（白卡预筛用）
    ///
    /// 用整数积分图而不是浮点累加，是因为 gw*gh 最大十几万，Float 累加到十万量级后
    /// 相邻像素的差分会被尾数精度吃掉，块和会失真。整数量化后精度是 1/255，稳得多。
    private func buildGrids(_ cg: CGImage, width: Int, height: Int,
                            withBright: Bool, flipV: Bool)
        -> (buf: [Float], integral: [Int32], bright: [Int32])? {
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = ctx.data else { return nil }
        let p = data.assumingMemoryBound(to: UInt8.self)

        // 真机上 ctx.draw 出来的 data 是上下颠倒的（实测牌角标匹配分只有 0.5 左右，
        // 翻转后 0.98）。这里不靠修改 CTM，而是直接按行倒序拷贝 —— 结果确定，也不影响插值位置。
        let count = width * height
        var raw = [UInt8](repeating: 0, count: count)
        raw.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            if flipV {
                for j in 0..<height {
                    let src = (height - 1 - j) * width
                    let dstRow = j * width
                    for i in 0..<width { d[dstRow + i] = p[src + i] }
                }
            } else {
                for i in 0..<count { d[i] = p[i] }
            }
        }

        var buf = [Float](repeating: 0, count: count)
        var integral = [Int32](repeating: 0, count: (width + 1) * (height + 1))
        var bright = withBright ? [Int32](repeating: 0, count: (width + 1) * (height + 1))
                                : [Int32]()
        let stride = width + 1

        buf.withUnsafeMutableBufferPointer { b in
            guard let bp = b.baseAddress else { return }
            integral.withUnsafeMutableBufferPointer { g in
                guard let gp = g.baseAddress else { return }
                bright.withUnsafeMutableBufferPointer { w in
                    let wp: UnsafeMutablePointer<Int32>? = withBright ? w.baseAddress : nil
                    raw.withUnsafeBufferPointer { r in
                        guard let rp = r.baseAddress else { return }
                        for j in 0..<height {
                            var rowSum: Int32 = 0
                            var rowWhite: Int32 = 0
                            let srcRow = j * width
                            let gRow = (j + 1) * stride
                            let gPrev = j * stride
                            for i in 0..<width {
                                let v = rp[srcRow + i]
                                bp[srcRow + i] = Float(v) * 0.003921568627     // /255
                                let q = Int32(v)
                                rowSum += q
                                gp[gRow + i + 1] = gp[gPrev + i + 1] + rowSum
                                if let wp = wp {
                                    if v > 158 { rowWhite += 1 }   // 158/255 ≈ 0.62
                                    wp[gRow + i + 1] = wp[gPrev + i + 1] + rowWhite
                                }
                            }
                        }
                    }
                }
            }
        }
        return (buf, integral, bright)
    }

    /// v61：「中性白」积分图 —— 灰度亮（>158）**且** 颜色不花（R/G/B 极差<=46）的像素个数。
    ///
    /// v60 用的是反过来的判据：「有色像素占比 >0.45 就否掉」。这个方向是错的：
    /// 红桃/方块的点数和花色本身就是高饱和的红，一个 16x24 的角标窗口里
    /// 实测"有色占比"是 0.43~0.50（离 0.45 只差一点点），真机再做一次 P3→DeviceRGB
    /// 的色彩转换，红牌就整张过不了门 —— 用户看到的「开局几手一张都不认、
    /// 后面只认黑牌」就是这么来的（红牌全灭，黑牌 0.05 轻松过）。
    ///
    /// 正着数就稳了：牌面白底是"亮且中性"，红牌窗口里仍占 0.55 以上；
    /// 而橙金结算面板/按钮的亮像素全是饱和色，中性白只有 0.01~0.04。
    private func buildNeutralGrid(_ cg: CGImage, width: Int, height: Int, flipV: Bool) -> [Int32]? {
        let bytesPerRow = width * 4
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = ctx.data else { return nil }
        let p = data.assumingMemoryBound(to: UInt8.self)
        var nb = [Int32](repeating: 0, count: (width + 1) * (height + 1))
        let stride = width + 1
        for j in 0..<height {
            // 与灰度网格同一翻转约定（真机上 ctx.draw 出来的行是倒的）
            let srcRow = (flipV ? (height - 1 - j) : j) * bytesPerRow
            var rowSum: Int32 = 0
            let gRow = (j + 1) * stride
            let gPrev = j * stride
            for i in 0..<width {
                let o = srcRow + i * 4
                let r = Int32(p[o]), g = Int32(p[o + 1]), b = Int32(p[o + 2])
                let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                // 亮 + 中性 = 牌面白底；亮 + 饱和 = 橙金 UI，不算
                if mx > 158 && mx - mn <= 46 { rowSum += 1 }
                nb[gRow + i + 1] = nb[gPrev + i + 1] + rowSum
            }
        }
        return nb
    }

    /// CGImage -> 网格灰度（0...1，不归一化），用于帧间像素差。
    private func rawGray(_ cg: CGImage, width: Int, height: Int) -> [Float]? {        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = ctx.data else { return nil }
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        var vals = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) { vals[i] = Float(ptr[i]) / 255 }
        return vals
    }
}
