import Foundation

// 拾掇 Pro「AI 智能整理」：设置、扫描安全规则、只读扫描监视文件夹的第一层。
// 单元测试也编译这个文件，只依赖 Foundation（+ FileItem.swift 里读扩展属性的 ExtendedAttributes）。
//
// 安全规则（见 notes/ai-organize-assessment §3.4，每条都有单元测试）：
// - 只读：扫描、提取、分类从不移动 / 改名 / 删除 / 写入用户的文件（第 A 批也没有「移动」功能）。
// - 只看监视文件夹第一层的普通文件；文件夹、包（.app 等）、符号链接、隐藏文件一律跳过。
// - 受保护的地方整个跳过：系统目录、~/Library、App 包里面、代码项目（.git / package.json / *.xcodeproj /
//   Cargo.toml / go.mod）、用户排除的、所有主题的目标文件夹、私密文件夹。
// - iCloud / 云盘占位文件只看文件名和元数据，不读内容（不会触发下载）。
// - 外接硬盘断开：标「离线」，不删记录；没权限：记一行、跳过，不中断整批。

// MARK: - 放行规则（Pro）

/// 「AI 智能整理」整个是 Pro 功能。放行规则只写在这里（界面层的 AIOrganizeAccess 也用它）。
enum AIOrganizeGate {
    static let requiresPro = true

    /// 能不能扫描 / 出建议：要开着开关，并且是 Pro（含试用）。
    static func canScan(isPro: Bool, enabled: Bool) -> Bool {
        enabled && canUse(isPro: isPro)
    }

    /// 能不能用（确认、改主题、编辑主题……）。
    static func canUse(isPro: Bool) -> Bool {
        !requiresPro || isPro
    }
}

// MARK: - 设置

/// AI 整理的设置：开关、监视的文件夹、排除的地方、私密文件夹。存在 UserDefaults（JSON，宽松解码）。
struct AIOrganizeSettings: Codable, Equatable {
    static let defaultsKey = "aiOrganize.settings"

    /// 默认关：第一次进页面点「开启」才开始读文件（要读文件内容，先让用户知道）。
    var enabled: Bool
    var watchedFolders: [String]
    var exclusions: [String]
    var privateFolders: [String]

    init(enabled: Bool = false, watchedFolders: [String], exclusions: [String] = [], privateFolders: [String] = []) {
        self.enabled = enabled
        self.watchedFolders = watchedFolders
        self.exclusions = exclusions
        self.privateFolders = privateFolders
    }

    /// 默认监视「下载」和「桌面」；「文稿」默认不监视（用户可以自己加）。
    static func defaults(home: String) -> AIOrganizeSettings {
        let h = AIScanSafety.trimmed(home)
        return AIOrganizeSettings(watchedFolders: [h + "/Downloads", h + "/Desktop"])
    }

    private enum CodingKeys: String, CodingKey { case enabled, watchedFolders, exclusions, privateFolders }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        watchedFolders = AIOrganizeSettings.paths(AITopicLossy.strings(c, .watchedFolders))
        exclusions = AIOrganizeSettings.paths(AITopicLossy.strings(c, .exclusions))
        privateFolders = AIOrganizeSettings.paths(AITopicLossy.strings(c, .privateFolders))
    }

    /// 只留绝对路径，去掉末尾的斜杠，去重。
    static func paths(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.map(AIScanSafety.trimmed).filter { $0.hasPrefix("/") && $0 != "/" && seen.insert($0).inserted }
    }

    /// 从 UserDefaults 的数据读；没有 / 读不出来时用默认值（只是设置，读坏了不会丢用户的文件或主题）。
    static func decode(_ data: Data?, home: String) -> AIOrganizeSettings {
        guard let data, let settings = try? JSONDecoder().decode(AIOrganizeSettings.self, from: data) else {
            return defaults(home: home)
        }
        return settings
    }

    func encoded() -> Data {
        (try? JSONEncoder().encode(self)) ?? Data()
    }
}

// MARK: - 安全规则

/// 为什么跳过（扫描结果里按原因计数，界面上显示）。
enum AIScanSkip: String, CaseIterable, Hashable {
    case directory
    case package
    case symlink
    case hidden
    case notRegular
    case inProgress
    case systemPath
    case projectFolder
    case excluded
    case targetFolder
    case privateFolder
    case unreadable
}

/// 扫描时要避开的地方。
struct AIScanRules: Equatable {
    var home: String
    var exclusions: [String] = []
    /// 所有主题的目标文件夹（防循环：以后「整理到目标位置」放进去的文件不再被建议）。
    var targetFolders: [String] = []
    var privateFolders: [String] = []
    /// 系统目录（整个跳过）。测试里可以换掉（临时目录在 /var 下面）。
    var systemRoots: [String] = AIScanSafety.defaultSystemRoots
}

enum AIScanSafety {
    static let defaultSystemRoots = ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private", "/etc", "/var",
                                     "/opt", "/cores", "/dev", "/Network", "/tmp"]

    /// 代码项目的标记：文件夹里有这些就当项目，整个跳过（连同子文件夹）。
    static let projectMarkers: Set<String> = [".git", "package.json", "Cargo.toml", "go.mod"]
    static let projectMarkerSuffixes = [".xcodeproj", ".xcworkspace"]
    /// 名字是这些的文件夹算私密（不读内容、不进索引），用户也可以在设置里加。
    static let privateFolderNames: Set<String> = ["_private", "私密"]
    /// 正在下载 / 没下完的文件。
    static let inProgressExtensions: Set<String> = ["crdownload", "part", "partial", "download", "opdownload", "tmp", "icloud"]

    static func trimmed(_ path: String) -> String {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// 系统目录、~/Library、App 包里面：一律不碰。
    static func isSystemPath(_ path: String, home: String, roots: [String] = AIScanSafety.defaultSystemRoots) -> Bool {
        var p = trimmed(path)
        let dataVolume = "/System/Volumes/Data"
        if p.hasPrefix(dataVolume + "/") { p = String(p.dropFirst(dataVolume.count)) }
        if p == "/" || p.isEmpty { return true }
        if roots.contains(where: { PathLogic.isSameOrInside(p, $0) }) { return true }
        // App 包（或别的 .app）里面。
        for component in p.split(separator: "/") where component.lowercased().hasSuffix(".app") { return true }
        let h = trimmed(home)
        if h.count > 1 {
            // iCloud 云盘（~/Library/Mobile Documents）和第三方云盘（~/Library/CloudStorage）里是用户自己的文件，可以监视。
            let userCloud = [h + "/Library/Mobile Documents", h + "/Library/CloudStorage"]
            if userCloud.contains(where: { p != $0 && PathLogic.isSameOrInside(p, $0) }) { return false }
            if PathLogic.isSameOrInside(p, h + "/Library") || PathLogic.isSameOrInside(p, h + "/Applications") { return true }
        }
        return false
    }

    static func isInsideAny(_ path: String, _ roots: [String]) -> Bool {
        let p = trimmed(path)
        return roots.contains { !$0.isEmpty && PathLogic.isSameOrInside(p, trimmed($0)) }
    }

    /// 路径上有一层叫 _private / 私密，或者在用户设的私密文件夹里。
    static func isPrivate(_ path: String, rules: AIScanRules) -> Bool {
        if isInsideAny(path, rules.privateFolders) { return true }
        return trimmed(path).split(separator: "/").contains { privateFolderNames.contains(String($0)) }
    }

    /// 文件夹里的名字有没有项目标记。
    static func hasProjectMarker(_ names: [String]) -> String? {
        for name in names {
            if projectMarkers.contains(name) { return name }
            if projectMarkerSuffixes.contains(where: { name.hasSuffix($0) }) { return name }
        }
        return nil
    }

    /// folder 本身或它的上级（个人文件夹里只查到个人文件夹下面一层为止，不查个人文件夹本身：
    /// 有人把整个个人文件夹放进 git 管配置文件）是不是代码项目。返回 (项目文件夹, 标记) 或 nil。
    static func projectRoot(of folder: String, home: String,
                            list: (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) }) -> (String, String)? {
        let h = trimmed(home)
        var current = trimmed(folder)
        while current.count > 1 {
            if current == h { break }
            if let names = list(current), let marker = hasProjectMarker(names) { return (current, marker) }
            guard let slash = current.lastIndex(of: "/") else { break }
            let parent = slash == current.startIndex ? "/" : String(current[..<slash])
            // 个人文件夹外面：只查到卷根（/Volumes/名字 或 /）下面为止。
            if parent == "/" || parent == "/Volumes" { break }
            current = parent
        }
        return nil
    }

    /// 整个文件夹（监视的文件夹）要不要跳过。
    static func folderBlock(_ folder: String, rules: AIScanRules,
                            list: (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) }) -> AIScanSkip? {
        if isSystemPath(folder, home: rules.home, roots: rules.systemRoots) { return .systemPath }
        if isPrivate(folder, rules: rules) { return .privateFolder }
        if isInsideAny(folder, rules.exclusions) { return .excluded }
        if isInsideAny(folder, rules.targetFolders) { return .targetFolder }
        if projectRoot(of: folder, home: rules.home, list: list) != nil { return .projectFolder }
        return nil
    }

    /// 第一层里的一个条目要不要跳过（按 lstat 的结果判断，不跟符号链接）。
    static func entrySkip(name: String, path: String, kind: AIEntryKind, isHiddenFlag: Bool, rules: AIScanRules) -> AIScanSkip? {
        switch kind {
        case .symlink: return .symlink
        case .directory: return .directory
        case .package: return .package
        case .other: return .notRegular
        case .regular: break
        }
        if name.hasPrefix(".") || isHiddenFlag { return .hidden }
        let ext = (name as NSString).pathExtension.lowercased()
        if inProgressExtensions.contains(ext) { return .inProgress }
        if isSystemPath(path, home: rules.home, roots: rules.systemRoots) { return .systemPath }
        if isPrivate(path, rules: rules) { return .privateFolder }
        if isInsideAny(path, rules.exclusions) { return .excluded }
        if isInsideAny(path, rules.targetFolders) { return .targetFolder }
        return nil
    }

    /// 文件夹在一个没挂上的外接硬盘上（/Volumes/名字 不在了）。
    static func isOnOfflineVolume(_ folder: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        let p = trimmed(folder)
        guard p.hasPrefix("/Volumes/") else { return false }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return false }
        return !exists("/\(parts[0])/\(parts[1])")
    }
}

/// lstat 看到的条目类型。
enum AIEntryKind: Equatable {
    case regular
    case directory
    /// 系统当成一个文件的文件夹（.app、.photoslibrary、.logicx、.rtfd……）。
    case package
    case symlink
    case other
}

// MARK: - 指纹

enum AIFingerprint {
    /// 指纹 = 卷 UUID + inode + 大小 + 修改时间（纳秒）。四个都没变就当同一个文件的同一个版本，不重新分类。
    static func make(volume: String, inode: UInt64, size: Int64, modifiedNanos: Int64) -> String {
        "\(volume)|\(inode)|\(size)|\(modifiedNanos)"
    }

    /// 身份 = 卷 UUID + inode（文件改了内容、改了名还是它）：「以后不再建议」按身份认。
    static func identity(volume: String, inode: UInt64) -> String {
        "\(volume)|\(inode)"
    }

    static func identity(ofFingerprint fingerprint: String) -> String {
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return fingerprint }
        return parts[0] + "|" + parts[1]
    }
}

// MARK: - 只读扫描

/// 扫到的一个候选文件（只读出来的元数据）。
struct AIScanCandidate: Equatable {
    var path: String
    var name: String
    var ext: String
    var folder: String
    var size: Int64
    var modified: Date
    var fingerprint: String
    var identity: String
    /// 只在 iCloud / 云盘云端：不读内容。
    var isCloudPlaceholder: Bool
}

enum AIFolderStatus: Equatable {
    case ok
    /// 外接硬盘没连上。
    case offline
    case missing
    case permissionDenied
    case blocked(AIScanSkip)
}

struct AIFolderScan: Equatable {
    var folder: String
    var status: AIFolderStatus
    var candidates: [AIScanCandidate] = []
    var skipped: [AIScanSkip: Int] = [:]
    /// 跳过 / 读不了的提示（一行一个，界面上可以展开看）。
    var notes: [String] = []
    var cancelled = false
}

enum AIFolderScanner {
    /// stat 的 st_flags 里的 SF_DATALESS：内容在云端的占位（iCloud 云盘和各家 File Provider 云盘都用它）。
    static let datalessFlag: UInt32 = 0x4000_0000

    static func isDataless(flags: UInt32) -> Bool { flags & datalessFlag != 0 }

    /// st_mode 里的文件类型（S_IFMT 那几位）。
    static let typeMask = 0o170000
    static let typeDirectory = 0o040000
    static let typeRegular = 0o100000
    static let typeSymlink = 0o120000

    static func fileType(_ mode: mode_t) -> Int { Int(mode) & typeMask }

    /// lstat 一下：现在还是不是云端占位（读内容前再查一次，不会触发下载）。
    static func isDataless(path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return isDataless(flags: info.st_flags)
    }

    /// 每个文件夹最多看这么多个条目（下载文件夹几万个文件时也不会卡太久）。
    static let maxEntries = 5_000

    /// 只读扫描一个监视文件夹的第一层。不跟符号链接、不进子文件夹、不读文件内容。
    static func scan(folder rawFolder: String, rules: AIScanRules, isCancelled: () -> Bool = { false }) -> AIFolderScan {
        let folder = AIScanSafety.trimmed(rawFolder)
        if AIScanSafety.isOnOfflineVolume(folder) { return AIFolderScan(folder: folder, status: .offline) }
        if let block = AIScanSafety.folderBlock(folder, rules: rules) {
            return AIFolderScan(folder: folder, status: .blocked(block))
        }
        var info = stat()
        guard lstat(folder, &info) == 0 else {
            let code = errno
            if code == EPERM || code == EACCES {
                return AIFolderScan(folder: folder, status: .permissionDenied,
                                    notes: [String(localized: "没有权限读取「\(folder)」，已跳过")])
            }
            return AIFolderScan(folder: folder, status: .missing)
        }
        // 监视的文件夹本身是符号链接：不跟过去。
        if fileType(info.st_mode) == typeSymlink { return AIFolderScan(folder: folder, status: .blocked(.symlink)) }
        guard fileType(info.st_mode) == typeDirectory else { return AIFolderScan(folder: folder, status: .missing) }
        guard let dir = opendir(folder) else {
            let code = errno
            if code == EPERM || code == EACCES {
                return AIFolderScan(folder: folder, status: .permissionDenied,
                                    notes: [String(localized: "没有权限读取「\(folder)」，已跳过")])
            }
            return AIFolderScan(folder: folder, status: .missing)
        }
        closedir(dir)
        let listed = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let names = Array(listed.sorted().prefix(maxEntries))

        let folderURL = URL(fileURLWithPath: folder, isDirectory: true)
        let volume = (try? folderURL.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
            ?? "dev\(info.st_dev)"
        var result = AIFolderScan(folder: folder, status: .ok)
        for name in names {
            if isCancelled() {
                result.cancelled = true
                break
            }
            let path = folder + "/" + name
            var st = stat()
            guard lstat(path, &st) == 0 else {
                result.skipped[.unreadable, default: 0] += 1
                result.notes.append(String(localized: "读不了「\(name)」，已跳过"))
                continue
            }
            let url = URL(fileURLWithPath: path)
            // 只取不会触发下载的属性。
            let values = try? url.resourceValues(forKeys: [.isPackageKey, .isHiddenKey, .isUbiquitousItemKey,
                                                           .ubiquitousItemDownloadingStatusKey])
            let kind: AIEntryKind
            switch fileType(st.st_mode) {
            case typeSymlink: kind = .symlink
            case typeDirectory: kind = values?.isPackage == true ? .package : .directory
            case typeRegular: kind = .regular
            default: kind = .other
            }
            if let skip = AIScanSafety.entrySkip(name: name, path: path, kind: kind, isHiddenFlag: values?.isHidden == true, rules: rules) {
                result.skipped[skip, default: 0] += 1
                continue
            }
            let seconds: Int64 = Int64(st.st_mtimespec.tv_sec)
            let nanoPart: Int64 = Int64(st.st_mtimespec.tv_nsec)
            let nanos: Int64 = seconds * 1_000_000_000 + nanoPart
            var cloud: Bool = isDataless(flags: st.st_flags)
            if !cloud, let v = values, v.isUbiquitousItem == true, let status = v.ubiquitousItemDownloadingStatus {
                cloud = status != .current
            }
            let inode = UInt64(st.st_ino)
            result.candidates.append(AIScanCandidate(
                path: path, name: name, ext: (name as NSString).pathExtension.lowercased(), folder: folder,
                size: Int64(st.st_size),
                modified: Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanoPart) / 1e9),
                fingerprint: AIFingerprint.make(volume: volume, inode: inode, size: Int64(st.st_size), modifiedNanos: nanos),
                identity: AIFingerprint.identity(volume: volume, inode: inode),
                isCloudPlaceholder: cloud))
        }
        return result
    }
}
