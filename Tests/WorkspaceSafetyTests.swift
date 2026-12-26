import XCTest

/// 工作区第二轮稳定性：配置的第一次启动 / 再次启动 / 损坏恢复（独立的 UserDefaults suite 和内存存储），
/// 打包临时文件的所有权（扩展属性 + 清单 + 标记文件）、停子进程有时限、不覆盖地改名、来源在打包期间变化、
/// 崩溃残留、子进程异常退出、扫描中途盘消失 / 权限变化。
final class WorkspaceSafetyTests: XCTestCase {
    private var base: URL!
    private var suiteNames: [String] = []
    private var restorePermissions: [URL] = []

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("shiduo-safety-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for url in restorePermissions { chmod(url.path, 0o755) }
        try? FileManager.default.removeItem(at: base)
        for name in suiteNames { UserDefaults().removePersistentDomain(forName: name) }
    }

    // MARK: - 工具

    private func defaults() -> UserDefaults {
        let name = "shiduo-tests-\(UUID().uuidString)"
        suiteNames.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func folder(_ rel: String) throws -> URL {
        let url = base.appendingPathComponent(rel, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func write(_ text: String, _ rel: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// 每个测试自己的临时目录和清单（不碰真实的 ~/Library）。
    private func temps(session: UUID = UUID(), pid: Int32 = getpid(), alive: @escaping (Int32) -> Bool = { _ in false },
                       sameVolume: ((URL, URL) -> Bool)? = nil) -> WorkspaceZipTemps {
        WorkspaceZipTemps(cacheDirectory: base.appendingPathComponent("cache/WorkspaceZip", isDirectory: true),
                          ledgerURL: base.appendingPathComponent("support/WorkspaceZipLedger.json"),
                          session: session, pid: pid, isProcessAlive: alive,
                          sameVolume: sameVolume ?? WorkspaceZipTemps.onSameVolume)
    }

    /// 写一个假的压缩程序（shell 脚本）。
    private func script(_ body: String) throws -> URL {
        let url = base.appendingPathComponent("tool-\(UUID().uuidString).sh")
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        chmod(url.path, 0o755)
        return url
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func storedFile(_ d: UserDefaults) throws -> [String: Any] {
        let data = try XCTUnwrap(d.data(forKey: WorkspacePersistence.key))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - 1. 第一次启动 / 再次启动（真实的 UserDefaults suite）

    func testFirstLaunchPersistsDefaultWorkspaceNotEmptyList() throws {
        let d = defaults()
        let p = WorkspacePersistence(storage: d)
        XCTAssertNil(p.readOnlyReason)
        XCTAssertEqual(p.file.workspaces.count, 1)
        let stored = try storedFile(d)
        XCTAssertEqual(stored["seededDefault"] as? Bool, true)
        let list = try XCTUnwrap(stored["workspaces"] as? [[String: Any]])
        XCTAssertEqual(list.count, 1, "第一次启动存进去的是默认工作区，不是空数组")
        XCTAssertEqual(list.first?["name"] as? String, WorkspaceLogic.defaultName)
        XCTAssertTrue(p.persistedSeededDefault)
        XCTAssertTrue(d.dictionaryRepresentation().keys.filter { $0.hasPrefix(WorkspaceCodec.backupPrefix) }.isEmpty, "第一次启动不备份")
    }

    func testRelaunchKeepsWorkspacesAndDoesNotRewrite() throws {
        let d = defaults()
        let first = WorkspacePersistence(storage: d)
        var list = first.file.workspaces
        list.append(Workspace(name: "品牌"))
        XCTAssertTrue(first.save(list))
        let bytes = try XCTUnwrap(d.data(forKey: WorkspacePersistence.key))

        let second = WorkspacePersistence(storage: d)
        XCTAssertEqual(second.file.workspaces.map(\.id), list.map(\.id))
        XCTAssertEqual(d.data(forKey: WorkspacePersistence.key), bytes, "再次启动只读，不写回去")

        // 用户删光了：再启动也不会再建默认工作区。
        XCTAssertTrue(second.save([]))
        let third = WorkspacePersistence(storage: d)
        XCTAssertEqual(third.file.workspaces, [])
        XCTAssertEqual(try storedFile(d)["seededDefault"] as? Bool, true)
    }

    func testSecondSaveWritesLatestAndKeepsSeededDefault() throws {
        let d = defaults()
        let p = WorkspacePersistence(storage: d)
        XCTAssertTrue(p.save([Workspace(name: "一")]))
        XCTAssertTrue(p.save([Workspace(name: "一"), Workspace(name: "二")]))
        let names = try XCTUnwrap(try storedFile(d)["workspaces"] as? [[String: Any]]).compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["一", "二"])
        XCTAssertEqual(WorkspacePersistence(storage: d).file.workspaces.map(\.name), ["一", "二"])
    }

    // MARK: - 3. 损坏恢复、旧版本、新版本、备份不覆盖

    func testCorruptDataIsBackedUpThenRecovered() throws {
        let d = defaults()
        let raw = Data("not json {".utf8)
        d.set(raw, forKey: WorkspacePersistence.key)
        let p = WorkspacePersistence(storage: d)
        XCTAssertNil(p.readOnlyReason)
        XCTAssertEqual(p.backupKeys.count, 1)
        let backupKey = try XCTUnwrap(p.backupKeys.first)
        XCTAssertEqual(d.data(forKey: backupKey), raw, "原样备份")
        XCTAssertEqual(d.data(forKey: WorkspacePersistence.key), raw, "启动时不拿默认值覆盖")
        // 用户改了东西：存新的，备份还在。
        XCTAssertTrue(p.save([Workspace(name: "新的")]))
        XCTAssertEqual(WorkspacePersistence(storage: d).file.workspaces.map(\.name), ["新的"])
        XCTAssertEqual(d.data(forKey: backupKey), raw)
    }

    func testBackupsNeverOverwriteEachOther() throws {
        let storage = MemoryStorage()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = WorkspacePersistence.backup(Data("坏的 1".utf8), to: storage, now: now)
        let b = WorkspacePersistence.backup(Data("坏的 2".utf8), to: storage, now: now)
        let again = WorkspacePersistence.backup(Data("坏的 1".utf8), to: storage, now: now)
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        XCTAssertNotEqual(a, b, "同一毫秒的两份备份用不同的键")
        XCTAssertEqual(again, a, "同样的内容不重复备份")
        XCTAssertEqual(storage.object(forKey: a!) as? Data, Data("坏的 1".utf8))
        XCTAssertEqual(storage.object(forKey: b!) as? Data, Data("坏的 2".utf8))
        XCTAssertEqual(storage.keys(withPrefix: WorkspaceCodec.backupPrefix).count, 2)
    }

    func testNonDataValueIsBackedUpAsIs() {
        let storage = MemoryStorage()
        storage.values[WorkspacePersistence.key] = "被别的东西写坏了"
        let p = WorkspacePersistence(storage: storage)
        XCTAssertEqual(p.backupKeys.count, 1)
        XCTAssertEqual(storage.values[p.backupKeys[0]] as? String, "被别的东西写坏了")
        XCTAssertEqual(storage.values[WorkspacePersistence.key] as? String, "被别的东西写坏了", "不马上覆盖")
    }

    func testBackupFailureMakesThisRunReadOnly() {
        let storage = MemoryStorage()
        storage.values[WorkspacePersistence.key] = Data("坏的".utf8)
        storage.failWrites = { $0.hasPrefix(WorkspaceCodec.backupPrefix) }
        let p = WorkspacePersistence(storage: storage)
        XCTAssertEqual(p.readOnlyReason, .backupFailed)
        XCTAssertFalse(p.save([Workspace(name: "新的")]))
        XCTAssertEqual(storage.values[WorkspacePersistence.key] as? Data, Data("坏的".utf8), "备份没写进去：原始数据不能被覆盖")
    }

    func testFailedWriteDoesNotChangeMemoryState() {
        let storage = MemoryStorage()
        let p = WorkspacePersistence(storage: storage)
        let before = p.file
        storage.failWrites = { _ in true }
        XCTAssertFalse(p.save([]))
        XCTAssertEqual(p.file, before)
    }

    func testOldVersionFileOpensWithoutRewriteOrBackup() throws {
        let d = defaults()
        let workspace = Workspace(name: "旧版本的工作区")
        let encoded = try XCTUnwrap(WorkspaceCodec.encode(WorkspacesFile(workspaces: [workspace], seededDefault: true)))
        var top = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        top.removeValue(forKey: "version")
        top.removeValue(forKey: "seededDefault")
        let old = try JSONSerialization.data(withJSONObject: top)
        d.set(old, forKey: WorkspacePersistence.key)
        let p = WorkspacePersistence(storage: d)
        XCTAssertNil(p.readOnlyReason)
        XCTAssertEqual(p.backupKeys, [])
        XCTAssertEqual(p.file.workspaces.map(\.id), [workspace.id], "旧版本里已经有工作区：不额外建默认的")
        XCTAssertEqual(d.data(forKey: WorkspacePersistence.key), old, "打开旧版本配置不马上写回去")
        XCTAssertTrue(p.save(p.file.workspaces))
        let saved = try storedFile(d)
        XCTAssertEqual(saved["version"] as? Int, WorkspacesFile.currentVersion)
        XCTAssertEqual(saved["seededDefault"] as? Bool, true)
    }

    func testNewerVersionIsReadOnlyAndUntouched() throws {
        let d = defaults()
        let json = #"{"version": 99, "seededDefault": true, "workspaces": [{"id": "11111111-1111-1111-1111-111111111111", "name": "品牌", "sources": []}]}"#
        d.set(Data(json.utf8), forKey: WorkspacePersistence.key)
        let p = WorkspacePersistence(storage: d)
        XCTAssertEqual(p.readOnlyReason, .newerVersion)
        XCTAssertEqual(p.backupKeys.count, 1)
        XCTAssertFalse(p.save([]))
        XCTAssertEqual(d.data(forKey: WorkspacePersistence.key), Data(json.utf8))
    }

    // MARK: - 2. 临时文件的所有权：只删能证明是自己的

    /// 模拟一个崩溃了的进程留下的临时文件。
    private func crashedLeftover(sameVolume: ((URL, URL) -> Bool)? = nil, target: URL? = nil) throws -> WorkspaceZipTempEntry {
        let crashed = temps(session: UUID(), pid: 999_999, sameVolume: sameVolume)
        let folderURL: URL
        if let target { folderURL = target } else { folderURL = try folder("下载") }
        let entry = try crashed.create(for: folderURL)
        try Data("半个 ZIP".utf8).write(to: URL(fileURLWithPath: entry.path))
        XCTAssertEqual(WorkspaceZipTemps.attribute(entry.path), entry.id.uuidString, "写内容不会去掉扩展属性")
        return entry
    }

    func testCrashLeftoverIsDeletedWhenProvablyOurs() throws {
        let entry = try crashedLeftover()
        let removed = temps().cleanUpLeftovers()
        XCTAssertEqual(removed, [entry.path])
        XCTAssertNil(WorkspaceFileStamp.read(entry.path))
        XCTAssertEqual(temps().entries(), [], "清单里去掉")
    }

    func testCleanupSkipsLiveOwnerAndOwnSession() throws {
        let entry = try crashedLeftover()
        XCTAssertEqual(temps(alive: { _ in true }).cleanUpLeftovers(), [], "主人还在：不碰")
        XCTAssertNotNil(WorkspaceFileStamp.read(entry.path))
        let mine = temps()
        let own = try mine.create(for: try folder("下载"))
        XCTAssertFalse(mine.cleanUpLeftovers().contains(own.path), "这次启动自己的：不碰（可能正在打包）")
        XCTAssertNotNil(WorkspaceFileStamp.read(own.path))
    }

    func testCleanupNeverDeletesWithoutMatchingAttribute() throws {
        let entry = try crashedLeftover()
        let wrong = Array(UUID().uuidString.utf8)
        _ = wrong.withUnsafeBytes { setxattr(entry.path, WorkspaceZipTemps.attributeName, $0.baseAddress, $0.count, 0, 0) }
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertNotNil(WorkspaceFileStamp.read(entry.path), "扩展属性对不上：不删")
        XCTAssertEqual(temps().entries(), [], "只从清单里去掉")

        let second = try crashedLeftover()
        removexattr(second.path, WorkspaceZipTemps.attributeName, 0)
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertNotNil(WorkspaceFileStamp.read(second.path), "没有扩展属性：不删")
    }

    func testCleanupNeedsMarkerFile() throws {
        let entry = try crashedLeftover()
        unlink(entry.directory + "/" + WorkspaceZipTemps.markerName)
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertNotNil(WorkspaceFileStamp.read(entry.path), "目录里没有标记文件：不删")
    }

    func testCleanupNeverFollowsSymlinkOrLeavesItsDirectories() throws {
        let userFile = try write("用户的文件", "文稿/重要.zip", in: base)
        // 1. 临时文件被换成指向用户文件的符号链接。
        let entry = try crashedLeftover()
        unlink(entry.path)
        symlink(userFile.path, entry.path)
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertEqual(try String(contentsOf: userFile, encoding: .utf8), "用户的文件")
        // 2. 清单被改成指向拾掇临时目录以外的用户文件（就算带着同样的扩展属性）。
        let id = UUID()
        XCTAssertTrue(WorkspaceZipTemps.setAttribute(id, path: userFile.path))
        let forged = WorkspaceZipTempEntry(id: id, path: userFile.path, directory: userFile.deletingLastPathComponent().path,
                                           pid: 999_999, session: UUID(), created: Date())
        temps().updateLedger { $0.append(forged) }
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertEqual(try String(contentsOf: userFile, encoding: .utf8), "用户的文件", "临时目录以外的东西一律不删")
        // 3. 临时目录里有个名字像的文件，但不在清单里。
        let cache = base.appendingPathComponent("cache/WorkspaceZip", isDirectory: true)
        let stray = try write("别的", "\(UUID().uuidString).zip.part", in: cache)
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertNotNil(WorkspaceFileStamp.read(stray.path), "不在清单里：不删")
    }

    func testCleanupKeepsEntryWhenVolumeIsOffline() throws {
        let nas = try folder("NAS/项目")
        let entry = try crashedLeftover(sameVolume: { _, _ in false }, target: nas)
        XCTAssertTrue(entry.directory.hasSuffix("/" + WorkspaceZipTemps.hiddenDirectoryName))
        // 「拔掉」网络盘：整个目录连上一级都不见了。
        let unplugged = base.appendingPathComponent("NAS-拔掉了")
        try FileManager.default.moveItem(at: base.appendingPathComponent("NAS"), to: unplugged)
        XCTAssertEqual(temps().cleanUpLeftovers(), [])
        XCTAssertEqual(temps().entries().map(\.id), [entry.id], "盘没接上：留在清单里下次再清")
        // 插回来：删掉，隐藏目录也一起删掉。
        try FileManager.default.moveItem(at: unplugged, to: base.appendingPathComponent("NAS"))
        XCTAssertEqual(temps().cleanUpLeftovers(), [entry.path])
        XCTAssertEqual(names(in: nas), [], "只剩标记文件的隐藏目录也删掉")
    }

    // MARK: - 打包：临时文件、扩展属性、跨盘

    func testZipRemovesOwnershipAttributeAndLeavesNoTemp() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let out = try folder("下载")
        let t = temps()
        let outcome = WorkspaceZip.make(sources: [("源", one)], target: out.appendingPathComponent("W.zip"), temps: t)
        let url = try XCTUnwrap(outcome.url, "\(outcome)")
        XCTAssertNil(WorkspaceZipTemps.attribute(url.path), "最终的 ZIP 上不能留着临时文件的扩展属性")
        XCTAssertEqual(t.entries(), [])
        XCTAssertEqual(names(in: t.cacheDirectory), [WorkspaceZipTemps.markerName])
        XCTAssertEqual(names(in: out), ["W.zip"])
        XCTAssertEqual(t.cleanUpLeftovers(), [], "成功的 ZIP 不会被当成残留")
        XCTAssertNotNil(WorkspaceFileStamp.read(url.path))
    }

    func testCrossVolumeZipUsesMarkedHiddenDirectoryAndCleansIt() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let out = try folder("外接盘/导出")
        let t = temps(sameVolume: { _, _ in false })
        let outcome = WorkspaceZip.make(sources: [("源", one)], target: out.appendingPathComponent("W.zip"), temps: t)
        let url = try XCTUnwrap(outcome.url, "\(outcome)")
        XCTAssertNil(WorkspaceZipTemps.attribute(url.path))
        XCTAssertEqual(names(in: out), ["W.zip"], "隐藏的临时目录用完就删")
        XCTAssertEqual(t.entries(), [])
    }

    // MARK: - 4. 停子进程有时限

    func testProcessStopEscalatesToKill() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; while :; do sleep 0.1; done"]
        try process.run()
        Thread.sleep(forTimeInterval: 0.3)
        let start = Date()
        let exited = WorkspaceProcessStop.stop(process, termWait: 0.5, killWait: 1, waitExit: WorkspaceProcessStop.pollingWait(process))
        XCTAssertTrue(exited, "不理 SIGTERM 的子进程被 SIGKILL 停下")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
        XCTAssertFalse(process.isRunning)
    }

    func testStopAllForQuitIsBoundedAndCleansUp() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; while :; do sleep 0.1; done"]
        try process.run()
        Thread.sleep(forTimeInterval: 0.3)
        let job = WorkspaceZipJob()
        let cleaned = expectation(description: "删临时文件")
        job.attach(process) { cleaned.fulfill() }
        let start = Date()
        WorkspaceZipJob.stopAllForQuit()
        XCTAssertLessThanOrEqual(Date().timeIntervalSince(start), WorkspaceProcessStop.quitCap + 0.5, "退出最多等 4 秒左右")
        wait(for: [cleaned], timeout: 1)
        XCTAssertFalse(process.isRunning)
        XCTAssertTrue(job.isStopped)
        job.detach()
    }

    func testCancelWithToolIgnoringTermReturnsWithinSeconds() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let out = try folder("下载")
        let tool = try script("trap '' TERM\nwhile :; do sleep 0.1; done")
        let t = temps()
        let start = Date()
        let outcome = WorkspaceZip.make(sources: [("源", one)], target: out.appendingPathComponent("W.zip"),
                                        isCancelled: { Date().timeIntervalSince(start) > 0.5 }, temps: t, tool: tool)
        XCTAssertTrue(outcome.cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "取消不会卡在不肯退出的子进程上")
        XCTAssertNil(outcome.url)
        XCTAssertEqual(names(in: out), [])
        XCTAssertEqual(t.entries(), [], "临时文件删掉、清单清空")
        XCTAssertEqual(names(in: t.cacheDirectory), [WorkspaceZipTemps.markerName])
    }

    // MARK: - 7. 子进程异常退出

    func testToolFailingOrCrashingLeavesNothing() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let out = try folder("下载")
        let t = temps()
        let bodies = [
            "for a; do out=$a; done\nprintf '半个 ZIP 半个 ZIP 半个 ZIP 半个' > \"$out\"\necho 'bsdtar: Write error' >&2\nexit 3",
            "for a; do out=$a; done\nprintf '半个 ZIP 半个 ZIP 半个 ZIP 半个' > \"$out\"\nkill -9 $$",
            "exit 0",
        ]
        for body in bodies {
            let outcome = WorkspaceZip.make(sources: [("源", one)], target: out.appendingPathComponent("W.zip"), temps: t, tool: try script(body))
            XCTAssertTrue(outcome.failed, "\(body): \(outcome)")
            XCTAssertNil(outcome.url)
            XCTAssertEqual(names(in: out), [], body)
            XCTAssertEqual(t.entries(), [], body)
            XCTAssertEqual(names(in: t.cacheDirectory), [WorkspaceZipTemps.markerName], body)
        }
    }

    func testMissingToolFailsCleanly() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let out = try folder("下载")
        let t = temps()
        let outcome = WorkspaceZip.make(sources: [("源", one)], target: out.appendingPathComponent("W.zip"), temps: t,
                                        tool: base.appendingPathComponent("没有这个程序"))
        XCTAssertTrue(outcome.failed)
        XCTAssertEqual(t.entries(), [])
    }

    // MARK: - 5. 来源在打包期间变化：整包作废

    private func zipWhileChanging(_ mutation: String, sources: [(name: String, root: URL)]) throws -> (WorkspaceZip.Outcome, URL, WorkspaceZipTemps) {
        let out = try folder("下载-\(UUID().uuidString.prefix(4))")
        let tool = try script("/usr/bin/bsdtar \"$@\"\nstatus=$?\n" + mutation + "\nexit $status")
        let t = temps()
        let outcome = WorkspaceZip.make(sources: sources, target: out.appendingPathComponent("W.zip"), temps: t, tool: tool)
        return (outcome, out, t)
    }

    func testSourceChangesDuringZipFailWholeArchive() throws {
        let one = try folder("源")
        let file = try write("原来的", "子/a.txt", in: one)
        try write("y", "b.txt", in: one)
        let elsewhere = try folder("别处")
        try write("不该打进去", "子/a.txt", in: elsewhere)
        let mutations = [
            "改内容": "printf '改了' >> '\(file.path)'",
            "删文件": "rm '\(file.path)'",
            "权限变了": "chmod 000 '\(file.path)'",
            "文件夹换成符号链接": "mv '\(one.path)/子' '\(one.path)/子.old' && ln -s '\(elsewhere.path)/子' '\(one.path)/子'",
            "整个来源被删": "rm -rf '\(one.path)'",
        ]
        for (label, mutation) in mutations.sorted(by: { $0.key < $1.key }) {
            // 每次从头建来源。
            try? FileManager.default.removeItem(at: one)
            try write("原来的", "子/a.txt", in: one)
            try write("y", "b.txt", in: one)
            restorePermissions.append(file)
            let (outcome, out, t) = try zipWhileChanging(mutation, sources: [("源", one)])
            chmod(file.path, 0o644)
            XCTAssertTrue(outcome.failed, "\(label): \(outcome)")
            XCTAssertTrue(outcome.sourceChanged, "\(label): \(outcome)")
            XCTAssertNil(outcome.url, label)
            XCTAssertEqual(names(in: out), [], "\(label)：不留半个 ZIP")
            XCTAssertEqual(t.entries(), [], label)
        }
    }

    func testUnrelatedNewFileInSourceFolderDoesNotFailZip() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let (outcome, _, _) = try zipWhileChanging("printf 1 > '\(one.path)/.DS_Store'; printf 2 > '\(one.path)/新文件.txt'", sources: [("源", one)])
        XCTAssertNotNil(outcome.url, "文件夹里多了个文件（比如访达写的 .DS_Store）不算打进去的文件变了：\(outcome)")
        XCTAssertFalse(outcome.sourceChanged)
    }

    func testSourceGivenThroughSymlinkIsPackedFromRealPath() throws {
        let real = try folder("真实/项目")
        try write("x", "a.txt", in: real)
        let link = base.appendingPathComponent("替身")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let out = try folder("下载")
        let outcome = WorkspaceZip.make(sources: [("项目", link)], target: out.appendingPathComponent("W.zip"), temps: temps())
        let url = try XCTUnwrap(outcome.url, "\(outcome)")
        let entries = try ZipDirectoryReader.readEntries(at: url).filter { !$0.isDirectory }.map(\.path)
        XCTAssertEqual(entries, ["项目/a.txt"])
    }

    // MARK: - 6. 并发改名不覆盖

    func testMoveWithoutReplacingInEveryMode() throws {
        let out = try folder("下载")
        for mode in [WorkspaceZipMove.Mode.renameExclusive, .linkUnlink, .moveItem] {
            let target = out.appendingPathComponent("W-\(mode).zip")
            try Data("已有的".utf8).write(to: target)
            try Data("已有的 2".utf8).write(to: WorkspaceZipMove.candidate(target, 2))
            let source = try write("新的", "tmp-\(mode).part", in: base)
            let final = try WorkspaceZipMove.moveWithoutReplacing(source, to: target, startMode: mode)
            XCTAssertEqual(final.lastPathComponent, WorkspaceZipMove.candidate(target, 3).lastPathComponent, "\(mode)")
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "已有的", "\(mode)：不覆盖")
            XCTAssertEqual(try String(contentsOf: WorkspaceZipMove.candidate(target, 2), encoding: .utf8), "已有的 2")
            XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "新的")
            XCTAssertNil(WorkspaceFileStamp.read(source.path), "\(mode)：临时文件移走了")
        }
    }

    func testConcurrentMovesToSameNameAllSurvive() throws {
        let out = try folder("下载")
        let target = out.appendingPathComponent("同名.zip")
        let count = 12
        var sources: [URL] = []
        for i in 0..<count { sources.append(try write("第 \(i) 个", "tmp/\(i).part", in: base)) }
        let lock = NSLock()
        var finals: [URL] = []
        DispatchQueue.concurrentPerform(iterations: count) { i in
            if let url = try? WorkspaceZipMove.moveWithoutReplacing(sources[i], to: target) {
                lock.lock()
                finals.append(url)
                lock.unlock()
            }
        }
        XCTAssertEqual(finals.count, count)
        XCTAssertEqual(Set(finals.map(\.path)).count, count, "每个都落在自己的名字上")
        let contents = Set(try finals.map { try String(contentsOf: $0, encoding: .utf8) })
        XCTAssertEqual(contents, Set((0..<count).map { "第 \($0) 个" }), "没有谁被覆盖")
    }

    func testTwoZipsToSameTargetAtOnceBothKept() throws {
        let one = try folder("源")
        try write("x", "a.txt", in: one)
        let out = try folder("下载")
        let target = out.appendingPathComponent("W.zip")
        let t = temps()
        let lock = NSLock()
        var urls: [URL] = []
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            let url = WorkspaceZip.make(sources: [("源", one)], target: target, temps: t).url
            lock.lock()
            if let url { urls.append(url) }
            lock.unlock()
        }
        XCTAssertEqual(Set(urls.map(\.lastPathComponent)), ["W.zip", "W 2.zip"])
        XCTAssertEqual(t.entries(), [])
    }

    // MARK: - 7. 扫描中途盘消失 / 被换 / 权限变化：不写半截数字

    private func bigSource() throws -> URL {
        let root = try folder("盘/素材")
        for i in 0..<900 { try write("x", "f\(i).txt", in: root) }
        return root
    }

    func testRootVanishingMidScanGivesNoResult() throws {
        let root = try bigSource()
        var fired = false
        let result = WorkspaceScanner.scan(root: root, isCancelled: {
            if !fired {
                fired = true
                try? FileManager.default.removeItem(at: root)
            }
            return false
        })
        XCTAssertTrue(fired)
        XCTAssertNil(result, "盘中途没了：没有结果（缓存不动），不能写进半截的数字")
    }

    func testRootReplacedMidScanGivesNoResult() throws {
        let root = try bigSource()
        var fired = false
        let result = WorkspaceScanner.scan(root: root, isCancelled: {
            if !fired {
                fired = true
                try? FileManager.default.moveItem(at: root, to: root.deletingLastPathComponent().appendingPathComponent("旧的"))
                try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            }
            return false
        })
        XCTAssertNil(result, "同一个路径换了一块盘 / 一个文件夹：这次的结果不算")
    }

    func testPermissionRevokedMidScanIsReportedNotZero() throws {
        let root = try bigSource()
        restorePermissions.append(root)
        var fired = false
        let result = WorkspaceScanner.scan(root: root, isCancelled: {
            if !fired {
                fired = true
                chmod(root.path, 0o000)
            }
            return false
        })
        chmod(root.path, 0o755)
        XCTAssertEqual(result?.permissionDenied, true, "权限中途被收回：告诉调用方「读不了」，不当成数字写缓存")
    }

    func testListingVanishedRootIsUnavailable() throws {
        let gone = base.appendingPathComponent("拔掉了")
        let outcome = WorkspaceZip.make(sources: [("拔掉了", gone)], target: (try folder("下载")).appendingPathComponent("W.zip"), temps: temps())
        XCTAssertEqual(outcome.unavailableSources, ["拔掉了"])
        XCTAssertNil(outcome.url)
        XCTAssertFalse(outcome.failed)
    }
}

/// 内存里的配置存储（可以让写入失败）。
private final class MemoryStorage: WorkspaceSettingsStorage {
    var values: [String: Any] = [:]
    var failWrites: (String) -> Bool = { _ in false }

    func object(forKey key: String) -> Any? { values[key] }

    func writeValue(_ value: Any, forKey key: String) -> Bool {
        guard !failWrites(key) else { return false }
        values[key] = value
        return true
    }

    func keys(withPrefix prefix: String) -> [String] {
        values.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }
}
