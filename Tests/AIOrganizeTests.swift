import CoreText
import XCTest

/// AI 智能整理（第 A 批，只建议不移动）：notes/ai-organize-assessment §3.4 里适用于第 A 批的安全规则，
/// 以及主题 / 设置的宽松解码、分类依据、指纹去重、脱敏、Pro 放行。
final class AIOrganizeTests: XCTestCase {
    private var base: URL!
    private var restorePermissions: [URL] = []

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("shiduo-ai-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for url in restorePermissions { chmod(url.path, 0o755) }
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - 工具

    /// 临时目录在 /var 下面：测试用的规则把 /var、/private 从系统目录里拿掉，其余照旧。
    private func rules(_ change: (inout AIScanRules) -> Void = { _ in }) -> AIScanRules {
        var r = AIScanRules(home: base.path)
        r.systemRoots = AIScanSafety.defaultSystemRoots.filter { $0 != "/var" && $0 != "/private" }
        change(&r)
        return r
    }

    @discardableResult
    private func folder(_ rel: String) throws -> URL {
        let url = base.appendingPathComponent(rel, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func write(_ text: String, _ rel: String) throws -> URL {
        let url = base.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// 原地改写文件内容（inode 不变：同一个文件的新版本）。
    private func overwrite(_ url: URL, _ text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        handle.write(Data(text.utf8))
        try handle.close()
    }

    private func memoryIndex() throws -> AIIndex {
        try XCTUnwrap(AIIndex(path: ":memory:"))
    }

    private func record(_ fp: String, identity: String? = nil, path: String = "/x/a.pdf", folder: String = "/x",
                        topic: UUID? = nil, status: AIFileStatus = .pending) -> AIIndexRecord {
        AIIndexRecord(fingerprint: fp, identity: identity ?? AIFingerprint.identity(ofFingerprint: fp), path: path, folder: folder,
                      name: (path as NSString).lastPathComponent, topicID: topic, confidence: 0.7, summary: "", keywords: [],
                      reason: "", status: status, layer: 0, isCloudPlaceholder: false, updated: Date(timeIntervalSince1970: 100))
    }

    private var starters: [AITopic] { AITopicLogic.starterTopics() }

    private func topic(_ builtin: String) -> AITopic {
        starters.first { $0.builtinID == builtin }!
    }

    /// 文件夹树的快照：路径 → (大小, 修改时间, inode, 扩展属性名)。用来证明扫描 / 确认不碰任何文件。
    private func snapshot(_ root: URL) -> [String: String] {
        var result: [String: String] = [:]
        let fm = FileManager.default
        guard let e = fm.enumerator(atPath: root.path) else { return result }
        while let rel = e.nextObject() as? String {
            let path = root.path + "/" + rel
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
            result[rel] = "\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ino)|\(st.st_mode)|x\(size)"
        }
        return result
    }

    // MARK: - 主题：内置、宽松解码、版本

    func testStarterTopicsAreModestAndDistinct() {
        let topics = starters
        XCTAssertEqual(topics.count, 5)
        XCTAssertEqual(Set(topics.compactMap(\.builtinID)), ["invoice", "contract", "screenshot", "design", "installer"])
        XCTAssertEqual(Set(topics.map(\.id)).count, 5)
        XCTAssertEqual(Set(topics.map(\.name)).count, 5)
        // 固定 id：两次生成一样（恢复内置主题时认得出）。
        XCTAssertEqual(topics.map(\.id), AITopicLogic.starterTopics().map(\.id))
        XCTAssertTrue(topic("installer").extensions.contains("dmg"))
        XCTAssertTrue(topic("invoice").keywords.contains("fapiao"))
    }

    func testMissingTopicsFileUsesStartersAndSaves() {
        let load = AITopicsCodec.decode(nil)
        XCTAssertEqual(load.file.topics.count, 5)
        XCTAssertTrue(load.needsSave)
        XCTAssertFalse(load.needsBackup)
        XCTAssertFalse(load.readOnly)
    }

    func testTopicsRoundTrip() {
        var file = AITopicsFile(topics: starters, removedBuiltins: ["design"])
        file.topics[0].targetPath = "/Users/me/发票"
        file.topics[0].targetBookmark = Data([1, 2, 3])
        let load = AITopicsCodec.decode(AITopicsCodec.encode(file))
        XCTAssertEqual(load.file, file)
        XCTAssertFalse(load.needsBackup)
        XCTAssertFalse(load.needsSave)
    }

    func testTopicsLenientDecoding() throws {
        let json = """
        {"version": 1, "futureField": {"x": 1},
         "topics": [
           {"id": "A10E0001-0000-4000-8000-0000000000AA", "name": " 报价 ", "keywords": "报价, baojia、quote", "symbol": "",
            "colorIndex": "red", "extensions": [".XLSX", 3, "xls"], "somethingNew": true},
           {"detail": "没有名字的主题会被丢掉"},
           {"name": "   "},
           {"name": "合同", "keywords": ["合同", "合同", "CONTRACT", "contract"], "targetPath": ""}
         ]}
        """
        let load = AITopicsCodec.decode(Data(json.utf8))
        XCTAssertEqual(load.file.topics.map(\.name), ["报价", "合同"])
        XCTAssertTrue(load.needsBackup, "有主题读丢了：先备份原文件")
        XCTAssertFalse(load.readOnly)
        let quote = load.file.topics[0]
        XCTAssertEqual(quote.id, UUID(uuidString: "A10E0001-0000-4000-8000-0000000000AA"))
        XCTAssertEqual(quote.keywords, ["报价", "baojia", "quote"])
        XCTAssertEqual(quote.symbol, AITopicLogic.defaultSymbol)
        XCTAssertEqual(quote.colorIndex, 0)
        XCTAssertEqual(quote.extensions, ["xlsx", "xls"])
        let contract = load.file.topics[1]
        XCTAssertEqual(contract.keywords, ["合同", "CONTRACT"])
        XCTAssertNil(contract.targetPath)
    }

    func testCorruptTopicsFileIsBackedUpNotOverwritten() {
        let load = AITopicsCodec.decode(Data("{ not json".utf8))
        XCTAssertTrue(load.needsBackup)
        XCTAssertFalse(load.needsSave, "坏文件不能马上被内置主题覆盖")
        XCTAssertEqual(load.file.topics.count, 5)
    }

    func testNewerTopicsVersionIsReadOnly() {
        let json = #"{"version": 99, "topics": [{"name": "新版主题", "newThing": 1}]}"#
        let load = AITopicsCodec.decode(Data(json.utf8))
        XCTAssertTrue(load.readOnly)
        XCTAssertTrue(load.needsBackup)
        XCTAssertEqual(load.file.topics.map(\.name), ["新版主题"])
    }

    func testOldTopicsFileWithoutVersionDecodes() {
        let json = #"{"topics": [{"name": "旧主题"}]}"#
        let load = AITopicsCodec.decode(Data(json.utf8))
        XCTAssertEqual(load.file.version, 1)
        XCTAssertEqual(load.file.topics.first?.keywords, [])
        XCTAssertEqual(load.file.removedBuiltins, [])
        XCTAssertFalse(load.readOnly)
    }

    func testDuplicateTopicIDsAreSeparated() {
        let id = UUID().uuidString
        let json = #"{"version": 1, "topics": [{"id": "\#(id)", "name": "A"}, {"id": "\#(id)", "name": "B"}]}"#
        let load = AITopicsCodec.decode(Data(json.utf8))
        XCTAssertEqual(load.file.topics.count, 2)
        XCTAssertNotEqual(load.file.topics[0].id, load.file.topics[1].id)
    }

    func testBackupNamesNeverCollide() {
        let now = Date()
        XCTAssertNotEqual(AITopicsCodec.backupName(now), AITopicsCodec.backupName(now))
        XCTAssertTrue(AITopicsCodec.backupName(now).hasPrefix("ai-topics.backup."))
    }

    func testParseKeywordList() {
        XCTAssertEqual(AITopicLogic.parseList("发票, 报销、收据，invoice;\"Screen Shot\"  INVOICE\n行程单"),
                       ["发票", "报销", "收据", "invoice", "Screen Shot", "行程单"])
        XCTAssertEqual(AITopicLogic.parseList("  ,, 、 "), [])
        XCTAssertEqual(AITopicLogic.joinList(["发票", "Screen Shot"]), "发票, \"Screen Shot\"")
        XCTAssertEqual(AITopicLogic.normalizedExtensions([".PDF", "pdf", "o-f", "..ofd", ""]), ["pdf", "ofd"])
    }

    func testValidateTopicName() {
        let topics = starters
        XCTAssertNotNil(AITopicLogic.validateName("  ", id: UUID(), in: topics))
        XCTAssertNotNil(AITopicLogic.validateName("合同", id: UUID(), in: topics))
        // 改自己的名字（同名）可以。
        XCTAssertNil(AITopicLogic.validateName("合同", id: topic("contract").id, in: topics))
        XCTAssertNil(AITopicLogic.validateName("报价单", id: UUID(), in: topics))
    }

    func testRestoreStartersOnlyAddsMissing() {
        var file = AITopicsFile(topics: starters.filter { $0.builtinID != "design" }, removedBuiltins: ["design"])
        file.topics[0].name = "我的发票"
        let restored = AITopicLogic.restoringStarters(file)
        XCTAssertEqual(restored.topics.count, 5)
        XCTAssertEqual(restored.topics[0].name, "我的发票", "已有的主题不被覆盖")
        XCTAssertEqual(restored.removedBuiltins, [])
    }

    // MARK: - 设置与 Pro

    func testDefaultWatchedFoldersAreDownloadsAndDesktopOnly() {
        let s = AIOrganizeSettings.defaults(home: "/Users/me/")
        XCTAssertEqual(s.watchedFolders, ["/Users/me/Downloads", "/Users/me/Desktop"])
        XCTAssertFalse(s.watchedFolders.contains("/Users/me/Documents"))
        XCTAssertFalse(s.enabled, "默认关：用户点了开启才读文件")
    }

    func testSettingsLenientDecoding() {
        let json = #"{"enabled": "yes", "watchedFolders": ["/a/", "relative", 3, "/a", "/"], "exclusions": "/b, /c/", "extra": 1}"#
        let s = AIOrganizeSettings.decode(Data(json.utf8), home: "/Users/me")
        XCTAssertFalse(s.enabled)
        XCTAssertEqual(s.watchedFolders, ["/a"])
        XCTAssertEqual(s.exclusions, ["/b", "/c"])
        XCTAssertEqual(s.privateFolders, [])
        // 读不出来：默认值。
        XCTAssertEqual(AIOrganizeSettings.decode(Data("x".utf8), home: "/Users/me"), .defaults(home: "/Users/me"))
        XCTAssertEqual(AIOrganizeSettings.decode(nil, home: "/Users/me"), .defaults(home: "/Users/me"))
        // 存了再读回来一样。
        var custom = AIOrganizeSettings.defaults(home: "/Users/me")
        custom.enabled = true
        custom.privateFolders = ["/Users/me/Secret"]
        XCTAssertEqual(AIOrganizeSettings.decode(custom.encoded(), home: "/Users/me"), custom)
    }

    func testProGating() {
        XCTAssertTrue(AIOrganizeGate.requiresPro)
        XCTAssertFalse(AIOrganizeGate.canUse(isPro: false))
        XCTAssertTrue(AIOrganizeGate.canUse(isPro: true))
        XCTAssertFalse(AIOrganizeGate.canScan(isPro: false, enabled: true), "免费用户不扫描")
        XCTAssertFalse(AIOrganizeGate.canScan(isPro: true, enabled: false), "关着开关不扫描")
        XCTAssertTrue(AIOrganizeGate.canScan(isPro: true, enabled: true))
    }

    // MARK: - 安全规则：受保护的地方

    func testSystemPathsAreProtected() {
        let home = "/Users/me"
        for path in ["/", "/System/Library/CoreServices", "/Library/Caches", "/Applications/Foo.app/Contents",
                     "/usr/local/bin", "/private/var/tmp", "/var/folders/x", "/Users/me/Library/Caches",
                     "/Users/me/Library", "/Users/me/Applications/X", "/Users/me/Downloads/Foo.app/Contents/Resources",
                     "/System/Volumes/Data/Library/Logs"] {
            XCTAssertTrue(AIScanSafety.isSystemPath(path, home: home), path)
        }
        for path in ["/Users/me/Downloads", "/Users/me/Desktop/a.pdf", "/Volumes/Disk/Work",
                     "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/工作", "/Users/me/Library/CloudStorage/Dropbox/x",
                     "/System/Volumes/Data/Users/me/Downloads"] {
            XCTAssertFalse(AIScanSafety.isSystemPath(path, home: home), path)
        }
    }

    func testProjectFoldersAreSkipped() throws {
        try folder("proj/.git")
        try folder("proj/src/deep")
        try write("{}", "node/package.json")
        try folder("xc/App.xcodeproj")
        try write("", "rust/Cargo.toml")
        try write("module x", "go/go.mod")
        try folder("plain/sub")
        let r = rules()
        for rel in ["proj", "proj/src/deep", "node", "xc", "rust", "go"] {
            XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/" + rel, rules: r), .projectFolder, rel)
        }
        XCTAssertNil(AIScanSafety.folderBlock(base.path + "/plain/sub", rules: r))
        XCTAssertEqual(AIScanSafety.hasProjectMarker(["a.txt", "Thing.xcworkspace"]), "Thing.xcworkspace")
        XCTAssertNil(AIScanSafety.hasProjectMarker(["package.json.txt", "git"]))
    }

    func testHomeFolderUnderGitDoesNotBlockDownloads() throws {
        // 有人把整个个人文件夹放进 git 管配置：不能因此把「下载」当成项目。
        try folder(".git")
        try folder("Downloads")
        XCTAssertNil(AIScanSafety.folderBlock(base.path + "/Downloads", rules: rules()))
    }

    func testExcludedTargetAndPrivateFoldersAreSkipped() throws {
        let r = rules {
            $0.exclusions = [self.base.path + "/Ex/"]
            $0.targetFolders = [self.base.path + "/Downloads/发票"]
            $0.privateFolders = [self.base.path + "/Secret"]
        }
        XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/Ex", rules: r), .excluded)
        XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/Ex/sub", rules: r), .excluded)
        XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/Downloads/发票", rules: r), .targetFolder)
        XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/Secret/a", rules: r), .privateFolder)
        XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/x/_private", rules: r), .privateFolder)
        XCTAssertEqual(AIScanSafety.folderBlock(base.path + "/私密/y", rules: r), .privateFolder)
        XCTAssertNil(AIScanSafety.folderBlock(base.path + "/Downloads", rules: r))
        XCTAssertNil(AIScanSafety.folderBlock(base.path + "/Example", rules: r), "「/Example」不在「/Ex」里面")
    }

    func testEntrySkipRules() {
        let r = rules { $0.exclusions = [self.base.path + "/Downloads/skip.pdf"] }
        let dir = base.path + "/Downloads"
        func skip(_ name: String, _ kind: AIEntryKind, hidden: Bool = false) -> AIScanSkip? {
            AIScanSafety.entrySkip(name: name, path: dir + "/" + name, kind: kind, isHiddenFlag: hidden, rules: r)
        }
        XCTAssertEqual(skip("link.pdf", .symlink), .symlink)
        XCTAssertEqual(skip("sub", .directory), .directory)
        XCTAssertEqual(skip("Foo.app", .package), .package)
        XCTAssertEqual(skip("fifo", .other), .notRegular)
        XCTAssertEqual(skip(".DS_Store", .regular), .hidden)
        XCTAssertEqual(skip("a.pdf", .regular, hidden: true), .hidden)
        XCTAssertEqual(skip("big.zip.crdownload", .regular), .inProgress)
        XCTAssertEqual(skip("movie.part", .regular), .inProgress)
        XCTAssertEqual(skip("skip.pdf", .regular), .excluded)
        XCTAssertNil(skip("发票.pdf", .regular))
    }

    func testOfflineVolumeDetection() {
        XCTAssertTrue(AIScanSafety.isOnOfflineVolume("/Volumes/ShiduoNoSuchDisk-\(UUID().uuidString)/Downloads"))
        XCTAssertFalse(AIScanSafety.isOnOfflineVolume(base.path))
        XCTAssertFalse(AIScanSafety.isOnOfflineVolume("/Volumes"))
    }

    // MARK: - 只读扫描：只看第一层的普通文件

    func testScanOnlyFirstLevelRegularFiles() throws {
        let downloads = try folder("Downloads")
        try write("hello", "Downloads/a.pdf")
        try write("note", "Downloads/b.txt")
        try write("x", "Downloads/.hidden")
        try write("inner", "Downloads/sub/inner.txt")
        try folder("Downloads/Foo.app/Contents")
        try FileManager.default.createSymbolicLink(atPath: downloads.path + "/link.pdf", withDestinationPath: downloads.path + "/a.pdf")
        try FileManager.default.createSymbolicLink(atPath: downloads.path + "/outside", withDestinationPath: "/etc")
        let scan = AIFolderScanner.scan(folder: downloads.path, rules: rules())
        XCTAssertEqual(scan.status, .ok)
        XCTAssertEqual(scan.candidates.map(\.name), ["a.pdf", "b.txt"])
        XCTAssertEqual(scan.skipped[.symlink], 2)
        XCTAssertEqual(scan.skipped[.hidden], 1)
        XCTAssertEqual((scan.skipped[.directory] ?? 0) + (scan.skipped[.package] ?? 0), 2)
        XCTAssertFalse(scan.candidates.contains { $0.path.contains("/sub/") })
        let a = try XCTUnwrap(scan.candidates.first)
        XCTAssertEqual(a.folder, downloads.path)
        XCTAssertEqual(a.ext, "pdf")
        XCTAssertEqual(a.size, 5)
        XCTAssertFalse(a.isCloudPlaceholder)
    }

    func testWatchedFolderThatIsSymlinkIsNotFollowed() throws {
        let real = try folder("Real")
        try write("a", "Real/a.pdf")
        let link = base.path + "/Linked"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real.path)
        let scan = AIFolderScanner.scan(folder: link, rules: rules())
        XCTAssertEqual(scan.status, .blocked(.symlink))
        XCTAssertTrue(scan.candidates.isEmpty)
    }

    func testScanBlockedFolderStatuses() throws {
        try folder("Downloads")
        let target = AIFolderScanner.scan(folder: base.path + "/Downloads",
                                          rules: rules { $0.targetFolders = [self.base.path + "/Downloads"] })
        XCTAssertEqual(target.status, .blocked(.targetFolder))
        XCTAssertTrue(target.candidates.isEmpty)
        XCTAssertEqual(AIFolderScanner.scan(folder: base.path + "/NoSuchFolder", rules: rules()).status, .missing)
        XCTAssertEqual(AIFolderScanner.scan(folder: "/Volumes/ShiduoNoSuchDisk-\(UUID().uuidString)/Downloads", rules: rules()).status, .offline)
        XCTAssertEqual(AIFolderScanner.scan(folder: "/System/Library", rules: AIScanRules(home: base.path)).status, .blocked(.systemPath))
        if base.path.hasPrefix("/var/") || base.path.hasPrefix("/private/") {
            XCTAssertEqual(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: AIScanRules(home: base.path)).status,
                           .blocked(.systemPath), "默认规则下临时目录（/var）也算系统目录")
        }
    }

    func testPermissionDeniedFolderIsLoggedAndSkipped() throws {
        let locked = try folder("Locked")
        try write("a", "Locked/a.pdf")
        chmod(locked.path, 0o000)
        restorePermissions.append(locked)
        let scan = AIFolderScanner.scan(folder: locked.path, rules: rules())
        XCTAssertEqual(scan.status, .permissionDenied)
        XCTAssertFalse(scan.notes.isEmpty)
        XCTAssertTrue(scan.candidates.isEmpty)
    }

    func testScanCanBeCancelled() throws {
        try write("a", "Downloads/a.pdf")
        let scan = AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules(), isCancelled: { true })
        XCTAssertTrue(scan.cancelled)
        XCTAssertTrue(scan.candidates.isEmpty)
    }

    func testFingerprintIsStableAndChangesWithContent() throws {
        let file = try write("v1", "Downloads/a.txt")
        let first = try XCTUnwrap(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules()).candidates.first)
        let again = try XCTUnwrap(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules()).candidates.first)
        XCTAssertEqual(first.fingerprint, again.fingerprint)
        let handle = try FileHandle(forWritingTo: file)
        handle.seekToEndOfFile()
        handle.write(Data("-more".utf8))
        try handle.close()
        let changed = try XCTUnwrap(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules()).candidates.first)
        XCTAssertNotEqual(changed.fingerprint, first.fingerprint)
        XCTAssertEqual(changed.identity, first.identity, "同一个文件（卷 + inode）")
        XCTAssertEqual(AIFingerprint.identity(ofFingerprint: first.fingerprint), first.identity)
        XCTAssertEqual(AIFingerprint.make(volume: "V", inode: 7, size: 9, modifiedNanos: 11), "V|7|9|11")
    }

    // MARK: - iCloud 占位：不读内容

    func testCloudPlaceholderIsNeverRead() throws {
        let file = try write("增值税电子发票 价税合计", "Downloads/scan.txt")
        var candidate = try XCTUnwrap(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules()).candidates.first)
        XCTAssertEqual(AITextExtractor.extract(candidate).method, .plainText)
        candidate.isCloudPlaceholder = true
        let extracted = AITextExtractor.extract(candidate, ocrText: "发票")
        XCTAssertEqual(extracted.method, .cloudSkipped)
        XCTAssertEqual(extracted.text, "")
        // 分类只看文件名，依据里说明。
        let facts = AIFileFacts(name: file.lastPathComponent, ext: "txt", text: extracted.text, textMethod: extracted.method,
                                isCloudPlaceholder: true)
        let result = AIClassifierL0.classify(facts, topics: starters)
        XCTAssertNil(result.topicID)
        XCTAssertTrue(result.reason.contains("只在云端"), result.reason)
        XCTAssertTrue(AIFolderScanner.isDataless(flags: 0x4000_0000))
        XCTAssertFalse(AIFolderScanner.isDataless(flags: 0))
        XCTAssertFalse(AIFolderScanner.isDataless(path: file.path))
    }

    // MARK: - 文字提取

    func testPlainTextIsCappedAndWhitespaceCollapsed() throws {
        let long = String(repeating: "发票  报销\n", count: 3000)
        try write(long, "Downloads/long.md")
        let candidate = try XCTUnwrap(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules()).candidates.first)
        let text = AITextExtractor.extract(candidate).text
        XCTAssertLessThanOrEqual(text.count, AITextExtractor.maxChars)
        XCTAssertGreaterThan(text.count, 100)
        XCTAssertFalse(text.contains("  "))
        XCTAssertFalse(text.contains("\n"))
    }

    func testTextDecoding() {
        XCTAssertEqual(AITextExtractor.decode(Data("合同".utf8)), "合同")
        // UTF-8 在多字节字中间被截断：去掉半个字。
        var cut = Data("发票".utf8)
        cut.append(Data("报".utf8).prefix(2))
        XCTAssertEqual(AITextExtractor.decode(cut), "发票")
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbData = try? XCTUnwrap("报价单".data(using: String.Encoding(rawValue: gb)))
        XCTAssertEqual(AITextExtractor.decode(gbData ?? Data()), "报价单")
        XCTAssertEqual(AITextExtractor.decode(Data()), "")
    }

    func testPDFTextExtraction() throws {
        let url = base.appendingPathComponent("Downloads/doc.pdf")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        let ctx = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        let attributed = NSAttributedString(string: "Invoice total amount", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.textPosition = CGPoint(x: 20, y: 100)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        try (data as Data).write(to: url)
        let candidate = try XCTUnwrap(AIFolderScanner.scan(folder: url.deletingLastPathComponent().path, rules: rules()).candidates.first)
        let extracted = AITextExtractor.extract(candidate)
        XCTAssertEqual(extracted.method, .pdf)
        XCTAssertTrue(extracted.text.lowercased().contains("invoice"), extracted.text)
    }

    func testImagesOnlyUseExistingOCRCache() throws {
        try write("not really a png", "Downloads/shot.png")
        let candidate = try XCTUnwrap(AIFolderScanner.scan(folder: base.path + "/Downloads", rules: rules()).candidates.first)
        XCTAssertEqual(AITextExtractor.extract(candidate).method, .none, "没有 OCR 缓存就只用文件名，不新跑 OCR")
        let cached = AITextExtractor.extract(candidate, ocrText: "电子发票 价税合计")
        XCTAssertEqual(cached.method, .ocrCache)
        XCTAssertEqual(cached.text, "电子发票 价税合计")
        // 引擎按 OCR 缓存的键（路径 + 修改时间）取。
        let key = OCRCacheKeys.key(path: candidate.path, modified: candidate.modified)
        let record = AIOrganizeEngine.classify(candidate, topics: starters, ocrTexts: [key: "电子发票 价税合计 税额"],
                                               source: { _ in nil }, now: Date())
        XCTAssertEqual(record.topicID, topic("invoice").id)
    }

    // MARK: - 脱敏

    func testRedaction() {
        let raw = "身份证 11010519491231002X 手机 13812345678 卡号 6222 0212 3456 7890 123 电话 +86 138-1234-5678 账号 6222021234567890123 金额 12345.67 日期 20241201 订单 A1234"
        let out = AIRedactor.redact(raw)
        for secret in ["11010519491231002X", "13812345678", "6222 0212 3456 7890 123", "138-1234-5678", "6222021234567890123"] {
            XCTAssertFalse(out.contains(secret), secret)
        }
        XCTAssertTrue(out.contains("12345.67"), "普通金额不动")
        XCTAssertTrue(out.contains("20241201"), "8 位日期不动")
        XCTAssertTrue(out.contains("A1234"))
        XCTAssertTrue(out.contains(AIRedactor.placeholder))
        XCTAssertEqual(AIRedactor.redact("没有数字"), "没有数字")
    }

    func testIndexStoresRedactedTextOnly() throws {
        let index = try memoryIndex()
        var r = record("v|1|2|3")
        r.summary = "联系人手机 13812345678"
        r.reason = "正文提到「110105194912310021」"
        index.upsert(r)
        let stored = try XCTUnwrap(index.record(fingerprint: "v|1|2|3"))
        XCTAssertFalse(stored.summary.contains("13812345678"))
        XCTAssertFalse(stored.reason.contains("110105194912310021"))
    }

    // MARK: - L0 分类器与判断依据

    func testClassifyByFileNameKeyword() {
        let result = AIClassifierL0.classify(AIFileFacts(name: "2024年12月电子发票.pdf", ext: "pdf"), topics: starters)
        XCTAssertEqual(result.topicID, topic("invoice").id)
        XCTAssertEqual(result.status, .pending)
        XCTAssertGreaterThanOrEqual(result.confidence, AIClassifierL0.confidentThreshold)
        XCTAssertTrue(result.reason.contains("文件名含"), result.reason)
        XCTAssertTrue(result.reason.contains("「发票」"), result.reason)
        XCTAssertTrue(result.keywords.contains("发票"))
    }

    func testClassifyByPinyinBothWays() {
        let pinyinName = AIClassifierL0.classify(AIFileFacts(name: "fapiao_2024.pdf", ext: "pdf"), topics: starters)
        XCTAssertEqual(pinyinName.topicID, topic("invoice").id)
        XCTAssertTrue(pinyinName.reason.contains("拼音") || pinyinName.reason.contains("文件名含"), pinyinName.reason)
        let quote = AITopic(name: "Quotes", keywords: ["baojia"])
        let chineseName = AIClassifierL0.classify(AIFileFacts(name: "客户报价.xlsx", ext: "xlsx"), topics: [quote])
        XCTAssertEqual(chineseName.topicID, quote.id)
        XCTAssertTrue(chineseName.reason.contains("拼音"), chineseName.reason)
        XCTAssertTrue(AIClassifierL0.pinyinMatches(fileName: "hetong-v2", keyword: "合同"))
        XCTAssertFalse(AIClassifierL0.pinyinMatches(fileName: "客户报价", keyword: "bj"), "太短的拼音不算")
    }

    func testClassifyByExtension() {
        let result = AIClassifierL0.classify(AIFileFacts(name: "Foo-1.2.dmg", ext: "dmg"), topics: starters)
        XCTAssertEqual(result.topicID, topic("installer").id)
        XCTAssertEqual(result.status, .pending)
        XCTAssertTrue(result.reason.contains(".dmg"), result.reason)
    }

    func testClassifyByText() {
        let facts = AIFileFacts(name: "scan001.pdf", ext: "pdf", text: "增值税电子普通发票 价税合计 税额 ¥120", textMethod: .pdf)
        let result = AIClassifierL0.classify(facts, topics: starters)
        XCTAssertEqual(result.topicID, topic("invoice").id)
        XCTAssertEqual(result.status, .pending)
        XCTAssertTrue(result.reason.contains("正文提到"), result.reason)
        XCTAssertTrue(result.summary.hasPrefix("增值税"))
    }

    func testExcludeWordsBlockTopic() {
        var invoice = topic("invoice")
        invoice.excludeWords = ["模板"]
        let result = AIClassifierL0.classify(AIFileFacts(name: "发票模板.docx", ext: "docx"), topics: [invoice])
        XCTAssertNil(result.topicID)
        XCTAssertEqual(result.status, .uncertain)
        let score = AIClassifierL0.score(AIFileFacts(name: "发票模板.docx", ext: "docx"), topic: invoice)
        XCTAssertEqual(score.excludedBy, "模板")
        XCTAssertEqual(score.score, 0)
    }

    func testAmbiguousGoesToUncertainWithBothTopics() {
        let result = AIClassifierL0.classify(AIFileFacts(name: "合同发票.pdf", ext: "pdf"), topics: starters)
        XCTAssertEqual(result.status, .uncertain)
        XCTAssertNotNil(result.topicID)
        XCTAssertTrue(result.reason.contains("也可能是"), result.reason)
    }

    func testNoMatchIsUncertainWithoutTopic() {
        let result = AIClassifierL0.classify(AIFileFacts(name: "random.bin", ext: "bin"), topics: starters)
        XCTAssertNil(result.topicID)
        XCTAssertEqual(result.status, .uncertain)
        XCTAssertEqual(result.confidence, 0)
        XCTAssertTrue(result.reason.contains("没有匹配到任何主题"), result.reason)
        XCTAssertEqual(AIClassifierL0.classify(AIFileFacts(name: "a.pdf", ext: "pdf"), topics: []).topicID, nil)
    }

    func testWeakEvidenceIsUncertain() {
        // 只有正文里一个词：拿不准。
        let facts = AIFileFacts(name: "scan.pdf", ext: "pdf", text: "本协议一式两份", textMethod: .pdf)
        let result = AIClassifierL0.classify(facts, topics: starters)
        XCTAssertEqual(result.topicID, topic("contract").id)
        XCTAssertEqual(result.status, .uncertain)
        XCTAssertTrue(result.reason.contains("依据不多"), result.reason)
    }

    func testShortASCIIKeywordsNeedWordBoundary() {
        XCTAssertFalse(AIClassifierL0.contains("email draft", "ai"))
        XCTAssertTrue(AIClassifierL0.contains("ai logo", "ai"))
        XCTAssertTrue(AIClassifierL0.contains("my-ai.png", "ai"))
        XCTAssertTrue(AIClassifierL0.contains("我的发票", "发票"))
        XCTAssertTrue(AIClassifierL0.contains("screenshots", "screenshot"))
    }

    func testDownloadSourceInReason() {
        var facts = AIFileFacts(name: "报价.xlsx", ext: "xlsx")
        facts.sourceName = "微信"
        facts.sourceAliases = ["wechat", "weixin"]
        let plain = AIClassifierL0.classify(facts, topics: starters)
        XCTAssertTrue(plain.reason.contains("来自微信"), plain.reason)
        let wechatTopic = AITopic(name: "微信文件", keywords: ["wechat"])
        let boosted = AIClassifierL0.score(facts, topic: wechatTopic)
        XCTAssertTrue(boosted.hits.contains(.sourceMatch("微信")))
    }

    func testDescriptionWordsHelp() {
        XCTAssertEqual(AIClassifierL0.descriptionWords("客户的报价单、和合同"), ["客户", "报价单", "合同"])
        let t = AITopic(name: "Sales", detail: "客户的报价单")
        let result = AIClassifierL0.score(AIFileFacts(name: "报价单-最终版.xlsx", ext: "xlsx"), topic: t)
        XCTAssertTrue(result.hits.contains(.descriptionWord("报价单")))
        XCTAssertGreaterThan(result.score, 0)
    }

    func testReasonIsRedacted() {
        let t = AITopic(name: "号码", keywords: ["13812345678"])
        let result = AIClassifierL0.classify(AIFileFacts(name: "13812345678.txt", ext: "txt"), topics: [t])
        XCTAssertFalse(result.reason.contains("13812345678"), result.reason)
    }

    func testLenientStatus() {
        XCTAssertEqual(AIFileStatus.lenient("confirmed"), .confirmed)
        XCTAssertEqual(AIFileStatus.lenient("moved"), .uncertain, "以后版本的状态不当成已确认")
        XCTAssertEqual(AIFileStatus.lenient(nil), .uncertain)
        XCTAssertTrue(AIFileStatus.never.isDecided)
        XCTAssertFalse(AIFileStatus.pending.isDecided)
    }

    // MARK: - 索引

    func testIndexBasics() throws {
        let index = try memoryIndex()
        let topicID = UUID()
        index.upsert(record("v|1|10|1", topic: topicID))
        index.upsert(record("v|2|10|1", path: "/x/b.pdf"))
        XCTAssertEqual(index.allRecords().count, 2)
        XCTAssertEqual(index.record(identity: "v|1")?.topicID, topicID)
        index.setStatus(.confirmed, fingerprints: ["v|1|10|1"])
        XCTAssertEqual(index.record(fingerprint: "v|1|10|1")?.status, .confirmed)
        XCTAssertEqual(index.record(fingerprint: "v|1|10|1")?.topicID, topicID, "确认不改主题")
        let other = UUID()
        index.setStatus(.confirmed, fingerprints: ["v|2|10|1"], topicID: other)
        XCTAssertEqual(index.record(fingerprint: "v|2|10|1")?.topicID, other)
        index.updatePath(fingerprint: "v|2|10|1", path: "/y/c.pdf", name: "c.pdf", folder: "/y")
        XCTAssertEqual(index.record(fingerprint: "v|2|10|1")?.folder, "/y")
        XCTAssertEqual(index.records(statuses: [.pending]).count, 0)
    }

    func testRemoveUnseenKeepsDecisions() throws {
        let index = try memoryIndex()
        index.upsert(record("v|1|1|1", status: .pending))
        index.upsert(record("v|2|1|1", status: .confirmed))
        index.upsert(record("v|3|1|1", status: .never))
        index.upsert(record("v|4|1|1", status: .uncertain))
        index.upsert(record("v|5|1|1", folder: "/other", status: .pending))
        XCTAssertEqual(index.removeUnseenUndecided(folder: "/x", seen: ["v|4|1|1"]), 1)
        XCTAssertEqual(Set(index.allRecords().map(\.fingerprint)), ["v|2|1|1", "v|3|1|1", "v|4|1|1", "v|5|1|1"])
    }

    func testTopicRemovedResetsSuggestions() throws {
        let index = try memoryIndex()
        let t = UUID()
        index.upsert(record("v|1|1|1", topic: t, status: .pending))
        index.upsert(record("v|2|1|1", topic: t, status: .confirmed))
        index.topicRemoved(t)
        XCTAssertNil(index.record(fingerprint: "v|1|1|1"))
        let kept = try XCTUnwrap(index.record(fingerprint: "v|2|1|1"))
        XCTAssertNil(kept.topicID)
        XCTAssertEqual(kept.status, .uncertain)
        index.upsert(record("v|3|1|1", status: .uncertain))
        index.resetUndecided()
        XCTAssertTrue(index.allRecords().isEmpty, "重新判断：没做过决定的（含主题被删后回到待确认的）都清掉")
    }

    func testIndexReadsUnknownAndNewerData() throws {
        let path = base.appendingPathComponent("ai-index.sqlite").path
        do {
            let index = try XCTUnwrap(AIIndex(path: path))
            XCTAssertTrue(index.executeForTesting("INSERT INTO files(fingerprint, identity, path, folder, name, status) VALUES('v|9|1|1', 'v|9', '/x/a', '/x', 'a', 'moved-in-v3')"))
            XCTAssertTrue(index.executeForTesting("INSERT INTO suppress(kind, value) VALUES('regex', '.*')"))
            XCTAssertTrue(index.executeForTesting("ALTER TABLE files ADD COLUMN embedding BLOB"))
            XCTAssertTrue(index.executeForTesting("PRAGMA user_version = 7"))
            index.addSuppress(.namePattern, value: "*.torrent")
            index.addSuppress(.namePattern, value: "*.torrent")
        }
        let reopened = try XCTUnwrap(AIIndex(path: path), "更新版本的索引也能打开")
        XCTAssertEqual(reopened.record(fingerprint: "v|9|1|1")?.status, .uncertain)
        XCTAssertEqual(reopened.suppressRules().map(\.value), ["*.torrent"], "认不出的规则类型跳过，同一条规则只存一份")
        let rule = try XCTUnwrap(reopened.suppressRules().first)
        reopened.removeSuppress(id: rule.id)
        XCTAssertTrue(reopened.suppressRules().isEmpty)
    }

    func testSuppressLogic() {
        let c = AIScanCandidate(path: "/U/Downloads/Movie.TORRENT", name: "Movie.TORRENT", ext: "torrent", folder: "/U/Downloads",
                                size: 1, modified: Date(), fingerprint: "v|1|1|1", identity: "v|1", isCloudPlaceholder: false)
        func rule(_ kind: AISuppressKind, _ value: String) -> AISuppressRule { AISuppressRule(id: 1, kind: kind, value: value, created: Date()) }
        XCTAssertTrue(AISuppressLogic.isSuppressed(c, rules: [rule(.file, "v|1")]))
        XCTAssertFalse(AISuppressLogic.isSuppressed(c, rules: [rule(.file, "v|2")]))
        XCTAssertTrue(AISuppressLogic.isSuppressed(c, rules: [rule(.namePattern, "*.torrent")]))
        XCTAssertFalse(AISuppressLogic.isSuppressed(c, rules: [rule(.namePattern, "*.pdf")]))
        XCTAssertTrue(AISuppressLogic.isSuppressed(c, rules: [rule(.folder, "/U/Downloads/")]))
        XCTAssertFalse(AISuppressLogic.isSuppressed(c, rules: [rule(.folder, "/U/Down")]))
        XCTAssertFalse(AISuppressLogic.isSuppressed(c, rules: []))
    }

    func testScanPlannerDecisions() {
        let c = AIScanCandidate(path: "/x/new.pdf", name: "new.pdf", ext: "pdf", folder: "/x", size: 1, modified: Date(),
                                fingerprint: "v|1|2|3", identity: "v|1", isCloudPlaceholder: false)
        XCTAssertEqual(AIScanPlanner.decide(c, byFingerprint: record("v|1|2|3", path: "/x/new.pdf"), byIdentity: nil, rules: []),
                       .unchanged(pathChanged: false))
        XCTAssertEqual(AIScanPlanner.decide(c, byFingerprint: record("v|1|2|3", path: "/x/old.pdf"), byIdentity: nil, rules: []),
                       .unchanged(pathChanged: true))
        let decided = record("v|1|2|0", status: .ignored)
        XCTAssertEqual(AIScanPlanner.decide(c, byFingerprint: nil, byIdentity: decided, rules: []), .carryOver(decided))
        XCTAssertEqual(AIScanPlanner.decide(c, byFingerprint: nil, byIdentity: record("v|1|2|0", status: .pending), rules: []), .classify)
        let never = AISuppressRule(id: 1, kind: .file, value: "v|1", created: Date())
        XCTAssertEqual(AIScanPlanner.decide(c, byFingerprint: nil, byIdentity: nil, rules: [never]), .suppressed)
        XCTAssertEqual(AIScanPlanner.decide(c, byFingerprint: nil, byIdentity: nil, rules: []), .classify)
    }

    // MARK: - 整个流程：从不动文件

    private func makeDownloads() throws -> URL {
        let downloads = try folder("Downloads")
        try write("增值税电子发票 价税合计 税额", "Downloads/scan001.txt")
        try write("x", "Downloads/2024年12月电子发票.pdf")
        try write("x", "Downloads/Foo-1.2.dmg")
        try write("x", "Downloads/random.bin")
        try write("x", "Downloads/sub/合同.pdf")
        try write("x", "Downloads/.hidden发票.pdf")
        return downloads
    }

    func testEngineAndDecisionsNeverTouchFiles() throws {
        let downloads = try makeDownloads()
        try FileManager.default.createSymbolicLink(atPath: downloads.path + "/link.pdf", withDestinationPath: downloads.path + "/Foo-1.2.dmg")
        let before = snapshot(base)
        let index = try memoryIndex()
        let report = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(report.classified, 4)
        XCTAssertEqual(snapshot(base), before, "扫描、提取、分类不改任何文件")
        // 用户的决定也只改索引。
        let records = index.allRecords()
        index.setStatus(.confirmed, fingerprints: records.map(\.fingerprint))
        index.setStatus(.confirmed, fingerprints: [records[0].fingerprint], topicID: topic("contract").id)
        index.setStatus(.ignored, fingerprints: [records[1].fingerprint])
        index.addSuppress(.file, value: records[2].identity)
        index.setStatus(.never, fingerprints: [records[2].fingerprint])
        XCTAssertEqual(snapshot(base), before, "确认 / 改主题 / 忽略 / 不再建议都不动文件")
        XCTAssertFalse(records.contains { $0.path.contains("/sub/") || $0.name.hasPrefix(".") || $0.name == "link.pdf" })
    }

    func testEngineClassifiesAndGroups() throws {
        let downloads = try makeDownloads()
        let index = try memoryIndex()
        _ = AIOrganizeEngine.run(folders: [downloads.path, downloads.path + "/"], rules: rules(), topics: starters, index: index,
                                 source: { _ in nil })
        let byName = Dictionary(uniqueKeysWithValues: index.allRecords().map { ($0.name, $0) })
        XCTAssertEqual(byName.count, 4, "同一个文件夹写两遍只扫一次")
        XCTAssertEqual(byName["scan001.txt"]?.topicID, topic("invoice").id)
        XCTAssertEqual(byName["2024年12月电子发票.pdf"]?.topicID, topic("invoice").id)
        XCTAssertEqual(byName["Foo-1.2.dmg"]?.topicID, topic("installer").id)
        XCTAssertNil(byName["random.bin"]?.topicID)
        XCTAssertEqual(byName["random.bin"]?.status, .uncertain)
        let groups = AIOrganizeEngine.group(index.allRecords(), topics: starters)
        XCTAssertEqual(groups.byTopic.map(\.topic.builtinID), ["invoice", "installer"])
        XCTAssertEqual(groups.byTopic.first?.records.count, 2)
        XCTAssertEqual(groups.uncertain.map(\.name), ["random.bin"])
        // 主题被删掉的建议算拿不准。
        let withoutInstaller = starters.filter { $0.builtinID != "installer" }
        XCTAssertTrue(AIOrganizeEngine.group(index.allRecords(), topics: withoutInstaller).uncertain.contains { $0.name == "Foo-1.2.dmg" })
    }

    func testEngineDoesNotReclassifyUnchangedFiles() throws {
        let downloads = try makeDownloads()
        let index = try memoryIndex()
        let first = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(first.classified, 4)
        let second = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(second.classified, 0)
        XCTAssertEqual(second.unchanged, 4)
        try overwrite(downloads.appendingPathComponent("random.bin"), "changed content")
        let third = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(third.classified, 1)
        XCTAssertEqual(third.unchanged, 3)
        XCTAssertEqual(index.allRecords().count, 4, "旧版本的记录换成新的，不留两条")
    }

    func testEngineCarriesOverDecisionsWhenFileChanges() throws {
        let downloads = try makeDownloads()
        let index = try memoryIndex()
        _ = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        let dmg = try XCTUnwrap(index.allRecords().first { $0.name == "Foo-1.2.dmg" })
        let bin = try XCTUnwrap(index.allRecords().first { $0.name == "random.bin" })
        index.setStatus(.confirmed, fingerprints: [dmg.fingerprint])
        index.addSuppress(.file, value: bin.identity)
        index.setStatus(.never, fingerprints: [bin.fingerprint])
        try overwrite(downloads.appendingPathComponent("Foo-1.2.dmg"), "v2 of the installer")
        try overwrite(downloads.appendingPathComponent("random.bin"), "v2")
        let report = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(report.classified, 0)
        XCTAssertEqual(report.carriedOver, 2)
        let all = index.allRecords()
        XCTAssertEqual(all.filter { $0.identity == dmg.identity }.map(\.status), [.confirmed])
        XCTAssertEqual(all.filter { $0.identity == bin.identity }.map(\.status), [.never])
    }

    func testEngineSkipsSuppressedNamePatterns() throws {
        let downloads = try makeDownloads()
        let index = try memoryIndex()
        index.addSuppress(.namePattern, value: "*.BIN")
        let report = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(report.suppressed, 1)
        XCTAssertFalse(index.allRecords().contains { $0.name == "random.bin" })
    }

    func testEngineSkipsTargetAndProjectFoldersAndKeepsGoingAfterErrors() throws {
        let downloads = try makeDownloads()
        let target = try folder("Invoices")
        try write("x", "Invoices/已整理发票.pdf")
        try folder("Code/.git")
        try write("x", "Code/发票.pdf")
        let locked = try folder("Locked")
        try write("x", "Locked/发票.pdf")
        chmod(locked.path, 0o000)
        restorePermissions.append(locked)
        var invoice = topic("invoice")
        invoice.targetPath = target.path
        let topics = [invoice] + starters.filter { $0.builtinID != "invoice" }
        let r = AIOrganizeEngine.rules(settings: AIOrganizeSettings(watchedFolders: []), topics: topics, home: base.path)
        XCTAssertEqual(r.targetFolders, [target.path])
        var testRules = rules()
        testRules.targetFolders = r.targetFolders
        let index = try memoryIndex()
        let report = AIOrganizeEngine.run(folders: [locked.path, target.path, base.path + "/Code", downloads.path],
                                          rules: testRules, topics: topics, index: index, source: { _ in nil })
        XCTAssertEqual(report.folders.map(\.status), [.permissionDenied, .blocked(.targetFolder), .blocked(.projectFolder), .ok])
        XCTAssertEqual(report.classified, 4, "前面的文件夹读不了 / 跳过，不影响后面的")
        XCTAssertFalse(report.notes.isEmpty)
        XCTAssertFalse(index.allRecords().contains { $0.folder != downloads.path })
    }

    func testCancelledOrOfflineScanKeepsRecords() throws {
        let downloads = try makeDownloads()
        let index = try memoryIndex()
        index.upsert(record("v|99|1|1", path: downloads.path + "/gone.pdf", folder: downloads.path, status: .pending))
        let offlineFolder = "/Volumes/ShiduoNoSuchDisk-\(UUID().uuidString)/Downloads"
        index.upsert(record("w|1|1|1", path: offlineFolder + "/a.pdf", folder: offlineFolder, status: .pending))
        let flag = AICancelFlag()
        flag.cancel()
        let cancelled = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index,
                                             source: { _ in nil }, cancel: flag)
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertNotNil(index.record(fingerprint: "v|99|1|1"), "取消时不删记录")
        let offline = AIOrganizeEngine.run(folders: [offlineFolder], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertEqual(offline.folders.first?.status, .offline)
        XCTAssertNotNil(index.record(fingerprint: "w|1|1|1"), "硬盘断开不删记录")
        // 完整扫完在线的文件夹：已经不在的、没做过决定的建议清掉。
        _ = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index, source: { _ in nil })
        XCTAssertNil(index.record(fingerprint: "v|99|1|1"))
    }

    func testEngineUsesDownloadSource() throws {
        let downloads = try folder("Downloads")
        try write("x", "Downloads/报价.xlsx")
        let index = try memoryIndex()
        _ = AIOrganizeEngine.run(folders: [downloads.path], rules: rules(), topics: starters, index: index,
                                 source: { _ in SourceCatalog.source(id: "wechat") })
        let r = try XCTUnwrap(index.allRecords().first)
        XCTAssertTrue(r.reason.contains("来自"), r.reason)
    }

    func testCancelFlag() {
        let flag = AICancelFlag()
        XCTAssertFalse(flag.isCancelled)
        flag.cancel()
        XCTAssertTrue(flag.isCancelled)
    }
}
