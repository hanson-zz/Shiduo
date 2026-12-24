import AppKit
import Combine
import SwiftUI

/// 小小的「PRO」胶囊，标在 Pro 功能旁边。
struct ProBadge: View {
    var body: some View {
        Text("PRO")
            .font(.system(size: 9, weight: .heavy, design: .rounded))
            .tracking(0.5)
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.62, blue: 0.25), Color(red: 0.93, green: 0.33, blue: 0.55)],
                        startPoint: .leading, endPoint: .trailing
                    )
                )
            )
            .fixedSize()
    }
}

/// 打开拾掇 Pro 介绍页（独立窗口，主窗口关着时也能弹）。所有「没解锁时点了弹付费页」的入口都用它。
@MainActor
enum ProPaywall {
    static func open() {
        NSApp.activate(ignoringOtherApps: true)
        LicenseManager.shared.showPaywall = true
    }
}

/// 菜单项标题：已解锁（含试用中）只显示标题；没解锁时标题后面加「· Pro」和小锁，和文件右键菜单一样。
struct ProMenuLabel: View {
    let title: String
    var systemImage: String? = nil

    var body: some View {
        if LicenseManager.shared.isPro {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        } else {
            Label {
                Text(title) + Text(verbatim: "  · Pro")
            } icon: {
                Image(systemName: "lock.fill")
            }
        }
    }
}

/// 没解锁时：控件照样显示（灰掉），但点它不再「没反应」，而是弹出拾掇 Pro 介绍页。
private struct ProLockedModifier: ViewModifier {
    let locked: Bool

    func body(content: Content) -> some View {
        content
            .disabled(locked)
            .overlay {
                if locked {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { ProPaywall.open() }
                        .help(String(localized: "拾掇 Pro 功能，点一下了解 Pro"))
                }
            }
    }
}

extension View {
    /// locked 为 true 时：灰掉 + 点一下弹付费页（设置里的 Pro 开关、选择器都用它，不再悄悄灰着）。
    func proLocked(_ locked: Bool) -> some View {
        modifier(ProLockedModifier(locked: locked))
    }
}

/// Pro 功能清单，付费页和设置页共用。
enum ProFeature: CaseIterable, Identifiable {
    case autoOrganize
    case organizeDownloads
    case cleanupReminder
    case photoSearch
    case volumes
    case menuBar
    case floatingShelf
    case fileReminder
    case quickPick
    case moveOut
    case savedSearch
    case folderIcon
    case mediaTools
    case uninstaller
    case imageTools
    case archiveBrowse
    case renamePlus
    case fileTemplates
    case dualPane
    case fontArchive
    case fontSets
    case fontInspector
    case customMenus
    case appIcons
    case folderBackup
    /// 项目工作区（放行规则集中在 WorkspaceAccess）。
    case workspace
    /// AI 智能整理（放行规则集中在 AIOrganizeGate / AIOrganizeAccess）。
    case aiOrganize

    var id: Self { self }

    var title: String {
        switch self {
        case .autoOrganize: return String(localized: "自动整理规则")
        case .organizeDownloads: return String(localized: "一键整理下载")
        case .cleanupReminder: return String(localized: "定时清理提醒")
        case .photoSearch: return String(localized: "按画面内容搜索照片")
        case .volumes: return String(localized: "外接磁盘")
        case .menuBar: return String(localized: "菜单栏小助手")
        case .floatingShelf: return String(localized: "刘海 / 悬浮暂存架")
        case .fileReminder: return String(localized: "文件提醒")
        case .quickPick: return String(localized: "数字键直达")
        case .moveOut: return String(localized: "大文件搬家")
        case .savedSearch: return String(localized: "保存搜索")
        case .folderIcon: return String(localized: "文件夹换装")
        case .mediaTools: return String(localized: "拖进来就转换")
        case .uninstaller: return String(localized: "卸载 App 连残留一起清")
        case .imageTools: return String(localized: "图片工具：拼图、美化、标注、抠图、AI 放大")
        case .archiveBrowse: return String(localized: "压缩包浏览")
        case .renamePlus: return String(localized: "批量改名增强")
        case .fileTemplates: return String(localized: "新建文件模板")
        case .dualPane: return String(localized: "双栏浏览")
        case .fontArchive: return String(localized: "字体压缩存放 / 搬到移动硬盘")
        case .fontSets: return String(localized: "字体集与项目绑定")
        case .fontInspector: return String(localized: "字体细节：字符表 / OpenType 特性 / 可变字体")
        case .customMenus: return String(localized: "自定义右键菜单与快捷键")
        case .appIcons: return String(localized: "备选应用图标")
        case .folderBackup: return String(localized: "文件夹备份到硬盘")
        case .workspace: return String(localized: "项目工作区")
        case .aiOrganize: return String(localized: "AI 智能整理")
        }
    }

    var detail: String {
        switch self {
        case .autoOrganize: return String(localized: "下载文件夹里的安装包、截图、发票自动归位")
        case .organizeDownloads: return String(localized: "先看每个文件会去哪儿，确认后一次按类型归好，可撤销")
        case .cleanupReminder: return String(localized: "每周提醒一次：本周可以腾出多少空间")
        case .photoSearch: return String(localized: "搜「猫」「海边」「收据」，在本机识别照片画面")
        case .volumes: return String(localized: "在侧边栏里直接浏览移动硬盘、U 盘")
        case .menuBar: return String(localized: "剩余空间、最近下载、快速搜索，一点就到")
        case .floatingShelf: return String(localized: "拖着文件碰到刘海或屏幕边缘，就有地方先放一下")
        case .fileReminder: return String(localized: "右键「提醒我处理…」，到点或打开微信时提醒你")
        case .quickPick: return String(localized: "⌃⌘1–0 拷贝最近 10 个文件，到哪都能 ⌘V 粘贴")
        case .moveOut: return String(localized: "大文件一键搬到移动硬盘、NAS 或网盘，原处留替身，双击照样打开")
        case .savedSearch: return String(localized: "把「上周超过 5MB 的 PDF」这样的搜索存到侧边栏，自动更新")
        case .folderIcon: return String(localized: "给文件夹换颜色或主题插画，盖上图标或 emoji，访达里直接看得到")
        case .mediaTools: return String(localized: "压缩视频、做 GIF、剪片段、多个文件合并成 PDF，全在本机")
        case .uninstaller: return String(localized: "列出 App 留在资源库里的偏好、缓存和数据，一起移到废纸篓，可恢复")
        case .imageTools: return String(localized: "长截图自动去重叠拼接，宫格、瀑布流、水印；本机去背景；截图加渐变背景和阴影")
        case .archiveBrowse: return String(localized: "双击 zip、tar.gz 像文件夹一样看里面有什么，空格预览，只解压需要的几个")
        case .renamePlus: return String(localized: "常用预设一点就用、存自己的预设，正则查找替换（$1 引用），重名和非法名字先标红")
        case .fileTemplates: return String(localized: "右键「新建文件 ▸」：文本、Markdown、脚本……模板文件夹里放什么就能新建什么")
        case .dualPane: return String(localized: "左右双栏或上下排，两栏各走各的；拖过去就移动，一键拷贝 / 移动到另一栏")
        case .fontArchive: return String(localized: "停用的字体打成 zip 省一半空间，或搬到移动硬盘，清单记着，随时取回")
        case .fontSets: return String(localized: "按客户、品牌建字体集，一键临时启用（注销后自动停用）；绑定项目文件夹，打开项目就启用")
        case .fontInspector: return String(localized: "看字体里有哪些字，搜索、拷贝、导出 SVG；开关连字、旧式数字、分数等 OpenType 特性；拖滑块调可变字体，一键复制 CSS；彩色字体换调色板")
        case .customMenus: return String(localized: "右键菜单留哪些、什么顺序、收进子菜单由你定；菜单快捷键随便改，撞键当场提示，可一键交换")
        case .appIcons: return String(localized: "拾掇的图标换一款，「应用程序」和程序坞里都跟着变：小熊猫、节日、笑脸小电脑等 28 款，设置 › 外观 里点一下就换")
        case .folderBackup: return String(localized: "Mac 文件夹配对移动硬盘，插上就提示有几个新文件要备份；先预览，只从 Mac 拷到硬盘，默认不删硬盘上的文件")
        case .workspace: return String(localized: "把桌面、iCloud 云盘、移动硬盘上同一个项目的文件夹放进一个工作区，一眼看到数量、最近文件和分类；只记位置，不移动原文件")
        case .aiOrganize: return String(localized: "按你定的主题给下载、桌面里的散文件出整理建议，每条都写明判断依据；只建议、不移动，全在本机")
        }
    }

    var symbol: String {
        switch self {
        case .autoOrganize: return "wand.and.stars"
        case .organizeDownloads: return "arrow.down.doc"
        case .cleanupReminder: return "bell.badge"
        case .photoSearch: return "eye"
        case .volumes: return "externaldrive"
        case .menuBar: return "menubar.rectangle"
        case .floatingShelf: return "tray.and.arrow.down"
        case .fileReminder: return "alarm"
        case .quickPick: return "number.square"
        case .moveOut: return "shippingbox.and.arrow.backward"
        case .savedSearch: return "folder.badge.gearshape"
        case .folderIcon: return "paintpalette"
        case .mediaTools: return "film.stack"
        case .uninstaller: return "xmark.app"
        case .imageTools: return "wand.and.rays"
        case .archiveBrowse: return "doc.zipper"
        case .renamePlus: return "character.cursor.ibeam"
        case .fileTemplates: return "doc.badge.plus"
        case .dualPane: return "rectangle.split.2x1"
        case .fontArchive: return "archivebox"
        case .fontSets: return "f.cursive"
        case .fontInspector: return "rectangle.and.text.magnifyingglass"
        case .customMenus: return "contextualmenu.and.cursorarrow"
        case .appIcons: return "app.badge"
        case .folderBackup: return "externaldrive.badge.timemachine"
        case .workspace: return "square.stack.3d.up"
        case .aiOrganize: return "sparkles.rectangle.stack"
        }
    }

    var tint: Color {
        switch self {
        case .autoOrganize: return .purple
        case .organizeDownloads: return .blue
        case .cleanupReminder: return .orange
        case .photoSearch: return .pink
        case .volumes: return .blue
        case .menuBar: return .teal
        case .floatingShelf: return .indigo
        case .fileReminder: return .red
        case .quickPick: return .green
        case .moveOut: return .cyan
        case .savedSearch: return .yellow
        case .folderIcon: return .orange
        case .mediaTools: return .purple
        case .uninstaller: return .red
        case .imageTools: return .pink
        case .archiveBrowse: return .purple
        case .renamePlus: return .green
        case .fileTemplates: return .blue
        case .dualPane: return .teal
        case .fontArchive: return .brown
        case .fontSets: return .indigo
        case .fontInspector: return .purple
        case .customMenus: return .mint
        case .appIcons: return .cyan
        case .folderBackup: return .green
        case .workspace: return .indigo
        case .aiOrganize: return .mint
        }
    }
}

/// 拾掇 Pro 介绍页：功能清单、开始试用、购买、输入授权码。
struct PaywallView: View {
    @EnvironmentObject private var license: LicenseManager
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 10) {
                Text("拾掇 Pro")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                ProBadge()
                Spacer()
                Button {
                    close()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            Text("浏览、搜索、清理、暂存架这些免费功能，永远免费。Pro 再多给你几样省心的帮手，所有处理仍然只在这台 Mac 上完成。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ProPriceLine()

            ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(ProFeature.allCases) { feature in
                    HStack(spacing: 12) {
                        TintedIcon(symbol: feature.symbol, tint: feature.tint, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(feature.title).fontWeight(.semibold)
                            Text(feature.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 430)
            .glassCard(tint: .orange, radius: 16)

            HStack(spacing: 6) {
                Image(systemName: license.isPro ? "checkmark.seal.fill" : "info.circle")
                    .foregroundStyle(license.isPro ? Color.green : Color.secondary)
                Text(license.statusText)
                    .font(.callout.weight(.medium))
            }

            HStack(spacing: 10) {
                if license.canStartTrial {
                    Button {
                        license.startTrial()
                        close()
                    } label: {
                        Text("开始 \(LicenseConfig.trialDays) 天免费试用")
                            .frame(minWidth: 150)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .help("不用注册，也不用填付款信息")
                }
                Button {
                    NSWorkspace.shared.open(LicenseConfig.buyURL)
                } label: {
                    Text("购买 Pro · \(ProPricing.price)")
                        .frame(minWidth: 120)
                }
                .controlSize(.large)
                .buttonStyle(.bordered)
            }
            if license.canStartTrial {
                Text("试用不用注册，也不用填付款信息；只有点了上面的按钮才开始计时。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !license.isActivated {
                LicenseKeyField(key: $key)
            } else if license.needsOnlineCheck {
                VStack(alignment: .leading, spacing: 6) {
                    Text("这台 Mac 已经激活，但离线太久或系统时间不对，需要联网校验一次授权。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("立即校验") {
                            Task { await license.verifyNow() }
                        }
                        .disabled(license.isWorking)
                        if license.isWorking { ProgressView().controlSize(.small) }
                    }
                    if let message = license.errorMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } else if license.state == .pro {
                Button {
                    close()
                    UnlockCelebrationWindow.shared.replay()
                } label: {
                    Label("重看解锁动画", systemImage: "party.popper")
                }
                .buttonStyle(.link)
            }
        }
        .padding(26)
        .frame(width: 480)
        .background(GlassBackdrop())
        .onChange(of: license.state) {
            if license.state == .pro { close() }
        }
    }

    /// 关掉介绍页（独立窗口跟着 showPaywall 关闭）。
    private func close() {
        license.showPaywall = false
    }
}

/// 拾掇 Pro 介绍页的独立窗口（全 App 只有一个）。不挂在主窗口上：主窗口关着时，
/// 从暂存架、菜单栏、图片工具调用 requirePro 也能弹出来。任何地方把 showPaywall 设成 true 就会打开（或拿到前面）。
@MainActor
final class PaywallWindow: NSObject, NSWindowDelegate {
    static let shared = PaywallWindow()
    private var window: NSWindow?
    private var cancellable: AnyCancellable?

    /// App 启动时调用一次，开始跟随 LicenseManager.showPaywall。
    func start() {
        // 第一次激活成功时的庆祝动画也从这里开始监听。
        UnlockCelebrationWindow.shared.start()
        guard cancellable == nil else { return }
        cancellable = LicenseManager.shared.$showPaywall
            .receive(on: DispatchQueue.main)
            .sink { show in
                MainActor.assumeIsolated {
                    if show { PaywallWindow.shared.show() } else { PaywallWindow.shared.hide() }
                }
            }
    }

    private func show() {
        let window: NSWindow
        if let existing = self.window {
            window = existing
        } else {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = String(localized: "拾掇 Pro")
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.delegate = self
            self.window = window
        }
        if window.contentViewController == nil {
            let hosting = NSHostingController(rootView: PaywallView().environmentObject(LicenseManager.shared))
            hosting.sizingOptions = [.preferredContentSize]
            window.contentViewController = hosting
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func hide() {
        guard let window, window.isVisible else { return }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        // 点了窗口的关闭按钮：同步回 showPaywall，下次设成 true 才会再弹。
        if LicenseManager.shared.showPaywall { LicenseManager.shared.showPaywall = false }
        // 关掉后拆掉内容，下次打开重新建（状态文字、试用按钮都是最新的）。
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window, !window.isVisible else { return }
            window.contentViewController = nil
        }
    }
}

/// 输入授权码 + 激活按钮 + 中文错误提示。
struct LicenseKeyField: View {
    @EnvironmentObject private var license: LicenseManager
    @Binding var key: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("已经购买或收到兑换码？在这里输入")
                .font(.callout.weight(.medium))
            HStack(spacing: 8) {
                TextField("授权码或兑换码（SDG-XXXX-XXXX-XXXX）", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(activate)
                    .disabled(license.isWorking)
                Button(action: activate) {
                    HStack(spacing: 6) {
                        if license.isWorking { ProgressView().controlSize(.small) }
                        Text("激活")
                    }
                }
                .disabled(license.isWorking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let message = license.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func activate() {
        let text = key
        Task {
            if await license.activate(text) { key = "" }
        }
    }
}

/// 价格和条款：「$9.90 一次买断 · 以后更新免费 · 14 天内可退款」；早鸟价有效时（试用最后一天）多一行。
struct ProPriceLine: View {
    @EnvironmentObject private var license: LicenseManager
    var compact = false

    var body: some View {
        VStack(alignment: compact ? .center : .leading, spacing: 3) {
            Text("\(ProPricing.price) 一次买断 · 以后更新免费 · \(ProPricing.refundDays) 天内可退款")
                .font(compact ? .callout.weight(.semibold) : .headline)
            if ProPricing.earlyBirdActive(state: license.state, trialEnd: license.trialEndDate, now: Date()) {
                Text("早鸟价 \(ProPricing.earlyBirdPrice)：结账时输入优惠码 \(ProPricing.earlyBirdCode)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
            }
        }
        .multilineTextAlignment(compact ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Pro 功能的门：已是 Pro（含试用）就显示内容，否则显示一个上锁的占位页。
/// 不会自动开始试用：占位页上有「开始 7 天免费试用」按钮，用户点了才开始。
struct ProGate<Content: View>: View {
    @EnvironmentObject private var license: LicenseManager
    let feature: ProFeature
    private let content: Content

    init(_ feature: ProFeature, @ViewBuilder content: () -> Content) {
        self.feature = feature
        self.content = content()
    }

    var body: some View {
        if license.isPro {
            content
        } else {
            ProLockedView(feature: feature)
        }
    }
}

extension View {
    /// 只在 Pro（或试用中）时显示，否则显示上锁的占位页。
    func proGated(_ feature: ProFeature) -> some View {
        ProGate(feature) { self }
    }
}

/// 上锁的占位页：说明这是 Pro 功能。没试用过时主按钮是「开始 7 天免费试用」；试用结束后是购买 / 输入授权码。
struct ProLockedView: View {
    @EnvironmentObject private var license: LicenseManager
    let feature: ProFeature

    var body: some View {
        VStack(spacing: 14) {
            TintedIcon(symbol: feature.symbol, tint: feature.tint, size: 64)
            HStack(spacing: 8) {
                Text(feature.title)
                    .font(.title2.weight(.semibold))
                ProBadge()
            }
            Text(feature.detail)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            switch license.access {
            case .needsCheck:
                // 已激活的付费用户离线太久 / 系统时间不对：要联网校验，不是试用结束，也不提供开始试用。
                NeedsOnlineCheckActions()
            case .licenseInactive:
                Text("这台 Mac 的 Pro 授权已失效（已解绑，或授权码不可用）。重新输入授权码就能继续使用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button {
                        license.showPaywall = true
                    } label: {
                        Text("输入授权码…")
                            .frame(minWidth: 140)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("购买 Pro · \(ProPricing.price)") { NSWorkspace.shared.open(LicenseConfig.buyURL) }
                }
                .controlSize(.large)
            case .trialEnded:
                Text("\(LicenseConfig.trialDays) 天试用已经结束。升级到拾掇 Pro 就能继续使用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        NSWorkspace.shared.open(LicenseConfig.buyURL)
                    } label: {
                        Text("购买 Pro · \(ProPricing.price)")
                            .frame(minWidth: 140)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("输入授权码…") { license.showPaywall = true }
                }
                .controlSize(.large)
            case .unlocked, .offerTrial:
                Text("这是拾掇 Pro 的功能，可以先免费试用 \(LicenseConfig.trialDays) 天，不用注册。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if license.canStartTrial {
                        Button {
                            license.startTrial()
                        } label: {
                            Text("开始 \(LicenseConfig.trialDays) 天免费试用")
                                .frame(minWidth: 150)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button {
                        license.showPaywall = true
                    } label: {
                        Label("了解拾掇 Pro", systemImage: "lock.open")
                    }
                }
                .controlSize(.large)
            }
            ProPriceLine(compact: true)
                .foregroundStyle(.secondary)
        }
        .padding(40)
        .glassCard(tint: feature.tint, radius: 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 已激活、需要联网校验时的说明和「立即校验」按钮（上锁页、菜单栏卡片、刘海卡片共用）。
struct NeedsOnlineCheckActions: View {
    @ObservedObject private var license = LicenseManager.shared
    var compact = false

    init(compact: Bool = false) {
        self.compact = compact
    }

    var body: some View {
        VStack(spacing: 8) {
            Text("这台 Mac 已经激活拾掇 Pro，但离线太久或系统时间不对，需要联网校验一次授权。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(compact ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    Task { await license.verifyNow() }
                } label: {
                    Text("立即校验")
                        .frame(minWidth: compact ? 0 : 140, maxWidth: compact ? .infinity : nil)
                }
                .buttonStyle(.borderedProminent)
                .disabled(license.isWorking)
                if license.isWorking { ProgressView().controlSize(.small) }
            }
            .controlSize(compact ? .regular : .large)
            if let message = license.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
