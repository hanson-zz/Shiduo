import AppKit
import Combine
import Foundation

/// 拾掇 Pro「AI 智能整理」放行规则（规则本身在 Model/AIOrganizeScan.swift 的 AIOrganizeGate，有单元测试）。
@MainActor
enum AIOrganizeAccess {
    static let feature: ProFeature = .aiOrganize

    static var unlocked: Bool { AIOrganizeGate.canUse(isPro: LicenseManager.shared.isPro) || Demo.isOn }

    /// 能用就返回 true；不能用时弹出拾掇 Pro 介绍页。
    static func require() -> Bool {
        if unlocked { return true }
        ProPaywall.open()
        return false
    }
}

/// AI 智能整理：设置、主题、索引、后台扫描。主窗口里所有标签 / 栏共用这一份。
///
/// 第 A 批只出建议：确认只是在索引里把文件标到主题，从不移动、改名、删除用户的文件。
/// 主题存在「应用程序支持/Shiduo/ai-topics.json」，索引是同目录的 ai-index.sqlite，设置在 UserDefaults。
/// 演示模式：索引在内存里，主题和设置都不写盘。
@MainActor
final class AIOrganizeStore: ObservableObject {
    static let shared = AIOrganizeStore()

    @Published private(set) var settings: AIOrganizeSettings
    @Published private(set) var topics: [AITopic] = []
    /// 索引里的所有记录（页面按状态分组显示）。
    @Published private(set) var records: [AIIndexRecord] = []
    @Published private(set) var suppressRules: [AISuppressRule] = []
    @Published private(set) var isScanning = false
    @Published private(set) var lastReport: AIScanReport?
    /// 主题文件来自更新版本的拾掇：这次只读，页面上提示一句。
    @Published private(set) var readOnlyNotice: String?
    /// 索引打不开（磁盘满、权限……）：页面上提示，不扫描。
    @Published private(set) var indexUnavailable = false

    private var topicsFile: AITopicsFile
    private var topicsReadOnly = false
    private var index: AIIndex?
    private var scanTask: Task<Void, Never>?
    private var cancelFlag: AICancelFlag?
    /// 正在显示的「AI 整理」页数（开着几个标签）：归零就取消扫描。
    private var visibleCount = 0
    private var lastOCRTexts: [String: String] = [:]
    private let home = NSHomeDirectory()

    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Shiduo", isDirectory: true)
    }

    private static var topicsURL: URL { directory.appendingPathComponent(AITopicsCodec.fileName) }
    private static var indexURL: URL { directory.appendingPathComponent(AIIndex.fileName) }

    private init() {
        let home = NSHomeDirectory()
        if Demo.isOn {
            var demo = AIOrganizeSettings.defaults(home: home)
            demo.enabled = true
            settings = demo
            topicsFile = AITopicsFile(topics: AITopicLogic.starterTopics())
            topics = topicsFile.topics
            index = AIIndex(path: ":memory:")
            return
        }
        settings = AIOrganizeSettings.decode(UserDefaults.standard.data(forKey: AIOrganizeSettings.defaultsKey), home: home)
        topicsFile = AITopicsFile(topics: [])
        loadTopics()
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        index = AIIndex(path: Self.indexURL.path)
        indexUnavailable = index == nil
        reloadRecords()
    }

    // MARK: 主题

    private func loadTopics() {
        let url = Self.topicsURL
        let data = FileManager.default.fileExists(atPath: url.path) ? (try? Data(contentsOf: url)) : nil
        let exists = FileManager.default.fileExists(atPath: url.path)
        // 文件在但读不出来（权限）：当作坏文件处理（先备份、不覆盖）。
        let load = AITopicsCodec.decode(exists ? (data ?? Data()) : nil)
        if load.needsBackup && exists {
            let backup = Self.directory.appendingPathComponent(AITopicsCodec.backupName(Date()))
            // 备份失败：这次只读，绝不覆盖原文件。
            if (try? FileManager.default.copyItem(at: url, to: backup)) == nil { topicsReadOnly = true }
        }
        topicsFile = load.file
        topics = load.file.topics
        if load.readOnly {
            topicsReadOnly = true
            readOnlyNotice = String(localized: "主题来自更新版本的拾掇，这次只读，修改不会保存。")
        } else if topicsReadOnly {
            readOnlyNotice = String(localized: "主题文件读不出来，也没能备份，这次只读，修改不会保存。")
        }
        if load.needsSave { saveTopics() }
    }

    private func saveTopics() {
        topicsFile.topics = topics
        guard !topicsReadOnly, !Demo.isOn else { return }
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? AITopicsCodec.encode(topicsFile).write(to: Self.topicsURL, options: .atomic)
    }

    func topic(_ id: UUID?) -> AITopic? {
        guard let id else { return nil }
        return topics.first { $0.id == id }
    }

    /// 新建或修改主题。主题变了，没做过决定的建议重新判断。
    func saveTopic(_ topic: AITopic) {
        guard AIOrganizeAccess.require() else { return }
        var t = topic
        t.name = t.name.trimmingCharacters(in: .whitespacesAndNewlines)
        t.keywords = AITopicLogic.normalizedWords(t.keywords)
        t.excludeWords = AITopicLogic.normalizedWords(t.excludeWords)
        t.extensions = AITopicLogic.normalizedExtensions(t.extensions)
        guard AITopicLogic.validateName(t.name, id: t.id, in: topics) == nil else { return }
        if let i = topics.firstIndex(where: { $0.id == t.id }) {
            topics[i] = t
        } else {
            topics.append(t)
        }
        saveTopics()
        rejudge()
    }

    func deleteTopic(_ topic: AITopic) {
        guard AIOrganizeAccess.require() else { return }
        topics.removeAll { $0.id == topic.id }
        if let builtin = topic.builtinID, !topicsFile.removedBuiltins.contains(builtin) {
            topicsFile.removedBuiltins.append(builtin)
        }
        saveTopics()
        index?.topicRemoved(topic.id)
        reloadRecords()
        rejudge()
    }

    func restoreStarterTopics() {
        guard AIOrganizeAccess.require() else { return }
        topicsFile.topics = topics
        topicsFile = AITopicLogic.restoringStarters(topicsFile)
        topics = topicsFile.topics
        saveTopics()
        rejudge()
    }

    /// 选目标文件夹（第 A 批只记下来，不移动文件；扫描时跳过它）。
    func targetFolder(for path: String) -> (bookmark: Data?, path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return ((try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)), path)
    }

    /// 主题的目标文件夹现在在哪（书签跟着改名 / 挪位置）。
    func resolvedTargetPath(_ topic: AITopic) -> String? {
        if let data = topic.targetBookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) {
                return url.path
            }
        }
        return topic.targetPath
    }

    // MARK: 设置

    private func saveSettings() {
        guard !Demo.isOn else { return }
        UserDefaults.standard.set(settings.encoded(), forKey: AIOrganizeSettings.defaultsKey)
    }

    func setEnabled(_ on: Bool) {
        if on && !AIOrganizeAccess.require() { return }
        settings.enabled = on
        saveSettings()
        if on {
            if visibleCount > 0 { startScan() }
        } else {
            cancelScan()
        }
    }

    private func updateSettings(_ change: (inout AIOrganizeSettings) -> Void) {
        guard AIOrganizeAccess.require() else { return }
        var s = settings
        change(&s)
        s.watchedFolders = AIOrganizeSettings.paths(s.watchedFolders)
        s.exclusions = AIOrganizeSettings.paths(s.exclusions)
        s.privateFolders = AIOrganizeSettings.paths(s.privateFolders)
        settings = s
        saveSettings()
        restartIfVisible()
    }

    func addWatchedFolder(_ path: String) { updateSettings { $0.watchedFolders.append(path) } }
    func removeWatchedFolder(_ path: String) { updateSettings { $0.watchedFolders.removeAll { $0 == path } } }
    func addExclusion(_ path: String) { updateSettings { $0.exclusions.append(path) } }
    func removeExclusion(_ path: String) { updateSettings { $0.exclusions.removeAll { $0 == path } } }
    func addPrivateFolder(_ path: String) { updateSettings { $0.privateFolders.append(path) } }
    func removePrivateFolder(_ path: String) { updateSettings { $0.privateFolders.removeAll { $0 == path } } }

    var documentsPath: String { home + "/Documents" }

    // MARK: 扫描

    func pageAppeared(ocrTexts: [String: String]) {
        visibleCount += 1
        lastOCRTexts = ocrTexts
        reloadRecords()
        startScan()
    }

    func pageDisappeared() {
        visibleCount = max(0, visibleCount - 1)
        if visibleCount == 0 { cancelScan() }
    }

    private func restartIfVisible() {
        cancelScan()
        if visibleCount > 0 { startScan() }
    }

    /// 开始扫描。同一时间只跑一个：上一个（被取消的）还没停下时，新的等它停了再开始。
    func startScan() {
        // 演示模式不读用户的文件（只显示空页面）。
        guard scanTask == nil, !Demo.isOn, let index else { return }
        guard AIOrganizeGate.canScan(isPro: LicenseManager.shared.isPro || Demo.isOn, enabled: settings.enabled) else { return }
        let flag = AICancelFlag()
        cancelFlag = flag
        isScanning = true
        let folders = settings.watchedFolders
        let topics = self.topics.map { topic -> AITopic in
            var t = topic
            t.targetPath = resolvedTargetPath(topic)
            return t
        }
        let rules = AIOrganizeEngine.rules(settings: settings, topics: topics, home: home)
        let ocr = lastOCRTexts
        let previous = pendingTask
        let task = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            let report = flag.isCancelled
                ? AIScanReport(cancelled: true)
                : AIOrganizeEngine.run(folders: folders, rules: rules, topics: topics, index: index, ocrTexts: ocr, cancel: flag)
            await self?.scanFinished(report, flag: flag)
        }
        scanTask = task
        pendingTask = task
    }

    /// 最后一个开始的扫描（取消后可能还在收尾）：下一次扫描等它结束。
    private var pendingTask: Task<Void, Never>?

    func cancelScan() {
        cancelFlag?.cancel()
        cancelFlag = nil
        scanTask = nil
        isScanning = false
    }

    private func scanFinished(_ report: AIScanReport, flag: AICancelFlag) {
        reloadRecords()
        // 已经被取消 / 有新的扫描接手：不改页面状态。
        guard flag === cancelFlag else { return }
        cancelFlag = nil
        scanTask = nil
        isScanning = false
        lastReport = report
    }

    /// 「重新判断」：没做过决定的建议清掉，重新扫描分类。
    func rejudge() {
        index?.resetUndecided()
        reloadRecords()
        restartIfVisible()
    }

    func rescan() {
        restartIfVisible()
    }

    func reloadRecords() {
        guard let index else { return }
        records = index.allRecords()
        suppressRules = index.suppressRules()
    }

    // MARK: 页面数据

    /// 只显示还在监视的文件夹里的记录。
    var visibleRecords: [AIIndexRecord] {
        let watched = settings.watchedFolders
        return records.filter { r in watched.contains { AIScanSafety.trimmed($0) == r.folder } }
    }

    var groups: AIGroupedSuggestions {
        AIOrganizeEngine.group(visibleRecords, topics: topics)
    }

    var confirmed: [AIIndexRecord] { visibleRecords.filter { $0.status == .confirmed } }

    func folderScan(_ folder: String) -> AIFolderScan? {
        lastReport?.folders.first { $0.folder == AIScanSafety.trimmed(folder) }
    }

    func isOffline(_ record: AIIndexRecord) -> Bool {
        folderScan(record.folder)?.status == .offline
    }

    // MARK: 用户的决定（只改索引，不动文件）

    func confirm(_ list: [AIIndexRecord]) {
        guard AIOrganizeAccess.require() else { return }
        let fps = list.filter { $0.topicID != nil }.map(\.fingerprint)
        guard !fps.isEmpty else { return }
        index?.setStatus(.confirmed, fingerprints: fps)
        reloadRecords()
    }

    func changeTopic(_ record: AIIndexRecord, to topic: AITopic) {
        guard AIOrganizeAccess.require() else { return }
        index?.setStatus(.confirmed, fingerprints: [record.fingerprint], topicID: topic.id)
        reloadRecords()
    }

    /// 改主题（可以一次改好几个；拖到左栏主题上也走这里）：只改索引，不动文件。
    func changeTopic(_ list: [AIIndexRecord], to topic: AITopic) {
        guard AIOrganizeAccess.require(), !list.isEmpty else { return }
        index?.setStatus(.confirmed, fingerprints: list.map(\.fingerprint), topicID: topic.id)
        reloadRecords()
    }

    /// 以后不再建议这几个文件。
    func neverSuggest(_ list: [AIIndexRecord]) {
        guard AIOrganizeAccess.require(), !list.isEmpty else { return }
        for record in list { index?.addSuppress(.file, value: record.identity) }
        index?.setStatus(.never, fingerprints: list.map(\.fingerprint))
        reloadRecords()
    }

    /// 文件移到了废纸篓：索引里去掉这几条（⌘Z 放回时用 restoreIntoIndex 加回来）。
    func removeFromIndex(_ fingerprints: [String]) {
        for fp in fingerprints { index?.delete(fingerprint: fp) }
        reloadRecords()
    }

    /// ⌘Z 把文件从废纸篓放回来：原来的记录（主题、状态、依据）按新路径加回索引。
    func restoreIntoIndex(_ list: [AIIndexRecord]) {
        for record in list { index?.upsert(record) }
        reloadRecords()
    }

    func ignore(_ list: [AIIndexRecord]) {
        guard AIOrganizeAccess.require() else { return }
        index?.setStatus(.ignored, fingerprints: list.map(\.fingerprint))
        reloadRecords()
    }

    /// 以后不再建议这个文件（按身份认，改名、改内容都不再问）。
    func neverSuggest(_ record: AIIndexRecord) {
        guard AIOrganizeAccess.require() else { return }
        index?.addSuppress(.file, value: record.identity)
        index?.setStatus(.never, fingerprints: [record.fingerprint])
        reloadRecords()
    }

    /// 以后不再建议这种扩展名的文件。
    func neverSuggestExtension(_ record: AIIndexRecord) {
        guard AIOrganizeAccess.require() else { return }
        let ext = (record.name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return neverSuggest(record) }
        index?.addSuppress(.namePattern, value: "*." + ext)
        let same = records.filter { !$0.status.isDecided && ($0.name as NSString).pathExtension.lowercased() == ext }
        index?.setStatus(.never, fingerprints: same.map(\.fingerprint))
        reloadRecords()
    }

    /// 撤回决定：回到建议 / 待确认。
    func undoDecision(_ record: AIIndexRecord) {
        guard AIOrganizeAccess.require() else { return }
        if record.status == .never {
            for rule in suppressRules where rule.kind == .file && rule.value == record.identity {
                index?.removeSuppress(id: rule.id)
            }
        }
        index?.setStatus(record.topicID == nil ? .uncertain : .pending, fingerprints: [record.fingerprint])
        reloadRecords()
    }

    func removeSuppressRule(_ rule: AISuppressRule) {
        guard AIOrganizeAccess.require() else { return }
        index?.removeSuppress(id: rule.id)
        // 被这条规则挡住的「不再建议」记录删掉，下次扫描重新判断。
        for record in records where record.status == .never {
            let candidate = AIScanCandidate(path: record.path, name: record.name, ext: "", folder: record.folder, size: 0,
                                            modified: Date(), fingerprint: record.fingerprint, identity: record.identity,
                                            isCloudPlaceholder: false)
            if AISuppressLogic.isSuppressed(candidate, rules: [rule]) { index?.delete(fingerprint: record.fingerprint) }
        }
        reloadRecords()
        restartIfVisible()
    }
}
