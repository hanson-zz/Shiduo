import Darwin
import Foundation

// 「AI 整理」页改版（A.1）的纯逻辑：左栏筛选和计数、列表排序、键盘审阅（↩ / ⌫ / 1–9）、
// 动作之后选中移到下一个、移到废纸篓前的指纹复查和 ⌘Z 放回时的路径。
// 不依赖 AppKit / SwiftUI，测试目标也编进来（Tests/AIOrganizeReviewTests.swift）。

// MARK: - 左栏筛选

/// 左栏选中的一项。
enum AIReviewFilter: Hashable {
    /// 全部建议：还没处理的（有主题的建议 + 待确认）。默认。
    case all
    /// 某个主题下还没处理的建议。
    case topic(UUID)
    /// 待确认：拿不准的，和主题已经被删掉的建议。
    case uncertain
    /// 已处理：确认 / 忽略 / 不再建议。
    case handled
}

/// 左栏每一项的数字。
struct AIReviewCounts: Equatable {
    var all = 0
    var uncertain = 0
    var handled = 0
    var byTopic: [UUID: Int] = [:]

    func count(_ filter: AIReviewFilter) -> Int {
        switch filter {
        case .all: return all
        case .uncertain: return uncertain
        case .handled: return handled
        case .topic(let id): return byTopic[id] ?? 0
        }
    }
}

enum AIReviewLogic {
    /// 记录归到左栏的哪一类（全部建议之外）。
    /// - 有把握、主题还在的建议 → 那个主题；拿不准的、主题已删的 → 待确认；做过决定的 → 已处理。
    static func bucket(_ record: AIIndexRecord, known: Set<UUID>) -> AIReviewFilter {
        switch record.status {
        case .confirmed, .ignored, .never:
            return .handled
        case .uncertain:
            return .uncertain
        case .pending:
            if let id = record.topicID, known.contains(id) { return .topic(id) }
            return .uncertain
        }
    }

    static func isOpen(_ record: AIIndexRecord) -> Bool {
        record.status == .pending || record.status == .uncertain
    }

    /// 这个筛选下要显示的记录（顺序不变，排序另外做）。
    static func records(_ records: [AIIndexRecord], filter: AIReviewFilter, topics: [AITopic]) -> [AIIndexRecord] {
        let known = Set(topics.map(\.id))
        switch filter {
        case .all:
            return records.filter(isOpen)
        case .handled, .uncertain, .topic:
            return records.filter { bucket($0, known: known) == filter }
        }
    }

    static func counts(_ records: [AIIndexRecord], topics: [AITopic]) -> AIReviewCounts {
        let known = Set(topics.map(\.id))
        var counts = AIReviewCounts()
        for record in records {
            let bucket = bucket(record, known: known)
            switch bucket {
            case .handled:
                counts.handled += 1
            case .uncertain:
                counts.uncertain += 1
                counts.all += 1
            case .topic(let id):
                counts.byTopic[id, default: 0] += 1
                counts.all += 1
            case .all:
                break
            }
        }
        return counts
    }

    /// 左栏选中的主题被删掉了：回到「全部建议」。
    static func validFilter(_ filter: AIReviewFilter, topics: [AITopic]) -> AIReviewFilter {
        if case .topic(let id) = filter, !topics.contains(where: { $0.id == id }) { return .all }
        return filter
    }

    // MARK: 键盘

    /// 数字键 1–9 → 左栏主题顺序里的第 N 个主题（主题不够 N 个时为 nil）。
    static func topic(forDigit digit: Int, topics: [AITopic]) -> AITopic? {
        guard (1...9).contains(digit), digit <= topics.count else { return nil }
        return topics[digit - 1]
    }

    /// 按键的字符 → 1–9（别的键、0、带了别的字符时为 nil）。
    static func digit(from characters: String) -> Int? {
        guard characters.count == 1, let value = Int(characters), (1...9).contains(value) else { return nil }
        return value
    }

    // MARK: 动作之后的选中

    /// 确认 / 忽略 / 改主题之后选中哪一个（和邮件 App 一样往下走）：
    /// 旧顺序里最后一个被处理的之后、还在新列表里、没被处理的第一个；后面没有就往前找；都没有就 nil。
    static func selectionAfterAction<ID: Hashable>(acted: Set<ID>, oldOrder: [ID], newOrder: [ID]) -> ID? {
        let remaining = Set(newOrder)
        func usable(_ id: ID) -> Bool { !acted.contains(id) && remaining.contains(id) }
        guard let last = oldOrder.lastIndex(where: { acted.contains($0) }) else {
            return newOrder.first(where: usable)
        }
        if let next = oldOrder[(last + 1)...].first(where: usable) { return next }
        if let previous = oldOrder[..<last].last(where: usable) { return previous }
        return newOrder.first(where: usable)
    }
}

// MARK: - 列表的一行和排序

/// 列表 / 缩略图里的一项（索引记录 + 排序和显示要用的几样）。
struct AIReviewRow: Identifiable, Equatable {
    var record: AIIndexRecord
    /// 主题名字（没有主题时为空）。
    var topicName: String
    /// 主题在左栏里的位置（按主题排序用；没有主题排最后）。
    var topicOrder: Int
    /// 所在的监视文件夹的名字（下载 / 桌面）。
    var folderName: String
    /// 扫描时的修改时间、大小（从指纹里读，不再 stat 文件）。
    var modified: Date?
    var size: Int64?

    var id: String { record.fingerprint }
    var name: String { record.name }
    var confidence: Double { record.topicID == nil ? 0 : record.confidence }
    var modifiedSort: Date { modified ?? .distantPast }
    var path: String { record.path }

    init(record: AIIndexRecord, topics: [AITopic], folderName: String) {
        self.record = record
        let index = record.topicID.flatMap { id in topics.firstIndex { $0.id == id } }
        topicName = index.map { topics[$0].name } ?? ""
        topicOrder = index ?? Int.max
        self.folderName = folderName
        let parts = AIFingerprint.parts(record.fingerprint)
        modified = parts?.modified
        size = parts?.size
    }
}

enum AIReviewSortKey: String, CaseIterable {
    case name
    case topic
    case confidence
    case folder
    case modified

    /// 点表头第一次时的方向：名字、主题、位置从小到大；置信度、日期从大到小（和访达日期列一样新的在前）。
    var defaultAscending: Bool {
        switch self {
        case .name, .topic, .folder: return true
        case .confidence, .modified: return false
        }
    }
}

struct AIReviewSort: Equatable {
    var key: AIReviewSortKey
    var ascending: Bool

    static let `default` = AIReviewSort(key: .confidence, ascending: false)

    /// 存进 UserDefaults 的样子：「key:asc」/「key:desc」。认不出就用默认。
    var raw: String { "\(key.rawValue):\(ascending ? "asc" : "desc")" }

    init(key: AIReviewSortKey, ascending: Bool) {
        self.key = key
        self.ascending = ascending
    }

    init(raw: String) {
        let parts = raw.split(separator: ":").map(String.init)
        guard parts.count == 2, let key = AIReviewSortKey(rawValue: parts[0]), ["asc", "desc"].contains(parts[1]) else {
            self = .default
            return
        }
        self.init(key: key, ascending: parts[1] == "asc")
    }
}

extension AIReviewLogic {
    /// 排序：主键相同时按名字（访达规则：数字按大小）、再按指纹，结果稳定（同样的数据每次同样的顺序）。
    static func sorted(_ rows: [AIReviewRow], by sort: AIReviewSort) -> [AIReviewRow] {
        rows.sorted { a, b in
            let primary = compare(a, b, key: sort.key)
            if primary != .orderedSame { return sort.ascending ? primary == .orderedAscending : primary == .orderedDescending }
            let byName = a.name.localizedStandardCompare(b.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return a.id < b.id
        }
    }

    private static func compare(_ a: AIReviewRow, _ b: AIReviewRow, key: AIReviewSortKey) -> ComparisonResult {
        switch key {
        case .name:
            return a.name.localizedStandardCompare(b.name)
        case .topic:
            if a.topicOrder != b.topicOrder { return a.topicOrder < b.topicOrder ? .orderedAscending : .orderedDescending }
            return .orderedSame
        case .confidence:
            if a.confidence != b.confidence { return a.confidence < b.confidence ? .orderedAscending : .orderedDescending }
            return .orderedSame
        case .folder:
            return a.folderName.localizedStandardCompare(b.folderName)
        case .modified:
            if a.modifiedSort != b.modifiedSort { return a.modifiedSort < b.modifiedSort ? .orderedAscending : .orderedDescending }
            return .orderedSame
        }
    }
}

extension AIFingerprint {
    /// 从指纹（卷 UUID | inode | 大小 | 修改时间纳秒）里读出大小和修改时间。格式不对时为 nil。
    static func parts(_ fingerprint: String) -> (size: Int64, modified: Date)? {
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, let size = Int64(parts[2]), let nanos = Int64(parts[3]) else { return nil }
        let whole: TimeInterval = TimeInterval(nanos / 1_000_000_000)
        let fraction: TimeInterval = TimeInterval(nanos % 1_000_000_000) / 1e9
        return (size, Date(timeIntervalSince1970: whole + fraction))
    }
}

// MARK: - 移到废纸篓：复查和放回

/// 移到废纸篓前，文件现在的样子（lstat，不读内容、不触发下载）。
struct AIFileSnapshot: Equatable {
    var fingerprint: String
    var isRegular: Bool
    /// 只在云端的占位。
    var isDataless: Bool
}

/// 一个文件这次能不能移到废纸篓。
enum AITrashCheck: Equatable {
    case ok
    /// 文件不在了。
    case missing
    /// 建议之后文件改过（大小 / 修改时间 / inode 变了，或者路径上已经换成了别的文件）。
    case changed
    /// 不是普通文件了（换成了文件夹、符号链接……）。
    case notRegular
    /// 只在云端：不碰（移到废纸篓会让云端也跟着删）。
    case cloudOnly
}

enum AITrashLogic {
    /// 复查：只有和建议时一模一样（指纹相同）的普通本地文件才移到废纸篓。
    static func check(expectedFingerprint: String, current: AIFileSnapshot?) -> AITrashCheck {
        guard let current else { return .missing }
        guard current.isRegular else { return .notRegular }
        guard current.fingerprint == expectedFingerprint else { return .changed }
        if current.isDataless { return .cloudOnly }
        return .ok
    }

    /// ⌘Z 放回去的位置：原路径空着就放回原处；被别的文件占了就在名字后面加数字（「报告 2.pdf」「报告 3.pdf」），绝不覆盖。
    static func restoreTarget(original: String, exists: (String) -> Bool) -> String {
        guard exists(original) else { return original }
        let folder = (original as NSString).deletingLastPathComponent
        let fileName = (original as NSString).lastPathComponent
        let ext = (fileName as NSString).pathExtension
        // 「.zshrc」这种只有点开头的名字没有扩展名。
        let hasExt = !ext.isEmpty && fileName.count > ext.count + 1
        let base = hasExt ? (fileName as NSString).deletingPathExtension : fileName
        var n = 2
        while true {
            let name = hasExt ? "\(base) \(n).\(ext)" : "\(base) \(n)"
            let candidate = (folder as NSString).appendingPathComponent(name)
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    /// 读文件现在的样子：卷 UUID 和扫描时一样取所在文件夹的（取不到时用 dev 号），这样算出的指纹和扫描时可比。
    static func snapshot(path: String) -> AIFileSnapshot? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        var folderInfo = stat()
        let device = lstat(folder, &folderInfo) == 0 ? folderInfo.st_dev : info.st_dev
        let volume = (try? URL(fileURLWithPath: folder, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]))?
            .volumeUUIDString ?? "dev\(device)"
        let seconds: Int64 = Int64(info.st_mtimespec.tv_sec)
        let nanoPart: Int64 = Int64(info.st_mtimespec.tv_nsec)
        let nanos: Int64 = seconds * 1_000_000_000 + nanoPart
        let fingerprint = AIFingerprint.make(volume: volume, inode: UInt64(info.st_ino), size: Int64(info.st_size), modifiedNanos: nanos)
        let regular = AIFolderScanner.fileType(info.st_mode) == AIFolderScanner.typeRegular
        return AIFileSnapshot(fingerprint: fingerprint, isRegular: regular,
                              isDataless: AIFolderScanner.isDataless(flags: info.st_flags))
    }
}
