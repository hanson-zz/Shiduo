import Foundation
import UniformTypeIdentifiers

// 拾掇 Pro「工作区」的模型和纯逻辑（单元测试也编译这个文件，只依赖 Foundation）。
//
// 一个工作区 = 若干个「来源」文件夹（本地、iCloud 云盘、外接硬盘都行）。工作区只记位置：
// 书签 + 最后的路径 + 卷 UUID / 相对路径（外接硬盘），从不移动、复制、改动原文件。
// 存在 UserDefaults 的 "workspaces" 键里（带版本号的 JSON，和「备份到硬盘」的配对一样），
// 读的时候宽松解码：缺的字段用默认值，认不出的字段忽略，一个工作区坏了只丢那一个。
// 文件夹墙（pinnedFolders）保持原样，不迁移、不改。

// MARK: - 模型

/// 文件分成四类（分段标签和「分类」卡片用）；文件夹单独数。
enum WorkspaceFileKind: String, Codable, CaseIterable, Hashable {
    case image
    case document
    case video
    case other
}

/// 来源在哪（来源卡片上的小字：桌面 / 文稿 / 下载 / iCloud 云盘 / 外接硬盘 / 本地）。
enum WorkspaceSourceKind: String, Codable, Hashable {
    case local
    case desktop
    case documents
    case downloads
    case iCloud
    /// 第三方云盘（~/Library/CloudStorage：Dropbox、OneDrive、Google Drive……）。
    case cloudDrive
    case external
}

/// 最近文件 / 分段标签里的一个文件（扫描时记下的，不是实时的）。
struct WorkspaceFileEntry: Codable, Equatable, Hashable {
    var path: String
    var name: String
    var modified: Date
    var bytes: Int64
    var kind: WorkspaceFileKind
    /// 只在 iCloud 云端、本机没下载：不取缩略图、不预览、不打包，免得触发下载。
    var cloudOnly: Bool
    /// 文件夹（「文件夹」标签里的条目）。
    var isFolder: Bool

    init(path: String, name: String, modified: Date, bytes: Int64, kind: WorkspaceFileKind,
         cloudOnly: Bool = false, isFolder: Bool = false) {
        self.path = path
        self.name = name
        self.modified = modified
        self.bytes = bytes
        self.kind = kind
        self.cloudOnly = cloudOnly
        self.isFolder = isFolder
    }

    private enum CodingKeys: String, CodingKey { case path, name, modified, bytes, kind, cloudOnly, isFolder }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        name = (try? c.decode(String.self, forKey: .name)) ?? (path as NSString).lastPathComponent
        modified = (try? c.decode(Date.self, forKey: .modified)) ?? .distantPast
        bytes = (try? c.decode(Int64.self, forKey: .bytes)) ?? 0
        kind = (try? c.decode(WorkspaceFileKind.self, forKey: .kind)) ?? .other
        cloudOnly = (try? c.decode(Bool.self, forKey: .cloudOnly)) ?? false
        isFolder = (try? c.decode(Bool.self, forKey: .isFolder)) ?? false
    }
}

/// 一个来源上次扫描的统计（缓存：硬盘拔掉、离线时照样显示）。
struct WorkspaceSourceStats: Codable, Equatable {
    var fileCount = 0
    var folderCount = 0
    var bytes: Int64 = 0
    var images = 0
    var documents = 0
    var videos = 0
    var others = 0
    /// 只在云端的文件个数（算进总数，但不下载）。
    var cloudOnly = 0
    /// 只在云端的文件加起来的大小（打包前估算本机大小时要减掉）。
    var cloudBytes: Int64 = 0
    var lastModified: Date?
    var scannedAt = Date.distantPast
    /// 文件太多，扫到上限就停了（数字是「至少」）。
    var truncated = false
    /// 整个目录都在云端（「优化储存空间」/ 云盘「仅在线」）没往下数的文件夹个数：数字不全。
    var cloudFolders = 0
    /// 没有权限读取的子文件夹个数（里面的文件没算进来）。
    var unreadableFolders = 0
    /// 最近修改的几个文件（新的在前，最多 WorkspaceLogic.cachedRecentLimit 个）。
    var recent: [WorkspaceFileEntry] = []

    init() {}

    func count(_ kind: WorkspaceFileKind) -> Int {
        switch kind {
        case .image: return images
        case .document: return documents
        case .video: return videos
        case .other: return others
        }
    }

    mutating func add(_ kind: WorkspaceFileKind) {
        switch kind {
        case .image: images += 1
        case .document: documents += 1
        case .video: videos += 1
        case .other: others += 1
        }
    }

    private enum CodingKeys: String, CodingKey {
        case fileCount, folderCount, bytes, images, documents, videos, others, cloudOnly, cloudBytes, lastModified, scannedAt, truncated, cloudFolders, unreadableFolders, recent
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fileCount = (try? c.decode(Int.self, forKey: .fileCount)) ?? 0
        folderCount = (try? c.decode(Int.self, forKey: .folderCount)) ?? 0
        bytes = (try? c.decode(Int64.self, forKey: .bytes)) ?? 0
        images = (try? c.decode(Int.self, forKey: .images)) ?? 0
        documents = (try? c.decode(Int.self, forKey: .documents)) ?? 0
        videos = (try? c.decode(Int.self, forKey: .videos)) ?? 0
        others = (try? c.decode(Int.self, forKey: .others)) ?? 0
        cloudOnly = (try? c.decode(Int.self, forKey: .cloudOnly)) ?? 0
        cloudBytes = (try? c.decode(Int64.self, forKey: .cloudBytes)) ?? 0
        lastModified = try? c.decode(Date.self, forKey: .lastModified)
        scannedAt = (try? c.decode(Date.self, forKey: .scannedAt)) ?? .distantPast
        truncated = (try? c.decode(Bool.self, forKey: .truncated)) ?? false
        cloudFolders = (try? c.decode(Int.self, forKey: .cloudFolders)) ?? 0
        unreadableFolders = (try? c.decode(Int.self, forKey: .unreadableFolders)) ?? 0
        recent = WorkspaceLossy.decodeArray(WorkspaceFileEntry.self, c, .recent)
    }
}

/// 工作区里的一个来源：只记位置。
struct WorkspaceSource: Codable, Identifiable, Equatable {
    var id: UUID
    /// 普通书签（拾掇没开沙盒）：文件夹改名 / 挪地方后跟过去。
    var bookmark: Data?
    /// 上次解析出的路径（书签解析不了时兜底）。
    var path: String
    var kind: WorkspaceSourceKind
    /// 外接硬盘：卷 UUID、名字、容量（认盘用，和「备份到硬盘」同一套规则）、文件夹相对于硬盘根目录的路径。
    var volumeUUID: String?
    var volumeName: String?
    var volumeCapacity: Int64
    var relativePath: String?
    var added: Date
    /// 上次扫描的统计（缓存）。
    var stats: WorkspaceSourceStats?
    /// 这一版认不出的字段（以后版本加的）：原样留着，存的时候写回去。
    var unknownFields: [String: WorkspaceJSON] = [:]

    init(id: UUID = UUID(), bookmark: Data? = nil, path: String, kind: WorkspaceSourceKind = .local,
         volumeUUID: String? = nil, volumeName: String? = nil, volumeCapacity: Int64 = 0,
         relativePath: String? = nil, added: Date = Date(), stats: WorkspaceSourceStats? = nil) {
        self.id = id
        self.bookmark = bookmark
        self.path = path
        self.kind = kind
        self.volumeUUID = volumeUUID
        self.volumeName = volumeName
        self.volumeCapacity = volumeCapacity
        self.relativePath = relativePath
        self.added = added
        self.stats = stats
    }

    /// 显示的名字：文件夹名。
    var name: String {
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    /// 在可以断开的卷上（外接硬盘、第二块内置盘 / 分区、网络盘）：断开后显示「硬盘未连接」，不显示「找不到了」。
    var isOnExternalVolume: Bool {
        kind == .external || !(volumeUUID ?? "").isEmpty || (!(volumeName ?? "").isEmpty && relativePath != nil)
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, bookmark, path, kind, volumeUUID, volumeName, volumeCapacity, relativePath, added, stats
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        bookmark = try? c.decode(Data.self, forKey: .bookmark)
        path = try c.decode(String.self, forKey: .path)
        var extra = WorkspaceUnknownFields.decode(decoder, known: Set(CodingKeys.allCases.map(\.rawValue)))
        // 以后版本加的新位置类型：这一版认不出就当「本地」（原来的值留在 unknownFields 里，存的时候写回去）。
        if let raw = try? c.decode(String.self, forKey: .kind), WorkspaceSourceKind(rawValue: raw) == nil {
            kind = .local
            extra["kind"] = .string(raw)
        } else {
            kind = (try? c.decode(WorkspaceSourceKind.self, forKey: .kind)) ?? .local
        }
        volumeUUID = try? c.decode(String.self, forKey: .volumeUUID)
        volumeName = try? c.decode(String.self, forKey: .volumeName)
        volumeCapacity = (try? c.decode(Int64.self, forKey: .volumeCapacity)) ?? 0
        relativePath = try? c.decode(String.self, forKey: .relativePath)
        added = (try? c.decode(Date.self, forKey: .added)) ?? Date()
        stats = try? c.decode(WorkspaceSourceStats.self, forKey: .stats)
        unknownFields = extra
    }

    func encode(to encoder: Encoder) throws {
        // 先写认不出的字段，再写这一版的字段（同名时这一版的值为准；认不出的位置类型写回原值）。
        try WorkspaceUnknownFields.encode(unknownFields, to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(bookmark, forKey: .bookmark)
        try c.encode(path, forKey: .path)
        if unknownFields["kind"] == nil || kind != .local { try c.encode(kind, forKey: .kind) }
        try c.encodeIfPresent(volumeUUID, forKey: .volumeUUID)
        try c.encodeIfPresent(volumeName, forKey: .volumeName)
        try c.encode(volumeCapacity, forKey: .volumeCapacity)
        try c.encodeIfPresent(relativePath, forKey: .relativePath)
        try c.encode(added, forKey: .added)
        try c.encodeIfPresent(stats, forKey: .stats)
    }
}

struct Workspace: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    /// 颜色：FolderPalette.colors 的下标（越界时按默认色）。
    var colorIndex: Int
    /// SF Symbol 名字（WorkspaceLogic.symbols 里的一个）。
    var symbol: String
    var sources: [WorkspaceSource]
    var created: Date
    /// 这一版认不出的字段（以后版本加的）：原样留着，存的时候写回去。
    var unknownFields: [String: WorkspaceJSON] = [:]

    init(id: UUID = UUID(), name: String, colorIndex: Int = WorkspaceLogic.defaultColorIndex,
         symbol: String = WorkspaceLogic.defaultSymbol, sources: [WorkspaceSource] = [], created: Date = Date()) {
        self.id = id
        self.name = name
        self.colorIndex = colorIndex
        self.symbol = symbol
        self.sources = sources
        self.created = created
    }

    private enum CodingKeys: String, CodingKey, CaseIterable { case id, name, colorIndex, symbol, sources, created }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        colorIndex = (try? c.decode(Int.self, forKey: .colorIndex)) ?? WorkspaceLogic.defaultColorIndex
        symbol = (try? c.decode(String.self, forKey: .symbol)) ?? WorkspaceLogic.defaultSymbol
        sources = WorkspaceLossy.decodeArray(WorkspaceSource.self, c, .sources)
        created = (try? c.decode(Date.self, forKey: .created)) ?? Date()
        unknownFields = WorkspaceUnknownFields.decode(decoder, known: Set(CodingKeys.allCases.map(\.rawValue)))
    }

    func encode(to encoder: Encoder) throws {
        try WorkspaceUnknownFields.encode(unknownFields, to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(colorIndex, forKey: .colorIndex)
        try c.encode(symbol, forKey: .symbol)
        try c.encode(sources, forKey: .sources)
        try c.encode(created, forKey: .created)
    }
}

/// UserDefaults 里存的整份数据（带版本号）。
struct WorkspacesFile: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var workspaces: [Workspace]
    /// 已经自动建过「默认工作区」（用户删光了也不再自动建）。
    var seededDefault: Bool
    /// 这一版认不出的字段（以后版本加的）：原样留着，存的时候写回去。
    var unknownFields: [String: WorkspaceJSON] = [:]

    init(version: Int = WorkspacesFile.currentVersion, workspaces: [Workspace] = [], seededDefault: Bool = false) {
        self.version = version
        self.workspaces = workspaces
        self.seededDefault = seededDefault
    }

    private enum CodingKeys: String, CodingKey, CaseIterable { case version, workspaces, seededDefault }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 0
        workspaces = WorkspaceLossy.decodeArray(Workspace.self, c, .workspaces)
        seededDefault = (try? c.decode(Bool.self, forKey: .seededDefault)) ?? !workspaces.isEmpty
        unknownFields = WorkspaceUnknownFields.decode(decoder, known: Set(CodingKeys.allCases.map(\.rawValue)))
    }

    func encode(to encoder: Encoder) throws {
        try WorkspaceUnknownFields.encode(unknownFields, to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(workspaces, forKey: .workspaces)
        try c.encode(seededDefault, forKey: .seededDefault)
    }
}

/// 任意 JSON 值（保留认不出的字段用）。
enum WorkspaceJSON: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([WorkspaceJSON])
    case object([String: WorkspaceJSON])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let value = try? c.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? c.decode(Double.self) {
            self = .number(value)
        } else if let value = try? c.decode(String.self) {
            self = .string(value)
        } else if let value = try? c.decode([WorkspaceJSON].self) {
            self = .array(value)
        } else {
            self = .object(try c.decode([String: WorkspaceJSON].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .number(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }

    var arrayValue: [WorkspaceJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: WorkspaceJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }
}

/// 读 / 写认不出的字段。
enum WorkspaceUnknownFields {
    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    static func decode(_ decoder: Decoder, known: Set<String>) -> [String: WorkspaceJSON] {
        guard let c = try? decoder.container(keyedBy: AnyKey.self) else { return [:] }
        var out: [String: WorkspaceJSON] = [:]
        for key in c.allKeys where !known.contains(key.stringValue) {
            if let value = try? c.decode(WorkspaceJSON.self, forKey: key) { out[key.stringValue] = value }
        }
        return out
    }

    static func encode(_ fields: [String: WorkspaceJSON], to encoder: Encoder) throws {
        guard !fields.isEmpty else { return }
        var c = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in fields { try c.encode(value, forKey: AnyKey(key)) }
    }
}

/// 数组里一项读不出来只丢那一项。
enum WorkspaceLossy {
    private struct Item<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    static func decodeArray<T: Decodable, K: CodingKey>(_ type: T.Type, _ c: KeyedDecodingContainer<K>, _ key: K) -> [T] {
        ((try? c.decode([Item<T>].self, forKey: key)) ?? []).compactMap(\.value)
    }
}

/// 从 UserDefaults 读出来的结果：要不要先备份原始数据、这次运行能不能写回去。
struct WorkspacesLoad {
    var file: WorkspacesFile
    /// 原始数据要先原样备份（读不出来、来自更新的版本、有工作区 / 来源读丢了）。
    var needsBackup = false
    /// 只读：数据来自更新版本的拾掇，这次运行一律不写回去（免得把新版本的数据改坏、丢字段）。
    var readOnly = false
    /// 要马上存一次（第一次用，刚建了默认工作区）。其他情况读完不存。
    var needsSave = false
}

enum WorkspaceCodec {
    /// 备份键的前缀：workspaces.backup.<时间（到毫秒，UTC）>-<UUID>。
    static let backupPrefix = "workspaces.backup."

    /// 备份键：时间精确到毫秒，再加一个 UUID，同一秒（甚至同一毫秒）里的两份备份也不会撞键互相覆盖。
    static func backupKey(_ date: Date, id: UUID = UUID()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss.SSS"
        return backupPrefix + formatter.string(from: date) + "-" + id.uuidString
    }

    /// 启动时读配置：什么情况都不会拿默认值覆盖用户原来的数据。
    /// 读不出来（损坏）：先备份原始数据，这次用一个默认工作区，但不马上保存；
    /// 版本号比这一版新：备份 + 只读；有工作区 / 来源读丢了：备份（用户改了东西再存时原始数据还在备份里）。
    static func load(_ data: Data?) -> WorkspacesLoad {
        guard let data else { return WorkspacesLoad(file: decode(nil), needsSave: true) }
        let file = decode(data)
        guard let raw = try? JSONDecoder().decode(WorkspaceJSON.self, from: data), let top = raw.objectValue else {
            return WorkspacesLoad(file: file, needsBackup: true)
        }
        let version = Int(top["version"]?.numberValue ?? 0)
        let newer = version > WorkspacesFile.currentVersion
        let rawWorkspaces = top["workspaces"]?.arrayValue ?? []
        let rawSources = rawWorkspaces.reduce(0) { $0 + ($1.objectValue?["sources"]?.arrayValue?.count ?? 0) }
        let decodedSources = file.workspaces.reduce(0) { $0 + $1.sources.count }
        let lost = file.workspaces.count < rawWorkspaces.count || decodedSources < rawSources
        return WorkspacesLoad(file: file, needsBackup: newer || lost, readOnly: newer)
    }

    /// 读：读不出来就是空的（还没建过）；路径不是绝对路径的来源丢掉；同一个 id 只留第一个。
    static func decode(_ data: Data?) -> WorkspacesFile {
        guard let data else { return WorkspaceLogic.migrate(WorkspacesFile(version: WorkspacesFile.currentVersion)) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var file = try? decoder.decode(WorkspacesFile.self, from: data) else {
            return WorkspaceLogic.migrate(WorkspacesFile(version: WorkspacesFile.currentVersion))
        }
        var seenWorkspaces = Set<UUID>()
        file.workspaces = file.workspaces.compactMap { workspace -> Workspace? in
            guard seenWorkspaces.insert(workspace.id).inserted else { return nil }
            var cleaned = workspace
            if cleaned.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cleaned.name = WorkspaceLogic.defaultName
            }
            var seenSources = Set<UUID>()
            cleaned.sources = workspace.sources.compactMap { source -> WorkspaceSource? in
                guard source.path.hasPrefix("/"), seenSources.insert(source.id).inserted else { return nil }
                var s = source
                if let rel = s.relativePath { s.relativePath = FolderBackupLogic.sanitizedRelative(rel) }
                return s
            }
            return cleaned
        }
        return WorkspaceLogic.migrate(file)
    }

    static func encode(_ file: WorkspacesFile) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var out = file
        out.version = max(file.version, WorkspacesFile.currentVersion)
        return try? encoder.encode(out)
    }
}

// MARK: - 状态

/// 来源此刻能不能用。
enum WorkspaceSourceAvailability: Equatable {
    /// 在，路径是现在的位置（书签跟过去之后的）。
    case online(path: String)
    /// 外接硬盘没接上：保留记录和缓存，接上后自动恢复。
    case offline(volumeName: String)
    /// 找不到了（被删、被移到废纸篓、盘接上了但文件夹不在了）。
    case missing

    var path: String? {
        if case .online(let path) = self { return path }
        return nil
    }

    var isOnline: Bool { path != nil }
    var isOffline: Bool {
        if case .offline = self { return true }
        return false
    }
}

/// 加来源时哪里不对。
enum WorkspaceAddProblem: Equatable {
    case alreadyAdded(String)
    case insideExisting(String)
    /// 新加的文件夹是已有来源的上层文件夹（父文件夹后加）：可以换成它（只移除那几个子来源的记录）。
    case containsExisting(ids: [UUID], names: [String])
    /// 范围太大（整个磁盘、用户文件夹、资源库）：会扫几十万个文件、连续弹权限框。
    case tooBroad
    case notFolder
}

/// 工作区里所有来源加起来的数字。
struct WorkspaceTotals: Equatable {
    var sources = 0
    var fileCount = 0
    var folderCount = 0
    var bytes: Int64 = 0
    var images = 0
    var documents = 0
    var videos = 0
    var others = 0
    var cloudOnly = 0
    var cloudBytes: Int64 = 0
    var lastModified: Date?
    /// 有来源还没扫过（数字不全）。
    var incomplete = false
    /// 有来源只数了一部分（到上限、整个目录在云端、子文件夹没权限）：数字是「至少」。
    var truncated = false

    func count(_ kind: WorkspaceFileKind) -> Int {
        switch kind {
        case .image: return images
        case .document: return documents
        case .video: return videos
        case .other: return others
        }
    }
}

// MARK: - 逻辑

enum WorkspaceLogic {
    static var defaultName: String { String(localized: "默认工作区") }
    /// FolderPalette.colors 里的「淡紫」。
    static let defaultColorIndex = 5
    static let defaultSymbol = "folder"
    static let maxNameLength = 60
    /// 缓存里每个来源记几个最近文件。
    static let cachedRecentLimit = 24

    /// 「修改图标」可选的符号。
    static let symbols: [String] = [
        "folder", "briefcase", "paintpalette", "camera", "film", "photo", "doc.text", "book",
        "music.note", "shippingbox", "hammer", "chart.bar", "person.2", "cart", "graduationcap",
        "star", "heart", "leaf", "airplane", "house",
    ]

    // MARK: 版本 / 迁移

    /// 读出来以后整理一遍：第一次用时建一个空的「默认工作区」；版本号补到当前版本。
    static func migrate(_ file: WorkspacesFile) -> WorkspacesFile {
        var out = file
        if !out.seededDefault {
            if out.workspaces.isEmpty {
                out.workspaces = [Workspace(name: defaultName)]
            }
            out.seededDefault = true
        }
        if out.version < WorkspacesFile.currentVersion { out.version = WorkspacesFile.currentVersion }
        return out
    }

    // MARK: 名字 / 排序

    /// 改名：换行、制表符换成空格，去掉看不见的控制字符和格式字符（零宽空格等；emoji 里的零宽连接符保留），
    /// 去掉首尾空白，太长截断；剩下是空的（或只剩看不见的字符）返回 nil（不改）。
    static func sanitizedName(_ raw: String) -> String? {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                scalars.append(" ")
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format:
                // 零宽连接符（U+200D）是组合 emoji 的一部分，留着。
                if scalar.value == 0x200D { scalars.append(scalar) }
            default:
                scalars.append(scalar)
            }
        }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.contains(where: { $0.value != 0x200D }) else { return nil }
        return String(trimmed.prefix(maxNameLength))
    }

    /// 改名后不和别的工作区重名：重了就加「 2」「 3」……（不分大小写）。
    static func uniqueName(_ name: String, existing: [String]) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)".lowercased()) { n += 1 }
        return "\(name) \(n)"
    }

    /// 新建工作区的名字：「新工作区」「新工作区 2」……不和已有的重名。
    static func newName(existing: [String]) -> String {
        let base = String(localized: "新工作区")
        let taken = Set(existing)
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// 拖动排序（和 SwiftUI 的 move(fromOffsets:toOffset:) 一样的含义）。
    static func move<T>(_ list: [T], from source: IndexSet, to destination: Int) -> [T] {
        let moving = source.sorted().filter { $0 >= 0 && $0 < list.count }
        guard !moving.isEmpty else { return list }
        var rest: [T] = []
        var picked: [T] = []
        for (i, element) in list.enumerated() {
            if moving.contains(i) { picked.append(element) } else { rest.append(element) }
        }
        let before = moving.filter { $0 < destination }.count
        let insertAt = min(max(destination - before, 0), rest.count)
        rest.insert(contentsOf: picked, at: insertAt)
        return rest
    }

    // MARK: 来源

    /// 来源在哪。isExternalVolume：所在的卷是外接的（BackupVolumeInfo.isExternal）。
    static func kind(forPath path: String, home: String, isExternalVolume: Bool) -> WorkspaceSourceKind {
        if isExternalVolume { return .external }
        let p = FolderBackupLogic.standardized(path)
        let h = FolderBackupLogic.standardized(home)
        if FolderBackupLogic.isInside(p, h + "/Library/Mobile Documents") { return .iCloud }
        if FolderBackupLogic.isInside(p, h + "/Library/CloudStorage") { return .cloudDrive }
        if FolderBackupLogic.isInside(p, h + "/Desktop") { return .desktop }
        if FolderBackupLogic.isInside(p, h + "/Downloads") { return .downloads }
        if FolderBackupLogic.isInside(p, h + "/Documents") { return .documents }
        return .local
    }

    /// 卷是不是启动盘（/ 或 /System/Volumes/…）。不是的都可能被断开（外接盘、第二块内置盘、网络盘）。
    static func isStartupVolume(_ volume: BackupVolumeInfo) -> Bool {
        let mount = FolderBackupLogic.standardized(volume.mountPath)
        return mount == "/" || FolderBackupLogic.isInside(mount, "/System/Volumes")
    }

    /// 路径在 /Volumes/<盘名>/ 下：返回挂载点和盘名。
    static func volumeRoot(ofPath path: String) -> (mount: String, name: String)? {
        let parts = FolderBackupLogic.standardized(path).split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
        return ("/Volumes/" + parts[1], String(parts[1]))
    }

    /// 新建一个来源（只做书签、记路径；volume 是文件夹所在的卷，读不到传 nil）。
    /// 不在启动盘上的（外接盘、第二块内置盘、网络盘）都记下卷 UUID / 名字 / 相对路径：断开后显示「未连接」而不是「找不到了」。
    static func makeSource(url: URL, volume: BackupVolumeInfo?, home: String = NSHomeDirectory()) -> WorkspaceSource {
        let path = FolderBackupLogic.standardized(url.path)
        let external = volume?.isExternal ?? false
        var source = WorkspaceSource(
            bookmark: try? URL(fileURLWithPath: path, isDirectory: true).bookmarkData(),
            path: path,
            kind: kind(forPath: path, home: home, isExternalVolume: external)
        )
        if let volume {
            if external || !isStartupVolume(volume) {
                source.volumeUUID = volume.uuid
                source.volumeName = volume.name
                source.volumeCapacity = volume.capacity
                source.relativePath = FolderBackupLogic.relativePath(of: path, inVolume: volume.mountPath)
            }
        } else if let root = volumeRoot(ofPath: path) {
            // 读不到卷信息（网络盘没响应等）：至少按 /Volumes/<盘名> 记下来。
            source.volumeName = root.name
            source.relativePath = FolderBackupLogic.relativePath(of: path, inVolume: root.mount)
        }
        return source
    }

    /// 能不能加进这个工作区：同一个文件夹、已有来源里面的子文件夹不再加；
    /// 已有来源的上层文件夹要先问用户（换掉那几个子来源），不然数字、ZIP 会重复算。
    static func addProblem(path: String, existing: [WorkspaceSource], home: String = NSHomeDirectory()) -> WorkspaceAddProblem? {
        let p = FolderBackupLogic.standardized(path)
        if isTooBroad(p, home: home) { return .tooBroad }
        for source in existing {
            let s = FolderBackupLogic.standardized(source.path)
            if s.lowercased() == p.lowercased() { return .alreadyAdded(source.name) }
            if FolderBackupLogic.isInside(p, s) { return .insideExisting(source.name) }
        }
        let children = existing.filter { FolderBackupLogic.isInside($0.path, p) }
        if !children.isEmpty { return .containsExisting(ids: children.map(\.id), names: children.map(\.name)) }
        return nil
    }

    /// 范围太大的文件夹：根目录、/Users、/Volumes、系统目录、用户文件夹本身、资源库。
    static func isTooBroad(_ path: String, home: String) -> Bool {
        let p = FolderBackupLogic.standardized(path).lowercased()
        let h = FolderBackupLogic.standardized(home).lowercased()
        let broad = ["/", "/users", "/volumes", "/system", "/system/volumes/data", "/library", "/applications", "/private",
                     h, h + "/library"]
        return broad.contains(p)
    }

    /// 同一个工作区里落在别的来源里面的来源（来源 id → 包含它的来源的名字）。
    /// 统计、最近文件、打包都跳过它们，免得同一批文件算两遍；路径一样的只留前面那个。
    /// items 用来源此刻的路径（书签跟着改名 / 移动以后的）。
    static func nestedSources(_ items: [(id: UUID, path: String, name: String)]) -> [UUID: String] {
        var out: [UUID: String] = [:]
        let paths = items.map { FolderBackupLogic.standardized($0.path).lowercased() }
        for (i, item) in items.enumerated() {
            for (j, other) in items.enumerated() where i != j && out[other.id] == nil {
                guard FolderBackupLogic.isInside(paths[i], paths[j]) else { continue }
                // 路径完全一样：只把后面的那个算重复。
                if paths[i] == paths[j] && j > i { continue }
                out[item.id] = other.name
                break
            }
        }
        return out
    }

    /// 这块卷是不是来源所在的硬盘：有 UUID 只认 UUID；没有时「名字 + 容量」都一样才算（同「备份到硬盘」）。
    /// 容量读不到（记录的或现在的是 0，部分 FAT / NTFS / 网络卷）时只能按名字认：
    /// 接上以后还要相对路径上的文件夹真的在，才算在线（见 availability）。
    static func matches(_ source: WorkspaceSource, volume: BackupVolumeInfo) -> Bool {
        if let want = source.volumeUUID, !want.isEmpty {
            guard let have = volume.uuid else { return false }
            return have.caseInsensitiveCompare(want) == .orderedSame
        }
        guard let name = source.volumeName, !name.isEmpty, volume.name == name else { return false }
        if source.volumeCapacity > 0 && volume.capacity > 0 { return volume.capacity == source.volumeCapacity }
        return true
    }

    static func isInTrash(_ path: String) -> Bool {
        path.contains("/.Trash/") || path.contains("/.Trashes/")
    }

    /// 判定来源现在的状态。resolvedPath：书签解析出的路径（解析不了为 nil）；
    /// mounted：现在挂着的卷；isFolder：这个路径现在是不是一个文件夹。
    static func availability(of source: WorkspaceSource, resolvedPath: String?, mounted: [BackupVolumeInfo],
                             isFolder: (String) -> Bool) -> WorkspaceSourceAvailability {
        if source.isOnExternalVolume {
            guard let volume = mounted.first(where: { matches(source, volume: $0) }) else {
                return .offline(volumeName: source.volumeName ?? source.name)
            }
            // 盘接着：先信书签（文件夹在盘里改了名也认得，但只认同一块盘里的位置）。
            if let resolved = resolvedPath, !isInTrash(resolved),
               FolderBackupLogic.isInside(resolved, volume.mountPath), isFolder(resolved) {
                return .online(path: FolderBackupLogic.standardized(resolved))
            }
            if let rel = source.relativePath.flatMap(FolderBackupLogic.sanitizedRelative) {
                let mount = FolderBackupLogic.standardized(volume.mountPath)
                let candidate = rel.isEmpty ? mount : (mount as NSString).appendingPathComponent(rel)
                if isFolder(candidate) { return .online(path: candidate) }
            }
            return .missing
        }
        // 1.0 加的、没记卷的来源：路径在 /Volumes/<盘> 下而那块盘现在没挂着 → 「未连接」，不是「找不到了」。
        // （盘被强拔后 /Volumes/<盘> 可能残留一个空目录：不能当成在线。）
        if let root = volumeRoot(ofPath: source.path),
           !mounted.contains(where: { FolderBackupLogic.standardized($0.mountPath).lowercased() == root.mount.lowercased() }) {
            if let resolved = resolvedPath, !isInTrash(resolved), volumeRoot(ofPath: resolved) == nil, isFolder(resolved) {
                return .online(path: FolderBackupLogic.standardized(resolved))
            }
            return .offline(volumeName: root.name)
        }
        if let resolved = resolvedPath, !isInTrash(resolved), isFolder(resolved) {
            return .online(path: FolderBackupLogic.standardized(resolved))
        }
        if !isInTrash(source.path), isFolder(source.path) {
            return .online(path: FolderBackupLogic.standardized(source.path))
        }
        return .missing
    }

    // MARK: 统计

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "tif", "tiff", "bmp", "webp", "svg", "raw", "dng", "cr2", "nef", "arw",
        "psd", "ai", "sketch", "fig", "xd", "eps",
    ]
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "flv", "3gp", "mts", "m2ts"]
    private static let documentExtensions: Set<String> = [
        "pdf", "doc", "docx", "pages", "key", "numbers", "xls", "xlsx", "csv", "ppt", "pptx", "md", "txt", "rtf", "rtfd",
        "epub", "odt", "ods", "odp", "wps",
    ]

    /// 按扩展名和类型分类（设计稿 .psd / .ai / .sketch / .fig 算图片）。
    static func fileKind(ext rawExt: String, type: UTType?) -> WorkspaceFileKind {
        let ext = rawExt.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if documentExtensions.contains(ext) { return .document }
        if let type {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
            if type.conforms(to: .pdf) || type.conforms(to: .presentation) || type.conforms(to: .spreadsheet)
                || type.conforms(to: .rtf) || type.conforms(to: .plainText) {
                return .document
            }
        }
        return .other
    }

    /// 把各个来源的统计加起来。缓存也算（离线时显示缓存值）；没扫过的来源记 incomplete。
    static func totals(_ stats: [WorkspaceSourceStats?]) -> WorkspaceTotals {
        var t = WorkspaceTotals()
        t.sources = stats.count
        for s in stats {
            guard let s else {
                t.incomplete = true
                continue
            }
            t.fileCount += s.fileCount
            t.folderCount += s.folderCount
            t.bytes += s.bytes
            t.images += s.images
            t.documents += s.documents
            t.videos += s.videos
            t.others += s.others
            t.cloudOnly += s.cloudOnly
            t.cloudBytes += s.cloudBytes
            if s.truncated || s.cloudFolders > 0 || s.unreadableFolders > 0 { t.truncated = true }
            if let d = s.lastModified { t.lastModified = max(t.lastModified ?? d, d) }
        }
        return t
    }

    /// 合并几个来源的最近文件，新的在前。
    static func mergeRecent(_ lists: [[WorkspaceFileEntry]], limit: Int) -> [WorkspaceFileEntry] {
        var seen = Set<String>()
        return lists.joined()
            .sorted { $0.modified != $1.modified ? $0.modified > $1.modified : $0.path < $1.path }
            .filter { seen.insert($0.path).inserted }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: ZIP

    /// 不覆盖同名：「名字.zip」已有就「名字 2.zip」「名字 3.zip」……（和整理、暂存架压缩同一种编号）。
    static func uniqueURL(for name: String, in folder: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        var candidate = folder.appendingPathComponent(name)
        guard exists(candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        repeat {
            let newName = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = folder.appendingPathComponent(newName)
            n += 1
        } while exists(candidate.path)
        return candidate
    }

    /// ZIP 文件名：工作区名字里不能当文件名的字符换掉。
    static func zipName(for workspaceName: String) -> String {
        var name = workspaceName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        if name.isEmpty { name = String(localized: "工作区") }
        return name + ".zip"
    }

    /// ZIP 里每个来源占一个顶层文件夹，名字重复时加编号。
    static func uniqueFolderNames(_ names: [String]) -> [String] {
        var used = Set<String>()
        return names.map { raw in
            var base = raw.replacingOccurrences(of: "/", with: "-")
            if base.isEmpty || base == "." || base == ".." { base = String(localized: "来源") }
            var name = base
            var n = 2
            while used.contains(name.lowercased()) {
                name = "\(base) \(n)"
                n += 1
            }
            used.insert(name.lowercased())
            return name
        }
    }
}

// MARK: - 扫描

/// 扫一个来源文件夹（后台线程里跑；isCancelled 返回 true 就停下，返回 nil）。
/// 只读元数据：只在云端的 iCloud 文件不会被下载（不读内容、不取缩略图）。
enum WorkspaceScanner {
    struct Result: Equatable {
        var stats: WorkspaceSourceStats
        /// 每类最新的若干个（分段标签里显示）。
        var byKind: [WorkspaceFileKind: [WorkspaceFileEntry]]
        /// 第一层子文件夹（「文件夹」标签里显示），新的在前。
        var folders: [WorkspaceFileEntry]
        /// 所有文件（不含只在云端的）的总数：打包 ZIP 前的确认用。
        var localFileCount: Int
        var localBytes: Int64
        /// 来源根目录读不了（系统「文件与文件夹」权限没给、或没有读权限）：数字不可信，不能当成「0 个文件」。
        var permissionDenied = false
    }

    static let defaultMaxItems = 300_000
    static let perKindLimit = 200

    private static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        .contentTypeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ]

    /// 文件夹读不了时返回 errno（EPERM：系统「文件与文件夹」权限没给；EACCES：没有读权限；ENOENT：不在了），读得了返回 nil。
    static func readProblem(_ path: String) -> Int32? {
        guard let dir = opendir(path) else { return errno }
        closedir(dir)
        return nil
    }

    /// 文件夹是哪一个：设备号 + inode（跟符号链接）。读不到返回 nil。
    static func identity(_ path: String) -> [UInt64]? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), UInt64(info.st_ino)]
    }

    /// stat 的 st_flags 里的 SF_DATALESS：文件 / 文件夹只是个占位，内容在云端。
    /// iCloud 云盘和所有 File Provider 云盘（Dropbox、OneDrive、Google Drive、坚果云……）都用它。
    static let datalessFlag: UInt32 = 0x4000_0000

    static func isDataless(flags: UInt32) -> Bool { flags & datalessFlag != 0 }

    /// 读 st_flags 只是 lstat，不会触发下载。
    static func isDataless(path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return isDataless(flags: info.st_flags)
    }

    /// 只在云端、本机没有内容：iCloud 的下载状态，或者任何云盘的占位（SF_DATALESS）。
    /// path 为 nil 时只看 iCloud 的状态。
    static func isCloudOnly(_ values: URLResourceValues, path: String? = nil) -> Bool {
        if values.isUbiquitousItem == true, let status = values.ubiquitousItemDownloadingStatus, status != .current { return true }
        if let path, isDataless(path: path) { return true }
        return false
    }

    /// 是不是「没有权限」这一类错误（系统隐私权限、文件权限）。
    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError { return true }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isPermissionError(underlying) }
        return false
    }

    /// 文件包（.fcpbundle、.photoslibrary、.logicx、.rtfd、.app……）里所有文件加起来的大小和个数（不往包外走）。
    /// 取消了返回 nil。budget：最多数这么多项（和整个扫描的上限一起算）。
    static func packageSize(_ url: URL, budget: Int, isCancelled: () -> Bool) -> (bytes: Int64, items: Int, truncated: Bool)? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                              errorHandler: { _, _ in true }) else { return (0, 0, false) }
        var bytes: Int64 = 0
        var items = 0
        while let next = enumerator.nextObject() as? URL {
            items += 1
            if items % 400 == 0, isCancelled() { return nil }
            if items > budget { return (bytes, items, true) }
            guard let v = try? next.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            bytes += Int64(v.fileSize ?? v.totalFileAllocatedSize ?? 0)
        }
        return (bytes, items, false)
    }

    static func scan(root: URL, now: Date = Date(), maxItems: Int = defaultMaxItems, recentLimit: Int = WorkspaceLogic.cachedRecentLimit,
                     isCancelled: () -> Bool = { false }) -> Result? {
        let fm = FileManager.default
        var stats = WorkspaceSourceStats()
        var byKind: [WorkspaceFileKind: [WorkspaceFileEntry]] = [:]
        var folders: [WorkspaceFileEntry] = []
        var recent: [WorkspaceFileEntry] = []
        var localFiles = 0
        var localBytes: Int64 = 0
        // 根目录读不了（用户点了「不允许」、没给完全磁盘访问权限）：明确告诉调用方，不能当成「0 个文件」写进缓存。
        if let problem = readProblem(root.path) {
            guard problem == EPERM || problem == EACCES else { return nil }  // 不在了 / 断开了：没有结果，缓存不动
            return Result(stats: stats, byKind: [:], folders: [], localFileCount: 0, localBytes: 0, permissionDenied: true)
        }
        // 记下根目录是哪一个（设备 + inode）：扫完再看一眼，中途被拔盘、断开、换成别的就不认这次的结果。
        guard let rootIdentity = identity(root.path) else { return nil }
        // 子文件夹读不了：记下来（errorHandler 在别的地方调用，用一个盒子装；同一个文件夹只算一次）。
        final class Denied { var paths = Set<String>() }
        let denied = Denied()
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                             errorHandler: { url, error in
                                                 if WorkspaceScanner.isPermissionError(error) { denied.paths.insert(url.path) }
                                                 return true
                                             }) else { return nil }
        var seen = 0

        func keepNewest(_ list: inout [WorkspaceFileEntry], _ entry: WorkspaceFileEntry, limit: Int) {
            list.append(entry)
            if list.count > limit * 2 {
                list.sort { $0.modified > $1.modified }
                list.removeLast(list.count - limit)
            }
        }

        while let next = enumerator.nextObject() as? URL {
            seen += 1
            if seen % 400 == 0, isCancelled() { return nil }
            if seen > maxItems {
                stats.truncated = true
                break
            }
            guard let v = try? next.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isSymbolicLink == true { continue }
            let modified = v.contentModificationDate ?? .distantPast
            if v.isDirectory == true && v.isPackage != true {
                stats.folderCount += 1
                // 整个目录都在云端：不往下走（不然枚举会去云端拉目录列表，可能很慢），记下来「数字不全」。
                if isDataless(path: next.path) {
                    enumerator.skipDescendants()
                    stats.cloudFolders += 1
                } else if access(next.path, R_OK | X_OK) != 0 {
                    // 没有读权限的子文件夹（errorHandler 不一定报）：不往下走，记下来。
                    enumerator.skipDescendants()
                    denied.paths.insert(next.path)
                }
                if enumerator.level == 1 {
                    let entry = WorkspaceFileEntry(path: next.path, name: next.lastPathComponent, modified: modified,
                                                   bytes: 0, kind: .other, cloudOnly: false, isFolder: true)
                    keepNewest(&folders, entry, limit: perKindLimit)
                }
                continue
            }
            let cloud = isCloudOnly(v, path: next.path)
            var bytes = Int64(v.fileSize ?? 0)
            if v.isDirectory == true && v.isPackage == true && !cloud {
                // 文件包：系统不给它算大小，自己把包里的文件加起来（受取消和上限控制）；整个包算一个文件。
                guard let package = packageSize(next, budget: max(maxItems - seen, 0), isCancelled: isCancelled) else { return nil }
                bytes = package.bytes
                seen += package.items
                if package.truncated { stats.truncated = true }
            }
            let kind = WorkspaceLogic.fileKind(ext: next.pathExtension, type: v.contentType)
            stats.fileCount += 1
            stats.bytes += bytes
            stats.add(kind)
            if cloud {
                stats.cloudOnly += 1
                stats.cloudBytes += bytes
            } else {
                localFiles += 1
                localBytes += bytes
            }
            if modified != .distantPast {
                stats.lastModified = max(stats.lastModified ?? modified, modified)
            }
            let entry = WorkspaceFileEntry(path: next.path, name: next.lastPathComponent, modified: modified,
                                           bytes: bytes, kind: kind, cloudOnly: cloud)
            keepNewest(&byKind[kind, default: []], entry, limit: perKindLimit)
            keepNewest(&recent, entry, limit: recentLimit)
        }
        if isCancelled() { return nil }
        // 扫描期间根目录不见了（盘被拔、网络盘断开、被删）或被换成了别的：枚举器只会安静地停下，数字是半截的，不能写进缓存。
        // 权限被收回：和一开始就读不了一样，明确告诉调用方（缓存不动）。
        if let problem = readProblem(root.path) {
            guard problem == EPERM || problem == EACCES else { return nil }
            return Result(stats: WorkspaceSourceStats(), byKind: [:], folders: [], localFileCount: 0, localBytes: 0, permissionDenied: true)
        }
        guard let after = identity(root.path), after == rootIdentity else { return nil }
        stats.unreadableFolders = denied.paths.count
        for kind in WorkspaceFileKind.allCases {
            byKind[kind] = Array((byKind[kind] ?? []).sorted { $0.modified > $1.modified }.prefix(perKindLimit))
        }
        folders = Array(folders.sorted { $0.modified > $1.modified }.prefix(perKindLimit))
        stats.recent = Array(recent.sorted { $0.modified > $1.modified }.prefix(recentLimit))
        stats.scannedAt = now
        return Result(stats: stats, byKind: byKind, folders: folders, localFileCount: localFiles, localBytes: localBytes)
    }
}

// MARK: - 打包 ZIP

/// 一次正在跑的打包：取消 / App 退出时要能停掉压缩子进程、删掉临时文件（不在「下载」里留下隐藏的半个 ZIP）。
final class WorkspaceZipJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cleanup: (() -> Void)?
    private var stopped = false

    private static let registryLock = NSLock()
    private static var running: [ObjectIdentifier: WorkspaceZipJob] = [:]

    init() {}

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// cleanup：删临时文件（退出 App 时打包线程可能来不及删）。
    func attach(_ process: Process, cleanup: @escaping () -> Void) {
        lock.lock()
        self.process = process
        self.cleanup = cleanup
        lock.unlock()
        Self.registryLock.lock()
        Self.running[ObjectIdentifier(self)] = self
        Self.registryLock.unlock()
    }

    func detach() {
        lock.lock()
        process = nil
        cleanup = nil
        lock.unlock()
        Self.registryLock.lock()
        Self.running[ObjectIdentifier(self)] = nil
        Self.registryLock.unlock()
    }

    /// 停下：发 SIGTERM（打包线程看到后按时限停子进程、删临时文件）。
    func stop() {
        lock.lock()
        stopped = true
        let p = process
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
    }

    /// App 退出时用：SIGTERM → 最多等 2 秒 → SIGKILL → 最多等 1 秒，再删临时文件。不会无限等。
    func stopAndCleanUp() {
        lock.lock()
        stopped = true
        let p = process
        let clean = cleanup
        lock.unlock()
        if let p { WorkspaceProcessStop.stop(p, waitExit: WorkspaceProcessStop.pollingWait(p)) }
        clean?()
    }

    /// App 退出：并行停掉所有正在跑的打包，总共最多等 cap 秒（卡在没响应的网络盘上也不会拖住退出）。
    /// 返回是不是都在时限内停完了。
    @discardableResult
    static func stopAllForQuit(cap: TimeInterval = WorkspaceProcessStop.quitCap) -> Bool {
        registryLock.lock()
        let jobs = Array(running.values)
        registryLock.unlock()
        guard !jobs.isEmpty else { return true }
        let group = DispatchGroup()
        for job in jobs {
            DispatchQueue.global(qos: .userInitiated).async(group: group) { job.stopAndCleanUp() }
        }
        return group.wait(timeout: .now() + cap) == .success
    }
}

/// 把几个来源打成一个 ZIP（系统自带的 /usr/bin/bsdtar，文件名按 UTF-8 写并打上 UTF-8 标记，Windows 上中文名不乱码）：
/// 每个来源一个顶层文件夹；只打本机上有的文件，只在云端的跳过（不触发下载）；不覆盖已有的 ZIP。
/// 临时文件写在系统给的「替换用临时目录」（和目标同一块盘），不放在「下载」里。
enum WorkspaceZip {
    struct Outcome: Equatable {
        var url: URL?
        /// 打进去的文件个数（文件包算一个）。
        var files = 0
        var skippedCloud = 0
        /// 读不了的文件（打包时被删 / 改名、没有读权限）：已跳过，ZIP 照样留着。ZIP 里的路径。
        var unreadable: [String] = []
        /// 没能打包的来源（断开了、没有权限）：ZIP 里的顶层文件夹名。
        var unavailableSources: [String] = []
        var cancelled = false
        var failed = false
        /// 磁盘剩余空间不够了，中途停下（没有留下半个 ZIP）。
        var outOfSpace = false
        /// 打包期间来源里的文件变了（被改、被删、换成了符号链接、权限变了）：整包作废，没有留下 ZIP。
        var sourceChanged = false
        /// 失败时压缩程序的错误输出（排查用，不给用户看）。
        var errorOutput: String?
    }

    /// 打包前：压缩前的大小 + 这么多余量，大于剩余空间就不开始。
    static let reserveBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// 打包过程中：目标磁盘剩余空间少于这个就停下。
    static let minimumFreeBytes: Int64 = 1024 * 1024 * 1024

    /// 剩余空间够不够（读不到剩余空间时不拦）。
    static func hasRoom(needed: Int64, available: Int64?) -> Bool {
        guard let available else { return true }
        return max(needed, 0) + reserveBytes <= available
    }

    /// 某个文件夹所在磁盘的剩余空间（「重要用途」口径：系统可以腾出来的也算）。
    static func availableCapacity(_ folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// 列出一个来源的结果。
    enum Listing: Equatable {
        /// files：要打包的相对路径（文件包里的文件逐个列出）；items：文件个数（文件包算一个）。
        case listed(files: [String], items: Int, skippedCloud: Int, unreadable: [String])
        case cancelled
        /// 来源打不开（断开了、被删了、没有权限）。
        case unavailable
    }

    private static let listKeys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ]

    /// 列出一个来源里要打包的文件。规则和扫描一样：隐藏文件跳过、符号链接跳过、只在云端的跳过（不下载）、
    /// 文件包（.fcpbundle、.rtfd、.app……）整个打进去但只算一个；名字里带换行的跳过；没有读权限的记下来跳过。
    /// 按相对路径列（enumerator(atPath:)）：不依赖系统返回的绝对路径前缀，/var 和 /private/var 这类写法不影响。
    static func localFiles(root: URL, isCancelled: () -> Bool = { false }) -> Listing {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
              WorkspaceScanner.readProblem(root.path) == nil,
              let enumerator = fm.enumerator(atPath: root.path) else { return .unavailable }
        var files: [String] = []
        var items = 0
        var skipped = 0
        var unreadable: [String] = []
        var seen = 0
        while let rel = enumerator.nextObject() as? String {
            seen += 1
            if seen % 400 == 0, isCancelled() { return .cancelled }
            let isDirType = (enumerator.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory
            let last = (rel as NSString).lastPathComponent
            if last.hasPrefix(".") || rel.contains("\n") || rel.contains("\r") {
                if isDirType { enumerator.skipDescendants() }
                continue
            }
            let url = root.appendingPathComponent(rel)
            guard let v = try? url.resourceValues(forKeys: Set(listKeys)) else { continue }
            if v.isSymbolicLink == true { continue }
            if v.isHidden == true {
                if isDirType { enumerator.skipDescendants() }
                continue
            }
            if WorkspaceScanner.isCloudOnly(v, path: url.path) {
                skipped += 1
                if isDirType { enumerator.skipDescendants() }
                continue
            }
            if v.isDirectory == true {
                guard v.isPackage == true else {
                    // 没有读权限的子文件夹：不往下走（打包时也读不了）。
                    if access(url.path, R_OK | X_OK) != 0 {
                        enumerator.skipDescendants()
                        unreadable.append(rel)
                    }
                    continue
                }
                enumerator.skipDescendants()
                guard let inner = packageFiles(url, rel: rel, isCancelled: isCancelled) else { return .cancelled }
                if inner.cloud > 0 {
                    // 包里有文件只在云端：整个包跳过（打半个包没意义，也不下载）。
                    skipped += 1
                    continue
                }
                files += inner.files
                unreadable += inner.unreadable
                items += 1
                continue
            }
            if access(url.path, R_OK) != 0 {
                unreadable.append(rel)
                continue
            }
            files.append(rel)
            items += 1
        }
        if isCancelled() { return .cancelled }
        return .listed(files: files, items: items, skippedCloud: skipped, unreadable: unreadable)
    }

    /// 文件包里的所有文件（包括包里的隐藏文件和符号链接，原样打包；符号链接不跟进去）。
    private static func packageFiles(_ package: URL, rel: String, isCancelled: () -> Bool)
        -> (files: [String], cloud: Int, unreadable: [String])? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let enumerator = FileManager.default.enumerator(atPath: package.path) else { return ([], 0, []) }
        var files: [String] = []
        var cloud = 0
        var unreadable: [String] = []
        var seen = 0
        while let inner = enumerator.nextObject() as? String {
            seen += 1
            if seen % 400 == 0, isCancelled() { return nil }
            guard !inner.contains("\n"), !inner.contains("\r") else { continue }
            let url = package.appendingPathComponent(inner)
            guard let v = try? url.resourceValues(forKeys: keys) else { continue }
            if v.isDirectory == true && v.isSymbolicLink != true { continue }
            if v.isSymbolicLink != true && WorkspaceScanner.isCloudOnly(v, path: url.path) {
                cloud += 1
                continue
            }
            let path = rel + "/" + inner
            if v.isSymbolicLink != true && access(url.path, R_OK) != 0 {
                unreadable.append(path)
                continue
            }
            files.append(path)
        }
        return (files, cloud, unreadable)
    }

    /// bsdtar 的错误输出里，哪些是「某个文件读不了」（ZIP 照样有用）。
    /// 返回读不了的文件（ZIP 里的路径），onlyFileErrors：除此之外没有别的错误。
    static func unreadableFiles(stderr: String, listed: Set<String>) -> (files: [String], onlyFileErrors: Bool) {
        var files: [String] = []
        var onlyFileErrors = true
        for raw in stderr.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard line.hasPrefix("bsdtar: ") else {
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { onlyFileErrors = false }
                continue
            }
            let rest = String(line.dropFirst("bsdtar: ".count))
            if rest.hasPrefix("Error exit delayed from previous errors") { continue }
            // 「bsdtar: 路径: 原因」：从左往右找第一个「: 」前面正好是列表里的路径的位置（路径里也可能有「: 」）。
            var matched: String?
            var searchStart = rest.startIndex
            while let range = rest.range(of: ": ", range: searchStart..<rest.endIndex) {
                let candidate = String(rest[rest.startIndex..<range.lowerBound])
                if listed.contains(candidate) {
                    matched = candidate
                    break
                }
                searchStart = range.upperBound
            }
            if let matched {
                if !files.contains(matched) { files.append(matched) }
            } else {
                onlyFileErrors = false
            }
        }
        return (files, onlyFileErrors)
    }

    /// 最小的 ZIP（只有结尾记录）是 22 字节：比这还小说明压缩程序没写出东西。
    static let minimumZipBytes: Int64 = 22

    /// 来源的真实路径（解开符号链接、/var → /private/var）；读不到返回 nil。
    static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 打包。sources：(ZIP 里的顶层文件夹名, 来源文件夹)。target：想要的位置（被占了自动换编号，不覆盖）。
    /// job：取消 / App 退出时用来停下子进程；freeSpace：读目标磁盘剩余空间；temps：临时文件放哪、怎么登记；
    /// tool：压缩程序（测试可以换成会出错 / 不肯退出的假程序）。
    static func make(sources: [(name: String, root: URL)], target: URL,
                     isCancelled: @escaping () -> Bool = { false },
                     job: WorkspaceZipJob? = nil,
                     freeSpace: @escaping (URL) -> Int64? = WorkspaceZip.availableCapacity,
                     temps: WorkspaceZipTemps = .shared,
                     tool: URL = URL(fileURLWithPath: "/usr/bin/bsdtar")) -> Outcome {
        let fm = FileManager.default
        var outcome = Outcome()
        let stopped = { isCancelled() || job?.isStopped == true }
        let staging = fm.temporaryDirectory.appendingPathComponent("ShiduoWorkspaceZip-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            outcome.failed = true
            return outcome
        }
        let names = WorkspaceLogic.uniqueFolderNames(sources.map(\.name))
        var lines: [String] = []
        var items = 0
        /// 每个来源：真实路径 + 打包前的快照 + 替身符号链接。
        var snapshots: [(root: String, link: URL, snapshot: WorkspaceZipSnapshot)] = []
        for (index, source) in sources.enumerated() {
            // 按真实路径列文件、做替身：来源路径里有符号链接、或者打包期间被换成别的，都以这里解析出的为准。
            guard let realRoot = realPath(source.root) else {
                outcome.unavailableSources.append(names[index])
                continue
            }
            let listing = localFiles(root: URL(fileURLWithPath: realRoot, isDirectory: true), isCancelled: stopped)
            switch listing {
            case .cancelled:
                outcome.cancelled = true
                return outcome
            case .unavailable:
                // 断开了 / 没有权限：这个来源不打，别的照样打（和「取消」分开）。
                outcome.unavailableSources.append(names[index])
                continue
            case .listed(let files, let count, let skippedCloud, let unreadable):
                outcome.skippedCloud += skippedCloud
                outcome.unreadable += unreadable.map { names[index] + "/" + $0 }
                guard !files.isEmpty else { continue }
                // 临时目录里放一个指向来源真实路径的替身（符号链接），bsdtar 顺着它读，原文件不动、不拷贝。
                let link = staging.appendingPathComponent(names[index])
                do {
                    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: realRoot)
                } catch {
                    outcome.failed = true
                    return outcome
                }
                lines.append(contentsOf: files.map { names[index] + "/" + $0 })
                items += count
                snapshots.append((realRoot, link, WorkspaceZipSnapshot.take(root: realRoot, relativePaths: files)))
            }
        }
        if stopped() {
            outcome.cancelled = true
            return outcome
        }
        guard !lines.isEmpty else { return outcome }
        // 列完到拍快照之间就有文件不见了：也算来源变了。
        if snapshots.contains(where: { !$0.snapshot.missing.isEmpty }) {
            outcome.failed = true
            outcome.sourceChanged = true
            return outcome
        }
        // 文件列表用 \0 分隔（名字里什么字符都不会被误解）；放在 staging 里，结束时一起删。
        let listURL = staging.appendingPathComponent(".list")
        let errorURL = staging.appendingPathComponent(".errors")
        do {
            try Data((lines.joined(separator: "\u{0}") + "\u{0}").utf8).write(to: listURL)
            try Data().write(to: errorURL)
        } catch {
            outcome.failed = true
            return outcome
        }
        // 临时 ZIP：拾掇自己的临时目录里、打了扩展属性、记进清单（崩溃后下次启动能认出来删掉）。
        let folder = target.deletingLastPathComponent()
        guard let temp = try? temps.create(for: folder) else {
            outcome.failed = true
            outcome.errorOutput = "could not create temp file"
            return outcome
        }
        let partial = URL(fileURLWithPath: temp.path)
        var finished = false
        defer { if !finished { temps.discard(temp) } }
        guard let errorHandle = try? FileHandle(forWritingTo: errorURL) else {
            outcome.failed = true
            return outcome
        }
        defer { try? errorHandle.close() }
        let process = Process()
        process.executableURL = tool
        process.currentDirectoryURL = staging
        // --format zip + zip:hdrcharset=UTF-8：文件名按 UTF-8 写，并设置 UTF-8 标记（通用位 11）；
        // -n：不递归（列表里都是文件）；--null -T：从列表读名字（不当通配符）；--no-mac-metadata：不写 ._ 文件。
        process.arguments = ["-c", "--format", "zip", "--options", "zip:hdrcharset=UTF-8", "-n", "--no-mac-metadata",
                             "--null", "-T", listURL.path, "-f", partial.path]
        var environment = ProcessInfo.processInfo.environment
        // App 从访达启动时没有 LANG：不设的话 bsdtar 按 C 语言环境转换中文名会失败。
        environment["LC_ALL"] = "en_US.UTF-8"
        environment["LANG"] = "en_US.UTF-8"
        environment["COPYFILE_DISABLE"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorHandle
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            outcome.failed = true
            outcome.errorOutput = "could not launch \(tool.path)"
            return outcome
        }
        job?.attach(process) { temps.discard(temp) }
        defer { job?.detach() }
        let waitExit: (TimeInterval) -> Bool = { done.wait(timeout: .now() + $0) == .success }
        var lastSpaceCheck = Date.distantPast
        // 等子进程结束（专用线程上等，不占 Swift 并发的协作线程池）；期间看取消和剩余空间。
        // 要停时按时限停（SIGTERM → 2 秒 → SIGKILL → 1 秒），不会卡在一个不肯退出的子进程上。
        while done.wait(timeout: .now() + 0.2) == .timedOut {
            if stopped() {
                WorkspaceProcessStop.stop(process, waitExit: waitExit)
                outcome.cancelled = true
                return outcome
            }
            if Date().timeIntervalSince(lastSpaceCheck) > 2 {
                lastSpaceCheck = Date()
                if let free = freeSpace(partial.deletingLastPathComponent()), free < minimumFreeBytes {
                    WorkspaceProcessStop.stop(process, waitExit: waitExit)
                    outcome.outOfSpace = true
                    return outcome
                }
            }
        }
        if stopped() {
            outcome.cancelled = true
            return outcome
        }
        // 打包期间来源变了（文件被改 / 删、文件夹被换成符号链接、权限变了、盘被换了）：整包作废。
        let changed = snapshots.flatMap { $0.snapshot.changedPaths() }
        let relinked = snapshots.contains { (try? fm.destinationOfSymbolicLink(atPath: $0.link.path)) != $0.root }
        if !changed.isEmpty || relinked {
            outcome.failed = true
            outcome.sourceChanged = true
            outcome.errorOutput = "source changed: " + changed.prefix(5).joined(separator: ", ")
            return outcome
        }
        let size = WorkspaceFileStamp.read(partial.path)?.size ?? 0
        if process.terminationReason == .uncaughtSignal || size < minimumZipBytes {
            outcome.failed = true
            outcome.errorOutput = "exit \(process.terminationStatus) (\(process.terminationReason == .uncaughtSignal ? "signal" : "exit")), \(size) bytes: "
                + ((try? String(contentsOf: errorURL, encoding: .utf8)) ?? "")
            return outcome
        }
        if process.terminationStatus != 0 {
            // 个别文件读不了（比如访问控制列表拒绝，access() 没看出来）：bsdtar 跳过它们、最后返回 1。只要别的错误没有，ZIP 照样留着。
            let stderr = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
            let parsed = unreadableFiles(stderr: stderr, listed: Set(lines))
            guard parsed.onlyFileErrors, !parsed.files.isEmpty else {
                outcome.failed = true
                outcome.errorOutput = "exit \(process.terminationStatus): " + stderr
                return outcome
            }
            outcome.unreadable += parsed.files
            items = max(items - parsed.files.count, 0)
        }
        // 改名成最终 ZIP：目标被占了（别的打包、别的程序同时建了同名文件）就换下一个编号，绝不覆盖。
        let final: URL
        do {
            final = try WorkspaceZipMove.moveWithoutReplacing(partial, to: target)
        } catch {
            outcome.failed = true
            outcome.errorOutput = "move failed: \(error)"
            return outcome
        }
        finished = true
        temps.finish(temp, final: final)
        outcome.url = final
        outcome.files = items
        return outcome
    }
}
