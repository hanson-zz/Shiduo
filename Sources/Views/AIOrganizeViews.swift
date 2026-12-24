import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 拾掇 Pro「AI 智能整理」的页面：建议（按主题分组）、待确认、已处理；主题管理；设置。
// 第 A 批只建议、不移动：页面上所有按钮都只改拾掇自己的索引，不动用户的文件。

/// 主题的颜色（主题里存的是下标）。
enum AITopicPalette {
    static let colors: [Color] = [.orange, .blue, .purple, .pink, .brown, .green, .teal, .indigo, .red, .mint]

    static func color(_ index: Int) -> Color {
        let n = colors.count
        return colors[((index % n) + n) % n]
    }
}

/// 页面上的文字（状态、跳过原因、规则说明）。
enum AIOrganizeText {
    static func status(_ scan: AIFolderScan) -> String {
        switch scan.status {
        case .ok: return String(localized: "\(scan.candidates.count) 个文件")
        case .offline: return String(localized: "离线")
        case .missing: return String(localized: "找不到了")
        case .permissionDenied: return String(localized: "没有权限读取")
        case .blocked(let skip): return String(localized: "已跳过：\(reason(skip))")
        }
    }

    static func reason(_ skip: AIScanSkip) -> String {
        switch skip {
        case .directory: return String(localized: "文件夹")
        case .package: return String(localized: "App / 文件包")
        case .symlink: return String(localized: "符号链接")
        case .hidden: return String(localized: "隐藏文件")
        case .notRegular: return String(localized: "特殊文件")
        case .inProgress: return String(localized: "没下载完")
        case .systemPath: return String(localized: "系统目录")
        case .projectFolder: return String(localized: "代码项目")
        case .excluded: return String(localized: "已排除")
        case .targetFolder: return String(localized: "主题的目标文件夹")
        case .privateFolder: return String(localized: "私密文件夹")
        case .unreadable: return String(localized: "读不了")
        }
    }

    static func skipSummary(_ scan: AIFolderScan) -> String {
        let parts = scan.skipped.sorted { $0.value > $1.value }.map { "\(reason($0.key)) \($0.value)" }
        guard !parts.isEmpty else { return "" }
        return String(localized: "跳过：\(parts.joined(separator: " · "))")
    }

    static func describe(_ rule: AISuppressRule, records: [AIIndexRecord]) -> String {
        switch rule.kind {
        case .file:
            let name = records.first { $0.identity == rule.value }?.name ?? String(localized: "一个文件")
            return String(localized: "文件：\(name)")
        case .namePattern:
            return String(localized: "文件名：\(rule.value)")
        case .folder:
            return String(localized: "文件夹：\((rule.value as NSString).abbreviatingWithTildeInPath)")
        }
    }

    static func confidence(_ value: Double) -> String {
        let percent = "\(Int((value * 100).rounded()))%"
        return String(localized: "置信度 \(percent)")
    }
}

@MainActor
enum AIFolderPicker {
    static func pick(prompt: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}

/// 侧边栏「整理」里的一行：AI 整理（Pro），数字是等确认的建议个数。
struct AIOrganizeSidebarRow: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @EnvironmentObject private var license: LicenseManager

    var body: some View {
        HStack {
            Label("AI 整理", systemImage: "sparkles.rectangle.stack")
            Spacer()
            if license.isPro && ai.settings.enabled && openCount > 0 {
                Text("\(openCount)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            ProBadge()
                .opacity(license.isPro ? 0.55 : 1)
        }
    }

    private var openCount: Int {
        ai.visibleRecords.filter { $0.status == .pending || $0.status == .uncertain }.count
    }
}

/// 「AI 整理」页。
struct AIOrganizeView: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @EnvironmentObject private var ocr: OCRStore
    @State private var sheet: Sheet?
    @State private var showUncertain = true
    @State private var showHandled = false

    enum Sheet: Identifiable {
        case topics
        case settings
        var id: Self { self }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let text = ai.readOnlyNotice {
                    noticeRow(text, symbol: "lock")
                }
                if ai.indexUnavailable {
                    noticeRow(String(localized: "建议索引打不开（可能是磁盘空间或权限问题），这次不扫描。"), symbol: "exclamationmark.triangle")
                }
                if ai.settings.enabled {
                    enabledContent
                } else {
                    intro
                }
                Label("只建议、不移动：「确认」只是在拾掇里把文件标到主题，不会移动、改名或删除任何文件。文字只在本机读取（每个文件最多 2500 字），存下来的摘要和依据会隐藏身份证号、手机号、银行卡号。", systemImage: "checkmark.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("AI 整理")
        .onAppear { ai.pageAppeared(ocrTexts: ocr.texts) }
        .onDisappear { ai.pageDisappeared() }
        .sheet(item: $sheet) { which in
            switch which {
            case .topics: AITopicsSheet()
            case .settings: AIOrganizeSettingsSheet()
            }
        }
    }

    // MARK: 顶部

    private var header: some View {
        AdaptiveRow(spacing: 10, alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("AI 整理")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .fixedSize()
                    ProBadge()
                }
                Text(subtitle)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if ai.settings.enabled {
                Button {
                    ai.rescan()
                } label: {
                    HStack(spacing: 6) {
                        if ai.isScanning {
                            ProgressView().controlSize(.small)
                            Text("正在扫描…")
                        } else {
                            Label("重新扫描", systemImage: "arrow.clockwise")
                        }
                    }
                    .glassCapsule()
                }
                .buttonStyle(.plain)
                .disabled(ai.isScanning)
            }
            Button {
                sheet = .topics
            } label: {
                Label("主题", systemImage: "tag")
                    .glassCapsule()
            }
            .buttonStyle(.plain)
            Button {
                sheet = .settings
            } label: {
                Label("设置", systemImage: "gearshape")
                    .glassCapsule()
            }
            .buttonStyle(.plain)
        }
    }

    private var subtitle: String {
        if !ai.settings.enabled { return String(localized: "按你定的主题给散文件出整理建议，只建议、不移动") }
        if ai.isScanning { return String(localized: "正在只读扫描监视的文件夹…") }
        let count = ai.visibleRecords.filter { $0.status == .pending || $0.status == .uncertain }.count
        var text = String(localized: "\(count) 条建议等你确认")
        if let done = ai.lastReport?.finishedAt {
            text += String(localized: " · 上次扫描 \(done.formatted(date: .omitted, time: .shortened))")
        }
        return text
    }

    private func noticeRow(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(tint: .orange, radius: 12)
    }

    // MARK: 没开启时

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                TintedIcon(symbol: "sparkles.rectangle.stack", tint: .mint, size: 44)
                Text("开启后，拾掇会：")
                    .font(.headline)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("只看监视文件夹（默认「下载」「桌面」）第一层的散文件，不进子文件夹", systemImage: "folder")
                Label("在本机读取文件名、下载来源和开头一小段文字，按你的主题给出建议和判断依据", systemImage: "text.magnifyingglass")
                Label("跳过系统目录、代码项目、隐藏文件和私密文件夹；只在云端的文件不会被下载", systemImage: "lock.shield")
                Label("确认只是标记，不会移动、改名或删除任何文件", systemImage: "hand.raised")
            }
            .font(.callout)
            Button {
                ai.setEnabled(true)
            } label: {
                Label("开启 AI 整理", systemImage: "sparkles")
                    .frame(minWidth: 140)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    // MARK: 开启后

    @ViewBuilder
    private var enabledContent: some View {
        folderStatusRow
        let groups = ai.groups
        if groups.byTopic.isEmpty && groups.uncertain.isEmpty {
            Text(ai.isScanning ? String(localized: "正在扫描，建议会陆续出现在这里。") : String(localized: "现在没有要整理的建议。新文件进来后点「重新扫描」看看。"))
                .foregroundStyle(.secondary)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassCard()
        }
        ForEach(groups.byTopic) { group in
            topicSection(group)
        }
        if !groups.uncertain.isEmpty {
            uncertainSection(groups.uncertain)
        }
        handledSection
    }

    private var folderStatusRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ai.settings.watchedFolders, id: \.self) { folder in
                    folderChip(folder)
                }
            }
        }
    }

    private func folderChip(_ folder: String) -> some View {
        let scan = ai.folderScan(folder)
        var help = (folder as NSString).abbreviatingWithTildeInPath
        if let scan {
            let summary = AIOrganizeText.skipSummary(scan)
            if !summary.isEmpty { help += "\n" + summary }
            if !scan.notes.isEmpty { help += "\n" + scan.notes.prefix(5).joined(separator: "\n") }
        }
        return HStack(spacing: 6) {
            Image(systemName: scan?.status == .offline ? "externaldrive.badge.xmark" : "folder")
            Text(FileManager.default.displayName(atPath: folder))
            if let scan {
                Text(AIOrganizeText.status(scan))
                    .foregroundStyle(scan.status == .ok ? Color.secondary : Color.orange)
            }
        }
        .font(.callout)
        .glassCapsule()
        .help(help)
    }

    private func topicSection(_ group: AITopicGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TintedIcon(symbol: group.topic.symbol, tint: AITopicPalette.color(group.topic.colorIndex), size: 30)
                Text(group.topic.name)
                    .font(.title3.weight(.semibold))
                Text("\(group.records.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button {
                    ai.confirm(group.records)
                } label: {
                    Label("全部确认", systemImage: "checkmark.circle")
                        .glassCapsule(tint: .accentColor)
                }
                .buttonStyle(.plain)
                .help("把这一组都标到「\(group.topic.name)」（不移动文件）")
            }
            recordList(group.records)
        }
    }

    private func uncertainSection(_ records: [AIIndexRecord]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                showUncertain.toggle()
            } label: {
                HStack(spacing: 10) {
                    TintedIcon(symbol: "questionmark", tint: .gray, size: 30)
                    Text("待确认")
                        .font(.title3.weight(.semibold))
                    Text("\(records.count)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Image(systemName: showUncertain ? "chevron.down" : "chevron.right")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text("依据不多、或者两个主题都像：选一个主题，或者忽略。")
                .font(.callout)
                .foregroundStyle(.secondary)
            if showUncertain {
                recordList(records)
            }
        }
    }

    private func recordList(_ records: [AIIndexRecord]) -> some View {
        VStack(spacing: 0) {
            ForEach(records) { record in
                AISuggestionRow(record: record)
                if record.id != records.last?.id {
                    Divider().padding(.leading, 58)
                }
            }
        }
        .glassCard(radius: 14)
    }

    private var handledSection: some View {
        let handled = ai.visibleRecords.filter { $0.status.isDecided }
        return VStack(alignment: .leading, spacing: 8) {
            if !handled.isEmpty {
                Button {
                    showHandled.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showHandled ? "chevron.down" : "chevron.right")
                        Text("已处理 \(handled.count) 个（确认 / 忽略 / 不再建议）")
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showHandled {
                    VStack(spacing: 0) {
                        ForEach(handled) { record in
                            AIHandledRow(record: record)
                            if record.id != handled.last?.id { Divider() }
                        }
                    }
                    .glassCard(radius: 14)
                }
            }
        }
    }
}

/// 一条建议：文件、判断依据、主题、置信度，确认 / 改主题 / 忽略 / 以后不再建议。
struct AISuggestionRow: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    let record: AIIndexRecord

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AIFileIcon(name: record.name)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if record.isCloudPlaceholder {
                        Image(systemName: "icloud")
                            .foregroundStyle(.secondary)
                            .help("只在云端：只看了文件名，没有下载")
                    }
                    if ai.isOffline(record) {
                        Text("离线")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                    }
                }
                Text(record.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(record.reason)
                HStack(spacing: 8) {
                    if let topic = ai.topic(record.topicID) {
                        AITopicChip(topic: topic)
                    }
                    if record.topicID != nil {
                        Text(AIOrganizeText.confidence(record.confidence))
                    }
                    Text(FileManager.default.displayName(atPath: record.folder))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                ai.confirm([record])
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .disabled(record.topicID == nil)
            .help("确认：把文件标到这个主题（不移动文件）")
            AIRecordMenu(record: record)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// 一条记录的「…」菜单：改主题、忽略、以后不再建议、在访达中显示。
struct AIRecordMenu: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    let record: AIIndexRecord

    var body: some View {
        Menu {
            Menu("改主题") {
                ForEach(ai.topics) { topic in
                    Button {
                        ai.changeTopic(record, to: topic)
                    } label: {
                        Label(topic.name, systemImage: topic.symbol)
                    }
                }
            }
            Button("忽略") { ai.ignore([record]) }
            Menu("以后不再建议") {
                Button("这个文件") { ai.neverSuggest(record) }
                let ext = (record.name as NSString).pathExtension.lowercased()
                if !ext.isEmpty {
                    Button("所有 .\(ext) 文件") { ai.neverSuggestExtension(record) }
                }
            }
            Divider()
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)])
            }
            .disabled(ai.isOffline(record))
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("改主题、忽略、以后不再建议")
    }
}

/// 已处理的一条：状态 + 撤回。
struct AIHandledRow: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    let record: AIIndexRecord

    var body: some View {
        HStack(spacing: 10) {
            AIFileIcon(name: record.name, size: 24)
            Text(record.name)
                .lineLimit(1)
                .truncationMode(.middle)
            if let topic = ai.topic(record.topicID) {
                AITopicChip(topic: topic)
            }
            Spacer()
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("撤回") { ai.undoDecision(record) }
                .buttonStyle(.borderless)
                .help("回到建议列表")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var statusText: String {
        switch record.status {
        case .confirmed: return String(localized: "已确认")
        case .ignored: return String(localized: "已忽略")
        case .never: return String(localized: "不再建议")
        case .pending, .uncertain: return ""
        }
    }
}

struct AITopicChip: View {
    let topic: AITopic

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: topic.symbol)
            Text(topic.name)
        }
        .font(.caption)
        .foregroundStyle(AITopicPalette.color(topic.colorIndex))
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(AITopicPalette.color(topic.colorIndex).opacity(0.15)))
    }
}

/// 按扩展名取系统图标（不读文件本身：云端占位、离线硬盘上的文件也不会被碰到）。
struct AIFileIcon: View {
    let name: String
    var size: CGFloat = 32

    var body: some View {
        let ext = (name as NSString).pathExtension
        let type = UTType(filenameExtension: ext) ?? .data
        Image(nsImage: NSWorkspace.shared.icon(for: type))
            .resizable()
            .frame(width: size, height: size)
    }
}

// MARK: - 主题管理

struct AITopicsSheet: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editing: AITopic?
    @State private var deleting: AITopic?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("主题")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            Text("AI 整理只会从这些主题里挑，不会自己编新目录。关键词可以写中文、英文或拼音。")
                .font(.callout)
                .foregroundStyle(.secondary)
            List {
                ForEach(ai.topics) { topic in
                    HStack(spacing: 10) {
                        TintedIcon(symbol: topic.symbol, tint: AITopicPalette.color(topic.colorIndex), size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(topic.name)
                                .font(.body.weight(.medium))
                            Text(summary(topic))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("编辑") { editing = topic }
                        Button {
                            deleting = topic
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("删除主题")
                    }
                    .padding(.vertical, 2)
                }
            }
            .frame(minHeight: 260)
            HStack {
                Button {
                    editing = AITopic(name: "", colorIndex: ai.topics.count % AITopicLogic.colorCount)
                } label: {
                    Label("新建主题", systemImage: "plus")
                }
                Button("恢复内置主题") { ai.restoreStarterTopics() }
                    .help("把删掉的内置主题加回来，已有的主题不变")
                Spacer()
            }
        }
        .padding(20)
        .frame(width: 580, height: 500)
        .sheet(item: $editing) { topic in
            AITopicEditor(topic: topic)
        }
        .alert("删除这个主题？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { topic in
            Button("删除", role: .destructive) { ai.deleteTopic(topic) }
            Button("取消", role: .cancel) {}
        } message: { topic in
            Text("「\(topic.name)」下已确认的文件会回到「待确认」。不会移动或删除任何文件。")
        }
    }

    private func summary(_ topic: AITopic) -> String {
        var parts = Array(topic.keywords.prefix(6))
        parts += topic.extensions.prefix(4).map { "." + $0 }
        return parts.joined(separator: "、")
    }
}

struct AITopicEditor: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var topic: AITopic
    @State private var keywordsText: String
    @State private var excludeText: String
    @State private var extensionsText: String

    init(topic: AITopic) {
        _topic = State(initialValue: topic)
        _keywordsText = State(initialValue: AITopicLogic.joinList(topic.keywords))
        _excludeText = State(initialValue: AITopicLogic.joinList(topic.excludeWords))
        _extensionsText = State(initialValue: topic.extensions.joined(separator: ", "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isNew {
                Text("新建主题").font(.title2.weight(.semibold))
            } else {
                Text("编辑主题").font(.title2.weight(.semibold))
            }
            Form {
                TextField("名称", text: $topic.name)
                TextField("描述（一句话，也会参与判断）", text: $topic.detail, axis: .vertical)
                    .lineLimit(2...4)
                LabeledContent("颜色") {
                    HStack(spacing: 6) {
                        ForEach(0..<AITopicLogic.colorCount, id: \.self) { index in
                            Circle()
                                .fill(AITopicPalette.color(index))
                                .frame(width: 18, height: 18)
                                .overlay(Circle().strokeBorder(Color.primary, lineWidth: topic.colorIndex == index ? 2 : 0))
                                .contentShape(Circle())
                                .onTapGesture { topic.colorIndex = index }
                        }
                    }
                }
                LabeledContent("图标") {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 4), count: 8), spacing: 4) {
                        ForEach(AITopicLogic.symbols, id: \.self) { symbol in
                            Image(systemName: symbol)
                                .frame(width: 26, height: 26)
                                .background(RoundedRectangle(cornerRadius: 6)
                                    .fill(topic.symbol == symbol ? AITopicPalette.color(topic.colorIndex).opacity(0.25) : Color.clear))
                                .contentShape(Rectangle())
                                .onTapGesture { topic.symbol = symbol }
                        }
                    }
                }
                TextField("关键词（逗号分开，中文 / 英文 / 拼音都行）", text: $keywordsText, axis: .vertical)
                    .lineLimit(2...4)
                TextField("排除词（文件名或正文出现就不归到这个主题）", text: $excludeText)
                TextField("扩展名（例如 pdf, ofd）", text: $extensionsText)
                LabeledContent("目标文件夹") {
                    HStack {
                        Text(topic.targetPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? String(localized: "未设置"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("选择…") {
                            if let path = AIFolderPicker.pick(prompt: String(localized: "选这个文件夹")) {
                                let target = ai.targetFolder(for: path)
                                topic.targetBookmark = target.bookmark
                                topic.targetPath = target.path
                            }
                        }
                        if topic.targetPath != nil {
                            Button("清除") {
                                topic.targetBookmark = nil
                                topic.targetPath = nil
                            }
                        }
                    }
                }
                Text("目标文件夹现在只记下来，不会把文件移过去；扫描时会跳过它。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(error != nil)
            }
        }
        .padding(20)
        .frame(width: 580, height: 660)
    }

    private var isNew: Bool { !ai.topics.contains { $0.id == topic.id } }

    private var error: String? { AITopicLogic.validateName(topic.name, id: topic.id, in: ai.topics) }

    private func save() {
        topic.keywords = AITopicLogic.parseList(keywordsText)
        topic.excludeWords = AITopicLogic.parseList(excludeText)
        topic.extensions = AITopicLogic.normalizedExtensions(AITopicLogic.parseList(extensionsText))
        ai.saveTopic(topic)
        dismiss()
    }
}

// MARK: - 设置

struct AIOrganizeSettingsSheet: View {
    @ObservedObject private var ai = AIOrganizeStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AI 整理设置")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            Form {
                Section {
                    Toggle("开启 AI 整理", isOn: Binding(get: { ai.settings.enabled }, set: { ai.setEnabled($0) }))
                    Text("关掉后立即停止扫描，已有的建议和确认都保留。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("监视的文件夹") {
                    folderList(ai.settings.watchedFolders) { ai.removeWatchedFolder($0) }
                    HStack {
                        Button("添加文件夹…") {
                            if let path = AIFolderPicker.pick(prompt: String(localized: "监视这个文件夹")) { ai.addWatchedFolder(path) }
                        }
                        if !ai.settings.watchedFolders.contains(ai.documentsPath) {
                            Button("添加「文稿」") { ai.addWatchedFolder(ai.documentsPath) }
                        }
                    }
                    Text("只看这些文件夹第一层的散文件，不进子文件夹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("排除") {
                    folderList(ai.settings.exclusions) { ai.removeExclusion($0) }
                    Button("添加排除的文件夹…") {
                        if let path = AIFolderPicker.pick(prompt: String(localized: "排除这个文件夹")) { ai.addExclusion(path) }
                    }
                }
                Section("私密文件夹") {
                    folderList(ai.settings.privateFolders) { ai.removePrivateFolder($0) }
                    Button("添加私密文件夹…") {
                        if let path = AIFolderPicker.pick(prompt: String(localized: "设为私密")) { ai.addPrivateFolder(path) }
                    }
                    Text("私密文件夹（以及名字叫 _private、私密 的文件夹）不读内容、不进索引。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("以后不再建议") {
                    if ai.suppressRules.isEmpty {
                        Text("还没有。在建议的「…」菜单里选「以后不再建议」。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(ai.suppressRules) { rule in
                        HStack {
                            Text(AIOrganizeText.describe(rule, records: ai.records))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("移除") { ai.removeSuppressRule(rule) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .padding(20)
        .frame(width: 580, height: 640)
    }

    private func folderList(_ paths: [String], remove: @escaping (String) -> Void) -> some View {
        ForEach(paths, id: \.self) { path in
            HStack {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    remove(path)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("移除")
            }
        }
    }
}
