import SwiftUI
import AppKit

/// 吉祥物素材。动作帧每 0.13~0.6 秒换一张，如果每次都 NSImage(contentsOf:)
/// 就是每秒几次读盘 200KB+，所以统一走内存缓存。
///
/// 素材按形象分目录：`Resources/mascots/{style}/{pose}.png`。
/// 一个形象 13~16 张，四个形象平铺在 Resources 根目录时是近 60 个同前缀文件，
/// 加第五个形象就彻底没法扫了。
enum MascotAssets {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(style: String, pose: String) -> NSImage? {
        let key = "\(style)/\(pose)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = load(style: style, pose: pose) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    private static func load(style: String, pose: String) -> NSImage? {
        // 正常路径：.app bundle 里的子目录
        if let url = Bundle.main.url(forResource: pose, withExtension: "png",
                                     subdirectory: "mascots/\(style)"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        // 兜底：Tools/ 下的测试工具是裸可执行文件，没有 bundle 结构，
        // 此时 Bundle.main.resourcePath 就是可执行文件所在目录，直接拼路径。
        guard let root = Bundle.main.resourcePath else { return nil }
        return NSImage(contentsOfFile: "\(root)/mascots/\(style)/\(pose).png")
    }
}

enum ReminderStage {
    case sitting
    case stretching
}

enum ReminderUrgency {
    case soft
    case strong
    /// 强提醒之后还是不理：卡片开始缓慢跟着光标走。
    /// 这是最后一档，再往上就只剩「不让人用电脑」了，那条线不走。
    case ultimate
}

/// 视线方向。以头像中心为原点，按鼠标所在方位判定。
enum GazeDirection {
    case center
    case left
    case right
    case up
    case down

    var pose: MascotPose? {
        switch self {
        case .center: return nil
        case .left: return .gazeLeft
        case .right: return .gazeRight
        case .up: return .gazeUp
        case .down: return .gazeDown
        }
    }
}

final class ReminderModel: ObservableObject {
    @Published var stage: ReminderStage = .sitting
    @Published var urgency: ReminderUrgency = .soft
    @Published var minutes: Int = 60
    /// 因为开会被压后补发的提醒
    @Published var deferred: Bool = false
    /// 五分钟前点过「我去走走了」，但手一直没停 —— 卡片要自己解释为什么又来了
    @Published var returnedSoon: Bool = false
    /// 被戳之后临时顶替标题的那句话，几秒后自动清空
    @Published var pokedLine: String?
    /// 面板是否在屏幕上。隐藏时停掉常驻动画，别对着不可见的视图烧电。
    @Published var visible = false
    /// 当前视线方向，由 AppDelegate 按鼠标位置更新
    @Published var gaze: GazeDirection = .center
    /// 这一轮已经推掉了几次「再等 N 分钟」，由 AppDelegate 从判定机同步过来
    @Published var snoozeStreak: Int = 0
    /// 今天第几次提醒，**从 0 开始**。用来轮换文案，见 `Copy`
    @Published var copyVariant: Int = 0
    /// 宠物的显示帧变了。AppDelegate 拿它去把整块视图标脏——
    /// SwiftUI 换图只标脏新图那一块，旧帧露在外面的像素没人擦，就是重影。
    var onFrameChanged: (() -> Void)?
    /// 会开太久兜底放的这一次（会议还在进行中）
    @Published var duringMeeting: Bool = false

    /// 「再等一会儿」最多给几次。
    ///
    /// 不是拍脑袋定的数：一次 snooze 把累计往回拨 5 分钟，三次就是 15 分钟，
    /// 已经是「我手头这点事马上完」能用的全部额度了。再给下去，
    /// 90 分钟的强提醒会被无限推迟——那正是这个工具唯一不能失守的地方。
    static let maxSnoozeStreak = 3

    var canSnooze: Bool { snoozeStreak < Self.maxSnoozeStreak }

    /// 这一轮还剩几次「再等」。写在按钮上——原来只有点满之后的解释文案，
    /// 用户点之前根本不知道有额度这回事。
    var remainingSnooze: Int { max(0, Self.maxSnoozeStreak - snoozeStreak) }
}

/// 被戳时说的短句。都控制在 8 字内，标题一行放得下。
enum PokeLines {
    static let all = [
        "戳我干嘛",
        "别戳啦",
        "去倒杯水吧",
        "戳了也不管用",
        "手放下，站起来",
        "我还在这儿呢"
    ]

    static func random() -> String {
        all.randomElement() ?? "戳我干嘛"
    }
}

struct MascotCard: View {
    @ObservedObject var model: ReminderModel
    @ObservedObject var animator: MascotAnimator
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var habits = Habits.shared

    var onRest: () -> Void
    var onSnooze: () -> Void
    /// 默认空实现：这是一条纯 UI 回调，加必填参数会把 Tools/ 下六个
    /// 拿卡片做夹具的小工具全部变成编译不过（WanderTest / GifShot /
    /// WindowShot / PokeTest / GazeTest / FullscreenTest）。
    var onPause: () -> Void = {}
    var onPoke: () -> Void

    @State private var pulse = false
    /// 待机层的呼吸起伏（常驻）
    @State private var breathe = false
    /// 待机层的重心摆动，和呼吸错开周期，避免两条动画同频显得像机械振动
    @State private var sway = false
    /// 被戳时的整体下压反馈
    @State private var poked = false

    static let shadowPad: CGFloat = 28

    private var alertColor: Color { Color(red: 0.72, green: 0.24, blue: 0.04) }

    /// 终极提醒用的深红。强提醒是橙、终极是红——颜色本身就说明「又升了一档」，
    /// 不靠文案去解释。
    private var ultimateColor: Color { Color(red: 0.66, green: 0.13, blue: 0.10) }

    private var titleColor: Color {
        switch model.urgency {
        case .ultimate: return ultimateColor
        case .strong: return alertColor
        case .soft: return model.stage == .stretching
            ? alertColor
            : Color(red: 0.11, green: 0.11, blue: 0.12)
        }
    }

    private var cardFill: Color {
        switch model.urgency {
        case .ultimate: return Color(red: 0.998, green: 0.945, blue: 0.925)
        case .strong: return Color(red: 1.0, green: 0.965, blue: 0.918)
        // 软提醒原来是近乎纯白（0.998/0.996/0.990），去掉宠物底下的圆盘之后
        // 白底会把整张卡片和桌面糊成一片。给一层极浅的冷色：和主按钮的蓝
        // 同色系、不抢注意力，又不至于像「没有颜色」。
        case .soft: return Color(red: 0.941, green: 0.963, blue: 0.996)
        }
    }

    private var strokeColor: Color {
        switch model.urgency {
        case .ultimate:
            return ultimateColor.opacity(pulse ? 0.95 : 0.35)
        case .strong:
            return Color(red: 0.85, green: 0.42, blue: 0.10).opacity(pulse ? 0.85 : 0.25)
        case .soft:
            return Color.black.opacity(0.08)
        }
    }

    /// 主按钮底色。面板永远是 non-activating、不成为 key window，
    /// 系统 .borderedProminent 会按「窗口未激活」渲染成浅底浅字（等于看不见），
    /// 所以按钮外观全部自绘，不依赖系统样式。
    private var primaryFill: Color {
        switch model.urgency {
        case .ultimate: return Color(red: 0.72, green: 0.16, blue: 0.12)
        case .strong: return Color(red: 0.78, green: 0.30, blue: 0.05)
        case .soft: return Color(red: 0.13, green: 0.44, blue: 0.90)
        }
    }

    private var title: String {
        // 被戳之后先用一句话顶替标题，几秒后由 AppDelegate 清空
        if let line = model.pokedLine { return line }
        if model.returnedSoon { return "你好像没走开" }
        if model.urgency == .ultimate { return "我就跟着你了" }
        // 会中兜底和会后补发是两件事：前者会议还在开，写「刚才在开会吧」就是错的
        if model.duringMeeting { return "这会开挺久了吧" }
        if model.deferred { return "刚才在开会吧？" }
        if model.urgency == .strong { return "已经 \(model.minutes) 分钟了" }
        if model.stage == .sitting {
            // 连续坚持到老友模式之后，语气从「提醒」变成「招呼」
            return habits.friendMode
                ? "又到 \(model.minutes) 分钟啦"
                : "你已经坐了 \(model.minutes) 分钟"
        }
        // 这一条是真的在问话，所以会免疫——轮换。
        // 其余几条标题带数字或在陈述状态，不轮换（数字本身每次都不一样）。
        return Copy.pick(Copy.stretchingTitle, model.copyVariant)
    }

    private var subtitle: String {
        // 别写「你没动」那种指责；点一下按钮的人确实想休息，只是没走成
        if model.returnedSoon { return Copy.pick(Copy.returnedSoon, model.copyVariant) }
        // 终极提醒不再讲道理，只讲条件：站起来，我就停。
        // 「跟着你」不是威胁，是字面描述——它真的会跟着光标走。
        if model.urgency == .ultimate { return Copy.pick(Copy.ultimate, model.copyVariant) }
        if model.duringMeeting { return Copy.pick(Copy.duringMeeting, model.copyVariant) }
        if model.deferred { return Copy.pick(Copy.deferred, model.copyVariant) }
        if model.urgency == .strong { return Copy.pick(Copy.strong, model.copyVariant) }
        if model.stage == .sitting {
            return habits.friendMode
                ? "老地方见，起来走两步\n我一直在这儿"
                : Copy.pick(Copy.softSitting, model.copyVariant)
        }
        return Copy.pick(Copy.stretching, model.copyVariant)
    }

    /// 各形象构图比例不同，塞进正方形头像区后的视觉占比差别很大。
    /// B 是横卧构图（宽高约 2:1），等比缩放后高度只用一半，需要放大取景。
    /// D 的坐姿帧里椅子的五条腿占掉了下半张图，不放大的话猫头鹰本体
    /// 只有盒子的一半高，比橘猫显小一圈。
    ///
    /// **上限是 126/112 ≈ 1.12。** 宠物底下那个圆盘去掉之后，「放大到越界、
    /// 让圆形把它裁掉」这条路就走不通了——裁出来是一条直边，像被刀切过。
    /// B 原来 1.45（162pt 宽，左右各越界 18pt），现在 1.10，几乎正好填满盒子。
    private var mascotZoom: CGFloat {
        switch prefs.mascotStyle {
        case "b": return 1.10
        case "d": return 1.30
        case "a": return 1.0
        default: return 1.0
        }
    }

    private var mascotOffset: CGSize {
        switch prefs.mascotStyle {
        case "b": return CGSize(width: 2, height: -8)
        case "d": return CGSize(width: 0, height: 2)
        default: return .zero
        }
    }

    /// 某个形象缺这个姿态的素材时，退到语义最接近的一张，避免整段动画哑掉。
    private func fallbackName(for pose: MascotPose) -> String {
        switch pose {
        case .up: return "up"
        case .stand: return "up"
        case .sitdown: return "sit"
        // 水獭（趴着）和小熊（坐在地上）没有椅子，本来就没有「从椅子上起身」
        // 这个动作，退到站定即可
        case .standup: return "stand"
        // 只有猫头鹰有振翅素材，其它形象退到语义最接近的展翅/站定
        case .flap1: return "up"
        case .flap2: return "stand"
        // 某个形象还没画视线素材时退回普通坐姿，不会出现空白圆圈
        case .gazeLeft, .gazeRight, .gazeUp, .gazeDown: return "sit"
        default: return "sit"
        }
    }

    /// 表情层覆盖：本体眨眼时只把这一帧换成闭眼图，不动 pose。
    /// blink 素材是坐姿，站着时套用会跳回坐姿，所以只在坐姿上放。
    ///
    /// 视线跟随同理，只覆盖坐姿。站着/伸懒腰/打拳时忽略朝向——
    /// 那些姿态是整体构图变化，硬套一张坐姿视线图会直接穿帮。
    private var displayPose: MascotPose {
        guard animator.pose == .sit else { return animator.pose }
        if animator.eyeClosed { return .blink }
        if let gazePose = model.gaze.pose { return gazePose }
        return .sit
    }

    private func image(for pose: MascotPose) -> NSImage? {
        let style = prefs.mascotStyle
        let candidates = [pose.rawValue, fallbackName(for: pose)]
        for name in candidates {
            if let image = MascotAssets.image(style: style, pose: name) {
                return image
            }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 10) {
            // 头像做成真 Button 而不是 onTapGesture：
            // 面板开了 isMovableByWindowBackground，非控件的点击会被窗口拖动吞掉。
            // Button 会被 AppKit 识别为控件，优先级高于背景拖动。
            Button(action: handlePokeTap) {
                ZStack {
                    // 不透明底，颜色就是卡片底色 —— 肉眼看不出，但它是「擦除」的唯一手段。
                    //
                    // 透明面板上的旧像素之所以会留下来，是因为「这张图没有内容的那块」
                    // 从来没人往上画东西。铺一层实色底，每次重画都会把整块区域重新涂一遍，
                    // 上一帧的猫就盖掉了。
                    cardFill
                    // 不透明底，颜色就是卡片底色 —— 肉眼看不出，但它是「擦除」的唯一手段。
                    //
                    // 透明面板上的旧像素之所以会留下来，是因为「这张图没有内容的那块」
                    // 从来没人往上画东西。铺一层实色底，每次重画都会把整块区域重新涂一遍，
                    // 上一帧的猫就盖掉了。
                    cardFill
                    // 这里原来垫了一个 126pt 的米色圆盘当「头像底」。
                    // 去掉之后宠物直接坐在卡片底色上，整张卡片就是它的背景 ——
                    // 圆盘那一圈边界本来就是多余的，只会把一张整卡切成
                    // 「头像区 / 文字区」两块。
                    ZStack {
                        if let image = image(for: displayPose) {
                            Image(nsImage: image)
                                // 素材 512px 要塞进 112pt（@2x 是 224pt 的 1.3 倍 ≈ 291px），
                                // 縮小采样交给高质量插值，否则毛发边缘会糊成一片。
                                .interpolation(.high)
                                .antialiased(true)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 112, height: 112)
                                // 换图不吃动画，硬切。
                                //
                                // 2D 逐帧本来就该硬切：AI 生成的多帧不是真正的中间帧，
                                // 两张姿态图叠在一起会被看成「两只动物闪一下」，
                                // 比硬切难看得多。这里用 `.animation(nil, value:)`
                                // 而不是 `.transaction { $0.animation = nil }`——
                                // 后者会连待机层的呼吸/摆动一起吃掉，实测抓帧
                                // 呼吸位移直接变成 0。
                                .animation(nil, value: displayPose)
                                // 注：不要给 Image 加 `.id(displayPose)` 来「强制重建」。
                                // 试过，它确实能让每次换帧都重建视图，但重建会把
                                // 外层的 repeatForever 动画一起掐断 —— 实测切成站姿后
                                // 呼吸位移恒为 0，直到下一次重建才恢复，观感就是
                                // 「站起来之后变成一张静止图片」。残影要在窗口层解决
                                // （见 AppDelegate 里的 layerContentsRedrawPolicy），
                                // 不能靠重建视图。
                        }
                    }
                    // 不做交叉淡入。AI 生成的多帧不是真正的中间帧，
                    // 两张姿态图叠 85ms 在 126pt 里会被看成「两只动物闪一下」，
                    // 比硬切难看得多。2D 逐帧动画本来就该硬切。
                    //
                    // 待机层：浮沉 + 微横移。**只用平移，不用缩放也不用旋转。**
                    // 缩放和旋转会让整张图每一帧都重新插值，在 126pt 里表现为整体发虚、
                    // 毛发边缘出现第二层轮廓（旧版绕底部转 ±0.9° 就是这么糊的）；
                    // 平移在整数像素下只是搬纹理，零重采样，图永远 1:1 清晰。
                    // 幅度取整数，@2x 下正好落在物理像素上。
                    .offset(x: sway ? 1 : -1, y: breathe ? -2 : 0)
                    .modifier(ZoomIfNeeded(zoom: mascotZoom))
                    .offset(mascotOffset)
                }
                // 画布给到 146，但布局仍只占 126。
                //
                // 原来这里 126 包 126、再用圆角矩形裁掉边角。问题是猫头鹰的 zoom 是 1.30，
                // 实测它的内容比盒子高 7pt、flap1（振翅）横向再多 8pt —— 于是几乎每一帧
                // 都在被这条 clip 切：上下各掉 3.4pt，呼吸动画往上一飘，头顶那块就没了。
                // 「不许溢出盒子」这条规矩本身没错，错在盒子比内容小。
                //
                // 现在给 20pt 余量（每边 10），恰好覆盖实测最大越界 + 呼吸位移 ±2pt；
                // 外面的 .frame(126) 保证卡片的纵向排版一点没变。
                .frame(width: 146, height: 146)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .frame(width: 126, height: 126)
                .contentShape(Rectangle())
            }
            .buttonStyle(BareButtonStyle())
            .padding(.top, 2)

            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(titleColor)

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 0.42, green: 0.41, blue: 0.39))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 5) {
                Button(action: onRest) {
                    Text("我去走走了")
                }
                .buttonStyle(PrimaryButtonStyle(color: primaryFill))

                if model.canSnooze {
                    Button(action: onSnooze) {
                        Text("再等 \(prefs.snoozeMinutes) 分钟（剩 \(model.remainingSnooze) 次）")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                } else {
                    // 位置留着、只是不再给按钮：卡片是固定 292pt 高的，
                    // 少一个控件不会让它变矮，只会空出一块——那比明说更奇怪。
                    // 这句话的作用是解释「按钮去哪了」，而不是补一个更狠的按钮。
                    Text("推了 \(ReminderModel.maxSnoozeStreak) 次了，这次我真的不走")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(red: 0.55, green: 0.54, blue: 0.51))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }

                // 开会时最想要的动作其实不是「再等 5 分钟」，是「这一小时别烦我」。
                // 这个动作原来只存在于菜单栏，而卡片是唯一会跑到你面前的东西。
                Button(action: onPause) {
                    Text("我在开会，暂停 1 小时")
                        .font(.system(size: 11))
                        .foregroundColor(Color(red: 0.46, green: 0.45, blue: 0.42))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(0.9)
            }
            .padding(.top, 1)
        }
        .padding(18)
        .frame(width: 286, height: 316)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(cardFill)
                .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(strokeColor, lineWidth: model.urgency == .soft ? 0.5 : 1.6)
        )
        .scaleEffect(poked ? 0.965 : 1)
        // 四周留出阴影绘制空间，否则窗口边界会把柔边和圆角切出生硬直角
        .padding(Self.shadowPad)
        .onAppear {
            syncPulse()
            if model.visible { startIdleMotion() }
        }
        .onChange(of: model.urgency) { _ in syncPulse() }
        .onChange(of: displayPose) { _ in model.onFrameChanged?() }
        .onChange(of: model.visible) { visible in
            // 面板 orderOut 之后不该继续跑重复动画，纯烧电
            if visible { startIdleMotion() } else { stopIdleMotion() }
            // 重新显示时按当前强度把描边呼吸装回去；隐藏时这里也会把它收掉
            syncPulse()
        }
    }

    /// 被戳：整体下压 4%，松回去的时候带一点回弹
    private func handlePokeTap() {
        withAnimation(.easeOut(duration: 0.09)) { poked = true }
        withAnimation(.easeOut(duration: 0.24).delay(0.09)) { poked = false }
        onPoke()
    }

    /// 待机层：浮沉与重心微移。两条动画周期故意错开（2.9s / 5.3s），
    /// 同周期会让两个方向同时到极点，看起来像整体在机械振动。
    ///
    /// 两者都只驱动 `offset`（平移），不碰缩放和旋转 —— 见 body 里的注释，
    /// 缩放/旋转会让整张图持续重新插值，肉眼就是发虚和边缘重影。
    private func startIdleMotion() {
        withAnimation(.easeInOut(duration: 2.9).repeatForever(autoreverses: true)) {
            breathe = true
        }
        withAnimation(.easeInOut(duration: 5.3).repeatForever(autoreverses: true)) {
            sway = true
        }
    }

    private func stopIdleMotion() {
        // pulse 也必须一起停。
        //
        // 它是 strokeColor 的 repeatForever：只要强度不是 soft，syncPulse 就会起一条
        // 无限循环。面板 orderOut 之后这条动画不会自己结束，AppKit 仍然按帧 flush
        // display cycle、整棵 SwiftUI 树重新 layout + render —— 实测常驻空转
        // 5–6% CPU 就是它，而且能这么烧好几天没人发现。
        //
        // 注意用有限时长的动画去改 pulse，才能把 repeatForever 顶掉；
        // 直接赋值不行（值没变，动画还在）。
        withAnimation(.linear(duration: 0.08)) {
            breathe = false
            sway = false
            pulse = false
        }
    }

    /// 呼吸式描边只在强提醒和终极提醒时跑。之前无条件 repeatForever，
    /// 等于让 SwiftUI 在卡片整个可见期间持续 60fps 重绘，纯浪费电。
    private func syncPulse() {
        // 面板不在屏幕上就别起呼吸描边——理由见 stopIdleMotion
        guard model.visible else {
            withAnimation(.linear(duration: 0.08)) { pulse = false }
            return
        }
        if model.urgency != .soft {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                pulse = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.12)) { pulse = false }
        }
    }
}

/// 只在真要放大时才叠一层变换。
///
/// `.scaleEffect(1)` 看着是空操作，但 SwiftUI 仍会为它创建变换层 ——
/// 在 isOpaque = false 的透明面板上，多一层合成就多一个可能残留旧内容
/// 的环节。橘猫（a）和柴犬（e）的 zoom 都是 1.0，走无变换分支。
private struct ZoomIfNeeded: ViewModifier {
    let zoom: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if zoom == 1 {
            content
        } else {
            content.scaleEffect(zoom)
        }
    }
}

/// 只保留点击行为、不加任何视觉修饰的按钮样式。
/// 头像自己已经用 poked 状态做了按下反馈，不需要系统再压一层。
private struct BareButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// 主按钮：实心填充 + 白色粗体，任何窗口状态下的观感都一致。
private struct PrimaryButtonStyle: ButtonStyle {
    var color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(color)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .opacity(configuration.isPressed ? 0.82 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
    }
}

/// 次按钮：无填充的浅灰小字，和主按钮形成明确层级。
private struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5))
            .foregroundColor(Color(red: 0.55, green: 0.54, blue: 0.51))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

/// 提醒文案。每一档备几套，按「今天第几次提醒」轮换。
///
/// 为什么要有备选：同一个位置反复出现同一句话，第三遍就只剩「哦，又来了」。
/// 劝阻类文案靠的是**被说中**，不是**被看到**——一旦成了背景音乐，它就不再
/// 起作用，而用户还占着一个「我已经提醒过了」的心理额度。
///
/// 套数定在 3：再多，语气就开始不一致，读者反而记不住这个工具是什么调子。
/// 三条里的第一条都是原来的原文，保证升级后老用户第一眼不觉得变味。
///
/// 写文案的三条规矩（延续卡片上原有的口径）：
/// 1. 不指责。「你没动」是审判，「起来走两步」是建议
/// 2. 不用感叹号堆情绪，一串感叹号只会显得心虚
/// 3. 每条都要有一个具体的动作或时长，别只喊口号
enum Copy {
    /// 取第 index 套，越界自动绕回。索引可以是负的（防御）
    static func pick(_ options: [String], _ index: Int) -> String {
        guard !options.isEmpty else { return "" }
        let n = options.count
        return options[((index % n) + n) % n]
    }

    // MARK: 软提醒 · 还坐着

    static let softSitting = [
        "起身走两步、喝口水\n五分钟就缓过来了",
        "这一个小时你一直没起身\n现在站起来，就两分钟",
        "坐满一小时了\n先起来走一圈再回来继续",
    ]

    // MARK: 软提醒 · 已经在伸懒腰

    static let stretchingTitle = [
        "喂——还在坐？",
        "都站起来了",
        "腿麻了吧？",
    ]

    static let stretching = [
        "再不动一动\n我可要自己走开了",
        "别急着坐回去\n站够两分钟再落座",
        "这会儿多站一会儿\n待会儿坐下更舒服",
    ]

    // MARK: 强提醒

    static let strong = [
        "站起来走一圈，只要两分钟",
        "这个小时你还没起来过\n现在是个好机会",
        "脖子和腰都在硬扛\n起来抻一下",
    ]

    // MARK: 终极提醒

    static let ultimate = [
        "站起来两分钟\n我立刻走开",
        "我不走，你走\n两分钟就够",
        "最后一次好好说\n起来，我就消失",
    ]

    // MARK: 会开太久，兜底放的这一次（会议还在进行）

    static let duringMeeting = [
        "起身站一下，不耽误开会",
        "麦关着的时候\n起来抻两分钟",
        "坐着听也是听\n站着听也是听",
    ]

    // MARK: 开会/静默之后补发

    static let deferred = [
        "会议结束了，先把欠的休息补上",
        "刚才在开会吧\n那现在补一次",
        "会开完了\n站起来两分钟再坐",
    ]

    // MARK: 点了「我去走走了」但手没停

    static let returnedSoon = [
        "刚才那次没算数\n这回真的站起来走走",
        "手还放在键盘上\n这次不算数",
        "没离开座位就不算休息\n再来一次",
    ]
}
