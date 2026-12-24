import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 拾掇 Pro「AI 智能整理」：共用的小部件、主题管理、设置（页面本身在 AIOrganizeReviewViews.swift）。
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
                        Text("还没有。在建议上点右键，选「以后不再建议」。")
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
