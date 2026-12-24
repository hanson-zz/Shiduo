import XCTest

/// 「AI 整理」页改版（A.1）：左栏筛选和计数、排序、键盘审阅（1–9）、动作之后选中移到下一个、
/// 移到废纸篓前的指纹复查、⌘Z 放回时的路径（被占了加数字、绝不覆盖）。
final class AIOrganizeReviewTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("shiduo-ai-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - 工具

    private let invoice = AITopic(name: "发票报销")
    private let contract = AITopic(name: "合同")
    private let shots = AITopic(name: "截图")

    private var topics: [AITopic] { [invoice, contract, shots] }

    private func record(_ name: String, topic: AITopic? = nil, status: AIFileStatus = .pending,
                        confidence: Double = 0.5, size: Int64 = 10, modifiedSeconds: Int64 = 1_000,
                        folder: String = "/Users/me/Downloads") -> AIIndexRecord {
        let inode = UInt64(name.unicodeScalars.reduce(UInt32(7)) { $0 &* 31 &+ $1.value })
        let fp = AIFingerprint.make(volume: "VOL", inode: inode, size: size, modifiedNanos: modifiedSeconds * 1_000_000_000)
        return AIIndexRecord(fingerprint: fp, identity: AIFingerprint.identity(volume: "VOL", inode: inode),
                             path: folder + "/" + name, folder: folder, name: name, topicID: topic?.id,
                             confidence: confidence, summary: "", keywords: [], reason: "", status: status,
                             layer: 0, isCloudPlaceholder: false, updated: Date())
    }

    private func rows(_ records: [AIIndexRecord]) -> [AIReviewRow] {
        records.map { AIReviewRow(record: $0, topics: topics, folderName: ($0.folder as NSString).lastPathComponent) }
    }

    // MARK: - 筛选和计数

    func testFilterBuckets() {
        let deleted = AITopic(name: "已删的主题")
        let list = [
            record("a.pdf", topic: invoice),
            record("b.pdf", topic: invoice, status: .uncertain),
            record("c.doc", topic: contract),
            record("d.png", topic: deleted),          // 主题已删 → 待确认
            record("e.png"),                          // 没主题的 pending → 待确认
            record("f.pdf", topic: invoice, status: .confirmed),
            record("g.pdf", status: .ignored),
            record("h.pdf", status: .never),
        ]
        XCTAssertEqual(AIReviewLogic.records(list, filter: .all, topics: topics).map(\.name), ["a.pdf", "b.pdf", "c.doc", "d.png", "e.png"])
        XCTAssertEqual(AIReviewLogic.records(list, filter: .topic(invoice.id), topics: topics).map(\.name), ["a.pdf"])
        XCTAssertEqual(AIReviewLogic.records(list, filter: .uncertain, topics: topics).map(\.name), ["b.pdf", "d.png", "e.png"])
        XCTAssertEqual(AIReviewLogic.records(list, filter: .handled, topics: topics).map(\.name), ["f.pdf", "g.pdf", "h.pdf"])

        let counts = AIReviewLogic.counts(list, topics: topics)
        XCTAssertEqual(counts.all, 5)
        XCTAssertEqual(counts.uncertain, 3)
        XCTAssertEqual(counts.handled, 3)
        XCTAssertEqual(counts.count(.topic(invoice.id)), 1)
        XCTAssertEqual(counts.count(.topic(contract.id)), 1)
        XCTAssertEqual(counts.count(.topic(shots.id)), 0)
        // 全部建议 = 各主题 + 待确认。
        XCTAssertEqual(counts.all, counts.uncertain + counts.byTopic.values.reduce(0, +))
    }

    func testDeletedTopicFilterFallsBackToAll() {
        let gone = AITopic(name: "旧")
        XCTAssertEqual(AIReviewLogic.validFilter(.topic(gone.id), topics: topics), .all)
        XCTAssertEqual(AIReviewLogic.validFilter(.topic(invoice.id), topics: topics), .topic(invoice.id))
        XCTAssertEqual(AIReviewLogic.validFilter(.handled, topics: topics), .handled)
    }

    // MARK: - 键盘

    func testDigitMapsToSidebarTopicOrder() {
        XCTAssertEqual(AIReviewLogic.topic(forDigit: 1, topics: topics)?.id, invoice.id)
        XCTAssertEqual(AIReviewLogic.topic(forDigit: 3, topics: topics)?.id, shots.id)
        XCTAssertNil(AIReviewLogic.topic(forDigit: 4, topics: topics))
        XCTAssertNil(AIReviewLogic.topic(forDigit: 0, topics: topics))
        XCTAssertNil(AIReviewLogic.topic(forDigit: 10, topics: topics))
        let many = (1...12).map { AITopic(name: "主题\($0)") }
        XCTAssertEqual(AIReviewLogic.topic(forDigit: 9, topics: many)?.name, "主题9")
    }

    func testDigitFromCharacters() {
        XCTAssertEqual(AIReviewLogic.digit(from: "1"), 1)
        XCTAssertEqual(AIReviewLogic.digit(from: "9"), 9)
        XCTAssertNil(AIReviewLogic.digit(from: "0"))
        XCTAssertNil(AIReviewLogic.digit(from: "12"))
        XCTAssertNil(AIReviewLogic.digit(from: "a"))
        XCTAssertNil(AIReviewLogic.digit(from: ""))
    }

    // MARK: - 动作之后的选中

    func testSelectionMovesToNextAfterAction() {
        let old = ["a", "b", "c", "d"]
        // 处理了 b（从列表里消失）→ 选中 c。
        XCTAssertEqual(AIReviewLogic.selectionAfterAction(acted: ["b"], oldOrder: old, newOrder: ["a", "c", "d"]), "c")
        // 处理的还留在列表里（已处理页）→ 照样往下走。
        XCTAssertEqual(AIReviewLogic.selectionAfterAction(acted: ["b"], oldOrder: old, newOrder: old), "c")
        // 处理了最后一个 → 往前找。
        XCTAssertEqual(AIReviewLogic.selectionAfterAction(acted: ["d"], oldOrder: old, newOrder: ["a", "b", "c"]), "c")
        // 多选（不连续）：从最后一个被处理的往下。
        XCTAssertEqual(AIReviewLogic.selectionAfterAction(acted: ["a", "c"], oldOrder: old, newOrder: ["b", "d"]), "d")
        // 下一个也被别的原因去掉了 → 再往下。
        XCTAssertEqual(AIReviewLogic.selectionAfterAction(acted: ["a"], oldOrder: old, newOrder: ["c", "d"]), "c")
        // 全处理完 → 没有选中。
        XCTAssertNil(AIReviewLogic.selectionAfterAction(acted: Set(old), oldOrder: old, newOrder: []))
        // 被处理的不在旧列表里 → 选新列表第一个。
        XCTAssertEqual(AIReviewLogic.selectionAfterAction(acted: ["x"], oldOrder: old, newOrder: old), "a")
    }

    // MARK: - 排序

    func testSortByEachColumnIsStable() {
        let list = rows([
            record("文件10.pdf", topic: contract, confidence: 0.9, modifiedSeconds: 300),
            record("文件2.pdf", topic: invoice, confidence: 0.9, modifiedSeconds: 100),
            record("b.png", confidence: 0.3, modifiedSeconds: 200, folder: "/Users/me/Desktop"),
            record("a.png", topic: shots, confidence: 0.6, modifiedSeconds: 200),
        ])
        func names(_ key: AIReviewSortKey, _ ascending: Bool) -> [String] {
            AIReviewLogic.sorted(list, by: AIReviewSort(key: key, ascending: ascending)).map(\.name)
        }
        // 名字按访达规则（数字按大小）。
        XCTAssertEqual(names(.name, true), ["a.png", "b.png", "文件2.pdf", "文件10.pdf"])
        // 主题按左栏顺序，没主题的排最后。
        XCTAssertEqual(names(.topic, true), ["文件2.pdf", "文件10.pdf", "a.png", "b.png"])
        // 置信度同为 0.9 时按名字。没主题的置信度当 0。
        XCTAssertEqual(names(.confidence, false), ["文件2.pdf", "文件10.pdf", "a.png", "b.png"])
        XCTAssertEqual(names(.modified, false), ["文件10.pdf", "a.png", "b.png", "文件2.pdf"])
        XCTAssertEqual(names(.folder, true), ["b.png", "a.png", "文件2.pdf", "文件10.pdf"])
        // 同样的数据每次同样的顺序。
        XCTAssertEqual(names(.modified, false), names(.modified, false))
    }

    func testSortRawRoundTripAndDefault() {
        let sort = AIReviewSort(key: .modified, ascending: true)
        XCTAssertEqual(AIReviewSort(raw: sort.raw), sort)
        XCTAssertEqual(AIReviewSort(raw: "garbage"), .default)
        XCTAssertEqual(AIReviewSort(raw: "name:sideways"), .default)
        XCTAssertEqual(AIReviewSort.default.key, .confidence)
        XCTAssertFalse(AIReviewSort.default.ascending)
    }

    func testFingerprintParts() throws {
        let fp = AIFingerprint.make(volume: "V", inode: 7, size: 1234, modifiedNanos: 1_700_000_000_500_000_000)
        let parts = try XCTUnwrap(AIFingerprint.parts(fp))
        XCTAssertEqual(parts.size, 1234)
        XCTAssertEqual(parts.modified.timeIntervalSince1970, 1_700_000_000.5, accuracy: 0.001)
        XCTAssertNil(AIFingerprint.parts("V|7"))
        XCTAssertNil(AIFingerprint.parts("V|7|x|y"))
        let row = AIReviewRow(record: record("x.pdf", size: 99, modifiedSeconds: 5), topics: topics, folderName: "下载")
        XCTAssertEqual(row.size, 99)
        XCTAssertEqual(row.modified?.timeIntervalSince1970, 5)
    }

    // MARK: - 移到废纸篓：复查

    func testTrashCheck() {
        let ok = AIFileSnapshot(fingerprint: "F", isRegular: true, isDataless: false)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: "F", current: ok), .ok)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: "F", current: nil), .missing)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: "OLD", current: ok), .changed)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: "F",
                                          current: AIFileSnapshot(fingerprint: "F", isRegular: false, isDataless: false)), .notRegular)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: "F",
                                          current: AIFileSnapshot(fingerprint: "F", isRegular: true, isDataless: true)), .cloudOnly)
    }

    /// 真实文件：扫描算出的指纹和移到废纸篓前复查算出的一样；文件改过、换成别的文件后复查不通过。
    func testSnapshotMatchesScannerAndDetectsChanges() throws {
        let url = base.appendingPathComponent("报告.pdf")
        try Data("one".utf8).write(to: url)
        var rules = AIScanRules(home: base.path)
        rules.systemRoots = AIScanSafety.defaultSystemRoots.filter { $0 != "/var" && $0 != "/private" }
        let scan = AIFolderScanner.scan(folder: base.path, rules: rules)
        let candidate = try XCTUnwrap(scan.candidates.first { $0.name == "报告.pdf" })
        let snapshot = try XCTUnwrap(AITrashLogic.snapshot(path: url.path))
        XCTAssertEqual(snapshot.fingerprint, candidate.fingerprint)
        XCTAssertTrue(snapshot.isRegular)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: candidate.fingerprint, current: snapshot), .ok)

        // 内容改了（大小变了）。
        try Data("changed content".utf8).write(to: url)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: candidate.fingerprint,
                                          current: AITrashLogic.snapshot(path: url.path)), .changed)

        // 路径上换成了文件夹。
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: candidate.fingerprint,
                                          current: AITrashLogic.snapshot(path: url.path)), .notRegular)

        // 不在了。
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(AITrashLogic.check(expectedFingerprint: candidate.fingerprint,
                                          current: AITrashLogic.snapshot(path: url.path)), .missing)
    }

    // MARK: - ⌘Z 放回的路径

    func testRestoreTargetNeverOverwrites() {
        var taken: Set<String> = []
        let exists: (String) -> Bool = { taken.contains($0) }
        XCTAssertEqual(AITrashLogic.restoreTarget(original: "/d/报告.pdf", exists: exists), "/d/报告.pdf")
        taken = ["/d/报告.pdf"]
        XCTAssertEqual(AITrashLogic.restoreTarget(original: "/d/报告.pdf", exists: exists), "/d/报告 2.pdf")
        taken = ["/d/报告.pdf", "/d/报告 2.pdf"]
        XCTAssertEqual(AITrashLogic.restoreTarget(original: "/d/报告.pdf", exists: exists), "/d/报告 3.pdf")
        taken = ["/d/README"]
        XCTAssertEqual(AITrashLogic.restoreTarget(original: "/d/README", exists: exists), "/d/README 2")
        taken = ["/d/.env"]
        XCTAssertEqual(AITrashLogic.restoreTarget(original: "/d/.env", exists: exists), "/d/.env 2")
        taken = ["/d/a.tar.gz"]
        XCTAssertEqual(AITrashLogic.restoreTarget(original: "/d/a.tar.gz", exists: exists), "/d/a.tar 2.gz")
    }

    /// 真实磁盘：原位置被同名新文件占了，放回时用加数字的名字，新文件原封不动。
    func testRestoreTargetOnDisk() throws {
        let original = base.appendingPathComponent("合同.doc")
        try Data("new file".utf8).write(to: original)
        let target = AITrashLogic.restoreTarget(original: original.path) { FileManager.default.fileExists(atPath: $0) }
        XCTAssertEqual((target as NSString).lastPathComponent, "合同 2.doc")
        let parked = base.appendingPathComponent("parked.doc")
        try Data("old file".utf8).write(to: parked)
        try FileManager.default.moveItem(atPath: parked.path, toPath: target)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "new file")
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "old file")
    }
}
