import Darwin
import Foundation

// 工作区打包的安全措施（单元测试也编译这个文件，只依赖 Foundation / Darwin）：
// 1. 临时文件只放在拾掇自己的目录里，每个都打扩展属性、记进清单；启动时只删「能证明是自己的、主人已经退出」的那几个。
// 2. 停压缩子进程有时限：SIGTERM → 等 2 秒 → SIGKILL → 再等 1 秒；退出 App 时所有打包并行停，总共最多等 4 秒。
// 3. 临时文件改名成最终 ZIP：renamex_np(RENAME_EXCL)，目标已经有了就换下一个编号；不支持时退回 link + unlink，再退回 moveItem。绝不覆盖。
// 4. 打包前给每个要打的文件和它经过的每一层文件夹拍一张「快照」（lstat，不跟符号链接），打完再拍一张；有任何变化整包作废。

// MARK: - 停子进程（有时限）

enum WorkspaceProcessStop {
    static let termWait: TimeInterval = 2
    static let killWait: TimeInterval = 1
    /// 退出 App 时停所有打包，总共最多等这么久。
    static let quitCap: TimeInterval = 4

    /// 停下一个子进程：SIGTERM，等 termWait；还没退出就 SIGKILL，再等 killWait。返回子进程是不是已经退出。
    /// waitExit(秒)：最多等这么久，等到退出返回 true。不会无限等（卡在没响应的 NAS 上的进程也一样）。
    @discardableResult
    static func stop(_ process: Process, termWait: TimeInterval = WorkspaceProcessStop.termWait, killWait: TimeInterval = WorkspaceProcessStop.killWait,
                     waitExit: (TimeInterval) -> Bool) -> Bool {
        guard process.isRunning else { return true }
        let pid = process.processIdentifier
        process.terminate()
        if waitExit(termWait) { return true }
        // 再确认一次还在跑才 SIGKILL（已经退出、被回收的 pid 可能被别的进程重用）。
        if process.isRunning, pid > 0 { kill(pid, SIGKILL) }
        return waitExit(killWait)
    }

    /// 轮询 isRunning 的等待（不占用别人在等的信号量）。
    static func pollingWait(_ process: Process) -> (TimeInterval) -> Bool {
        { seconds in
            let deadline = Date().addingTimeInterval(seconds)
            while process.isRunning && Date() < deadline { usleep(20_000) }
            return !process.isRunning
        }
    }
}

// MARK: - 文件状态快照（来源在打包期间有没有变）

/// 一个路径的 lstat 结果（不跟符号链接）。
struct WorkspaceFileStamp: Equatable {
    var device: Int64
    var inode: UInt64
    var mode: UInt16
    var size: Int64
    var modifiedSeconds: Int
    var modifiedNanoseconds: Int

    static let typeMask = 0o170000
    static let regularType = 0o100000
    static let directoryType = 0o040000
    static let symlinkType = 0o120000

    var fileType: Int { Int(mode) & Self.typeMask }

    static func read(_ path: String) -> WorkspaceFileStamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return WorkspaceFileStamp(device: Int64(info.st_dev), inode: UInt64(info.st_ino), mode: UInt16(info.st_mode),
                                  size: Int64(info.st_size), modifiedSeconds: Int(info.st_mtimespec.tv_sec),
                                  modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec))
    }

    /// 文件夹只比「是不是同一个文件夹」（设备、inode、类型）：文件夹里多了别的文件（比如访达写的 .DS_Store）不算变化。
    /// 文件和符号链接还比权限、大小、修改时间。
    func sameAs(_ other: WorkspaceFileStamp) -> Bool {
        guard device == other.device, inode == other.inode, fileType == other.fileType else { return false }
        if fileType == Self.directoryType { return true }
        return mode == other.mode && size == other.size
            && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

/// 一组路径的快照。
struct WorkspaceZipSnapshot {
    private(set) var stamps: [String: WorkspaceFileStamp] = [:]
    /// 拍快照时就读不到的路径。
    private(set) var missing: [String] = []

    /// root：来源的真实路径；relativePaths：要打包的相对路径。根目录、每一层文件夹、每个文件都记下来。
    static func take(root: String, relativePaths: [String]) -> WorkspaceZipSnapshot {
        var paths = Set<String>([root])
        for rel in relativePaths {
            var parts = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            paths.insert(root + "/" + parts.joined(separator: "/"))
            while parts.count > 1 {
                parts.removeLast()
                paths.insert(root + "/" + parts.joined(separator: "/"))
            }
        }
        var snapshot = WorkspaceZipSnapshot()
        for path in paths {
            if let stamp = WorkspaceFileStamp.read(path) {
                snapshot.stamps[path] = stamp
            } else {
                snapshot.missing.append(path)
            }
        }
        return snapshot
    }

    /// 和现在比，变了的路径（不见了、换了一个、类型变了、文件内容 / 权限变了）。
    func changedPaths() -> [String] {
        var changed = missing
        for (path, stamp) in stamps {
            guard let now = WorkspaceFileStamp.read(path), now.sameAs(stamp) else {
                changed.append(path)
                continue
            }
        }
        return changed.sorted()
    }
}

// MARK: - 不覆盖地改名

enum WorkspaceZipMove {
    /// renamex_np 的 RENAME_EXCL：目标已经存在就失败（EEXIST），不覆盖。
    static let renameExclusive: UInt32 = 0x0000_0004

    enum Mode: Equatable { case renameExclusive, linkUnlink, moveItem }

    /// 第 n 个候选名字：1 是原名，之后「名字 2.zip」「名字 3.zip」……
    static func candidate(_ target: URL, _ n: Int) -> URL {
        guard n > 1 else { return target }
        let name = target.lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        return target.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
    }

    /// 把 source 移到 target（被占了就换下一个编号），绝不覆盖已有的文件。返回最终位置。
    /// startMode：测试用，从某个退路开始。
    static func moveWithoutReplacing(_ source: URL, to target: URL, startMode: Mode = .renameExclusive, maxAttempts: Int = 10_000) throws -> URL {
        var mode = startMode
        var n = 1
        while n <= maxAttempts {
            let destination = candidate(target, n)
            switch mode {
            case .renameExclusive:
                if renamex_np(source.path, destination.path, renameExclusive) == 0 { return destination }
                let code = errno
                if code == EEXIST {
                    n += 1
                } else if code == ENOTSUP || code == EINVAL || code == ENOSYS {
                    // 文件系统不支持 RENAME_EXCL（部分 SMB / exFAT）：退回硬链接。
                    mode = .linkUnlink
                } else if code == EXDEV {
                    mode = .moveItem
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            case .linkUnlink:
                if link(source.path, destination.path) == 0 {
                    unlink(source.path)
                    return destination
                }
                let code = errno
                if code == EEXIST {
                    n += 1
                } else {
                    // 不支持硬链接（exFAT、FAT、部分 SMB）、跨盘：最后退回 moveItem。
                    mode = .moveItem
                }
            case .moveItem:
                if WorkspaceFileStamp.read(destination.path) != nil {
                    n += 1
                    continue
                }
                do {
                    // moveItem 遇到目标已存在会报错，不会覆盖。
                    try FileManager.default.moveItem(at: source, to: destination)
                    return destination
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    n += 1
                }
            }
        }
        throw POSIXError(.EEXIST)
    }
}

// MARK: - 拾掇自己的临时文件（扩展属性 + 清单）

/// 清单里的一项：一个正在写（或写到一半崩溃留下）的临时 ZIP。
struct WorkspaceZipTempEntry: Codable, Equatable {
    var id: UUID
    /// 临时文件的绝对路径。
    var path: String
    /// 它所在的拾掇临时目录。
    var directory: String
    /// 写它的进程。
    var pid: Int32
    /// 写它的那次启动（同一个进程号被重用时用来区分）。
    var session: UUID
    var created: Date
}

final class WorkspaceZipTemps: @unchecked Sendable {
    static let attributeName = "com.shiduo.zip-temp"
    /// 跨盘时（目标和缓存目录不在同一块盘上）在目标文件夹里建的隐藏目录。
    static let hiddenDirectoryName = ".shiduo-zip-temp"
    /// 每个拾掇临时目录里都有这个标记文件，内容固定。
    static let markerName = ".shiduo-zip-temp-marker"
    static let markerContent = "io.github.hanson-zz.shiduo workspace zip temp v1\n"
    static let bundleID = "io.github.hanson-zz.shiduo"
    /// 清单里超过这么久的项不再管（只从清单里去掉，文件不删）。
    static let entryLifetime: TimeInterval = 30 * 24 * 3600

    static let shared: WorkspaceZipTemps = {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return WorkspaceZipTemps(cacheDirectory: caches.appendingPathComponent(bundleID).appendingPathComponent("WorkspaceZip", isDirectory: true),
                                 ledgerURL: support.appendingPathComponent(bundleID).appendingPathComponent("WorkspaceZipLedger.json"))
    }()

    let cacheDirectory: URL
    let ledgerURL: URL
    let session: UUID
    let pid: Int32
    /// 进程还在不在（测试可以换掉）。
    var isProcessAlive: (Int32) -> Bool
    /// 两个文件夹在不在同一块盘上（测试可以换掉，模拟跨盘）。
    var sameVolume: (URL, URL) -> Bool

    private let lock = NSLock()

    init(cacheDirectory: URL, ledgerURL: URL, session: UUID = UUID(), pid: Int32 = getpid(),
         isProcessAlive: @escaping (Int32) -> Bool = WorkspaceZipTemps.processAlive,
         sameVolume: @escaping (URL, URL) -> Bool = WorkspaceZipTemps.onSameVolume) {
        self.cacheDirectory = cacheDirectory.standardizedFileURL
        self.ledgerURL = ledgerURL
        self.session = session
        self.pid = pid
        self.isProcessAlive = isProcessAlive
        self.sameVolume = sameVolume
    }

    static func processAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func onSameVolume(_ a: URL, _ b: URL) -> Bool {
        var x = stat(), y = stat()
        guard stat(a.path, &x) == 0, stat(b.path, &y) == 0 else { return false }
        return x.st_dev == y.st_dev
    }

    enum TempError: Error { case directory, create, attribute, ledger }

    // MARK: 建

    /// 给要放在 targetFolder 里的 ZIP 建一个临时文件：先记进清单，再建文件（O_EXCL，不跟符号链接），再打扩展属性。
    /// 崩在哪一步，下次启动都能认出来（清单里有、标记在、扩展属性对得上才删）。
    func create(for targetFolder: URL) throws -> WorkspaceZipTempEntry {
        let directory = chooseDirectory(for: targetFolder)
        let id = UUID()
        let file = directory.appendingPathComponent("\(id.uuidString).zip.part")
        let entry = WorkspaceZipTempEntry(id: id, path: file.path, directory: directory.path, pid: pid, session: session, created: Date())
        // 先登记（清单里有这个目录的项时，别的打包不会把这个隐藏目录删掉），再建目录 / 标记 / 文件。
        guard updateLedger({ $0.append(entry) }) else { throw TempError.ledger }
        func undo() {
            updateLedger { $0.removeAll { $0.id == id } }
            removeHiddenDirectoryIfEmpty(directory.path)
        }
        do {
            try prepare(directory)
        } catch {
            undo()
            throw error
        }
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            undo()
            throw TempError.create
        }
        close(fd)
        guard Self.setAttribute(id, path: file.path) else {
            unlink(file.path)
            undo()
            throw TempError.attribute
        }
        return entry
    }

    /// 和目标同一块盘：用缓存目录（最后改名是原子的）；不同盘：目标文件夹里的隐藏目录。
    func chooseDirectory(for targetFolder: URL) -> URL {
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        if isRealDirectory(cacheDirectory.path), sameVolume(cacheDirectory, targetFolder) { return cacheDirectory }
        return targetFolder.appendingPathComponent(Self.hiddenDirectoryName, isDirectory: true)
    }

    /// 建好目录和标记文件。已经存在的同名东西必须是真正的文件夹（不是符号链接）。
    private func prepare(_ directory: URL) throws {
        if WorkspaceFileStamp.read(directory.path) == nil {
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw TempError.directory }
        }
        guard isRealDirectory(directory.path) else { throw TempError.directory }
        try ensureMarker(in: directory)
    }

    private func isRealDirectory(_ path: String) -> Bool {
        WorkspaceFileStamp.read(path)?.fileType == WorkspaceFileStamp.directoryType
    }

    /// 标记文件：先写到一个随机名字，再 link 成标记名（原子：同时打两个包时不会一个写一半、另一个读到半截而失败）。
    private func ensureMarker(in directory: URL) throws {
        if Self.hasMarker(directory.path) { return }
        let marker = directory.appendingPathComponent(Self.markerName)
        let scratch = directory.appendingPathComponent(Self.markerName + "." + UUID().uuidString)
        let fd = open(scratch.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw TempError.directory }
        let bytes = Array(Self.markerContent.utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        defer { unlink(scratch.path) }
        guard written == bytes.count else { throw TempError.directory }
        if link(scratch.path, marker.path) == 0 { return }
        // 别的打包刚好先建好了：内容对就行；有同名的别的东西就不碰、不用这个目录。
        guard errno == EEXIST, Self.hasMarker(directory.path) else { throw TempError.directory }
    }

    static func hasMarker(_ directory: String) -> Bool {
        let path = directory + "/" + markerName
        guard WorkspaceFileStamp.read(path)?.fileType == WorkspaceFileStamp.regularType,
              let data = FileManager.default.contents(atPath: path) else { return false }
        return data == Data(markerContent.utf8)
    }

    // MARK: 扩展属性

    static func setAttribute(_ id: UUID, path: String) -> Bool {
        let value = Array(id.uuidString.utf8)
        return value.withUnsafeBytes { setxattr(path, attributeName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) } == 0
    }

    static func attribute(_ path: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: 128)
        let count = buffer.withUnsafeMutableBytes { getxattr(path, attributeName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        guard count > 0 else { return nil }
        return String(decoding: buffer[0..<count], as: UTF8.self)
    }

    static func removeAttribute(_ path: String) {
        removexattr(path, attributeName, XATTR_NOFOLLOW)
    }

    // MARK: 用完

    /// 临时文件已经改名成最终 ZIP：去掉 ZIP 上的扩展属性，从清单里去掉。
    func finish(_ entry: WorkspaceZipTempEntry, final: URL) {
        Self.removeAttribute(final.path)
        updateLedger { $0.removeAll { $0.id == entry.id } }
        removeHiddenDirectoryIfEmpty(entry.directory)
    }

    /// 不要了（取消、失败、退出）：删临时文件。删掉了（或本来就没有）才从清单里去掉；删不掉（盘没了）留给下次启动。
    func discard(_ entry: WorkspaceZipTempEntry) {
        if let stamp = WorkspaceFileStamp.read(entry.path) {
            if stamp.fileType == WorkspaceFileStamp.regularType, Self.attribute(entry.path) == entry.id.uuidString {
                unlink(entry.path)
            }
        }
        if WorkspaceFileStamp.read(entry.path) == nil || Self.attribute(entry.path) != entry.id.uuidString {
            updateLedger { $0.removeAll { $0.id == entry.id } }
        }
        removeHiddenDirectoryIfEmpty(entry.directory)
    }

    // MARK: 启动时清理

    /// 清掉以前崩溃 / 被强制退出时留下的临时文件。只删同时满足这些的：
    /// 在清单里；写它的进程已经不在了（不是这次启动、进程号不在了）；所在目录是拾掇的临时目录而且有标记文件；
    /// 是普通文件（不是符号链接）；名字是 <UUID>.zip.part；扩展属性里的 UUID 和清单一致。
    /// 别的一律不删（对不上的只从清单里去掉）。返回删掉的路径。
    @discardableResult
    func cleanUpLeftovers(now: Date = Date()) -> [String] {
        // 先读清单，在锁外面检查文件（没响应的网络盘不会卡住别的打包），最后在锁里只去掉决定好的那几项。
        var drop = Set<UUID>()
        var removed: [String] = []
        var touchedDirectories = Set<String>()
        for entry in entries() {
            let expired = now.timeIntervalSince(entry.created) >= Self.entryLifetime
            // 这次启动自己的（可能正在打包）：不碰。
            if entry.session == session { continue }
            // 主人还在（另一个拾掇进程；进程号是这次自己的说明是被重用了，原来的已经不在）：不碰。
            if entry.pid != pid, isProcessAlive(entry.pid) {
                if expired { drop.insert(entry.id) }
                continue
            }
            switch verify(entry) {
            case .gone, .notOurs:
                drop.insert(entry.id)
            case .unreachable:
                // 所在的盘没接上：留到下次（太久了就不管了）。
                if expired { drop.insert(entry.id) }
            case .ours:
                if unlink(entry.path) == 0 || errno == ENOENT {
                    removed.append(entry.path)
                    touchedDirectories.insert(entry.directory)
                    drop.insert(entry.id)
                } else if expired {
                    drop.insert(entry.id)
                }
            }
        }
        if !drop.isEmpty { updateLedger { $0.removeAll { drop.contains($0.id) } } }
        for directory in touchedDirectories { removeHiddenDirectoryIfEmpty(directory) }
        return removed
    }

    enum Verdict: Equatable { case ours, notOurs, gone, unreachable }

    func verify(_ entry: WorkspaceZipTempEntry) -> Verdict {
        let file = URL(fileURLWithPath: entry.path)
        let directory = URL(fileURLWithPath: entry.directory, isDirectory: true).standardizedFileURL
        // 只认两种目录：缓存目录、名字是 .shiduo-zip-temp 的隐藏目录；文件必须直接在这个目录里，名字必须是 <清单里的 UUID>.zip.part。
        let allowedDirectory = directory.path == cacheDirectory.path || directory.lastPathComponent == Self.hiddenDirectoryName
        guard allowedDirectory,
              file.deletingLastPathComponent().standardizedFileURL.path == directory.path,
              file.lastPathComponent == "\(entry.id.uuidString).zip.part" else { return .notOurs }
        guard let dirStamp = WorkspaceFileStamp.read(directory.path) else {
            // 目录不在：它的上一级也不在 → 盘没接上；上一级在 → 目录被删了，文件也没了。
            return WorkspaceFileStamp.read(directory.deletingLastPathComponent().path) == nil ? .unreachable : .gone
        }
        guard dirStamp.fileType == WorkspaceFileStamp.directoryType, Self.hasMarker(directory.path) else { return .notOurs }
        guard let stamp = WorkspaceFileStamp.read(file.path) else { return .gone }
        guard stamp.fileType == WorkspaceFileStamp.regularType,
              Self.attribute(file.path) == entry.id.uuidString else { return .notOurs }
        return .ours
    }

    /// 隐藏目录（.shiduo-zip-temp）里只剩标记文件：连标记一起删掉。缓存目录留着。
    /// 在清单的锁里做：清单里还有这个目录的项（别的打包正要用它）就不删。
    private func removeHiddenDirectoryIfEmpty(_ directory: String) {
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        guard url.lastPathComponent == Self.hiddenDirectoryName else { return }
        updateLedger { entries in
            guard !entries.contains(where: { $0.directory == directory }), Self.hasMarker(directory),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory),
                  names == [Self.markerName] else { return }
            unlink(directory + "/" + Self.markerName)
            rmdir(directory)
        }
    }

    // MARK: 清单

    /// 读出全部清单项（测试用）。
    func entries() -> [WorkspaceZipTempEntry] {
        var out: [WorkspaceZipTempEntry] = []
        updateLedger { out = $0 }
        return out
    }

    /// 读改写清单（进程内一把锁 + 跨进程 flock）。返回是否写成功。
    @discardableResult
    func updateLedger(_ change: (inout [WorkspaceZipTempEntry]) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lockPath = ledgerURL.path + ".lock"
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return false }
        defer { flock(fd, LOCK_UN) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var entries: [WorkspaceZipTempEntry] = []
        if let data = fm.contents(atPath: ledgerURL.path) {
            entries = (try? decoder.decode([WorkspaceZipTempEntry].self, from: data)) ?? []
        }
        let before = entries
        change(&entries)
        if entries == before { return true }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries) else { return false }
        do {
            try data.write(to: ledgerURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
