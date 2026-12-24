import Foundation

// 拾掇 Pro「AI 智能整理」：一次扫描的全过程（扫描 → 提取 → 分类 → 写索引）。单元测试也编译这个文件。
// 全程只读用户的文件：不移动、不改名、不删除、不写扩展属性。写的只有拾掇自己的索引。

/// 一次扫描的结果。
struct AIScanReport: Equatable {
    var folders: [AIFolderScan] = []
    /// 这次新分类的文件数。
    var classified = 0
    /// 指纹没变、没重新分类的文件数。
    var unchanged = 0
    /// 沿用以前决定的文件数。
    var carriedOver = 0
    /// 被「以后不再建议」挡住的文件数。
    var suppressed = 0
    var cancelled = false
    var startedAt = Date()
    var finishedAt: Date?

    var notes: [String] { folders.flatMap(\.notes) }
}

/// 一个主题下的建议。
struct AITopicGroup: Identifiable, Equatable {
    var topic: AITopic
    var records: [AIIndexRecord]
    var id: UUID { topic.id }
}

struct AIGroupedSuggestions: Equatable {
    var byTopic: [AITopicGroup]
    var uncertain: [AIIndexRecord]
}

/// 可以从别的线程设置的取消标记。
final class AICancelFlag {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock(); value = true; lock.unlock()
    }
}

enum AIOrganizeEngine {
    /// 读下载来源（扩展属性，只读；云端占位的扩展属性在本机，不会触发下载）。测试里可以换掉。
    static func defaultSource(_ path: String) -> DownloadSource? {
        let froms = ExtendedAttributes.whereFroms(atPath: path)
        if let source = SourceCatalog.classify(whereFroms: froms) { return source }
        return SourceCatalog.source(forAgent: ExtendedAttributes.quarantineAgent(atPath: path))
    }

    /// ocrTexts：拾掇 OCR 缓存（键见 OCRCacheKeys），只读里面已有的。
    static func run(folders: [String], rules: AIScanRules, topics: [AITopic], index: AIIndex,
                    ocrTexts: [String: String] = [:],
                    source: (String) -> DownloadSource? = AIOrganizeEngine.defaultSource,
                    cancel: AICancelFlag = AICancelFlag(), now: () -> Date = Date.init) -> AIScanReport {
        var report = AIScanReport(startedAt: now())
        let suppress = index.suppressRules()
        var seenFolders = Set<String>()
        for raw in folders {
            let folder = AIScanSafety.trimmed(raw)
            guard seenFolders.insert(folder).inserted else { continue }
            if cancel.isCancelled { report.cancelled = true; break }
            let scan = AIFolderScanner.scan(folder: folder, rules: rules, isCancelled: { cancel.isCancelled })
            report.folders.append(scan)
            guard scan.status == .ok else { continue }
            var seen = Set<String>()
            for candidate in scan.candidates {
                if cancel.isCancelled { report.cancelled = true; break }
                seen.insert(candidate.fingerprint)
                let decision = AIScanPlanner.decide(candidate, byFingerprint: index.record(fingerprint: candidate.fingerprint),
                                                    byIdentity: index.record(identity: candidate.identity), rules: suppress)
                switch decision {
                case .unchanged(let pathChanged):
                    if pathChanged {
                        index.updatePath(fingerprint: candidate.fingerprint, path: candidate.path, name: candidate.name, folder: candidate.folder)
                    }
                    report.unchanged += 1
                case .carryOver(let previous):
                    var record = previous
                    record.fingerprint = candidate.fingerprint
                    record.path = candidate.path
                    record.name = candidate.name
                    record.folder = candidate.folder
                    record.isCloudPlaceholder = candidate.isCloudPlaceholder
                    record.updated = now()
                    index.upsert(record)
                    index.deleteOtherVersions(identity: candidate.identity, keep: candidate.fingerprint)
                    report.carriedOver += 1
                case .suppressed:
                    report.suppressed += 1
                case .classify:
                    let record = classify(candidate, topics: topics, ocrTexts: ocrTexts, source: source, now: now())
                    index.upsert(record)
                    index.deleteOtherVersions(identity: candidate.identity, keep: candidate.fingerprint)
                    report.classified += 1
                }
            }
            if scan.cancelled { report.cancelled = true }
            // 只有完整扫完的在线文件夹才清掉过期的建议（取消 / 离线时不删记录）。
            if !report.cancelled { index.removeUnseenUndecided(folder: folder, seen: seen) }
            if report.cancelled { break }
        }
        report.finishedAt = now()
        return report
    }

    static func classify(_ candidate: AIScanCandidate, topics: [AITopic], ocrTexts: [String: String],
                         source: (String) -> DownloadSource?, now: Date) -> AIIndexRecord {
        let ocr = ocrTexts[OCRCacheKeys.key(path: candidate.path, modified: candidate.modified)]
        let extracted = AITextExtractor.extract(candidate, ocrText: ocr)
        let src = source(candidate.path)
        let facts = AIFileFacts(name: candidate.name, ext: candidate.ext, text: extracted.text, textMethod: extracted.method,
                                sourceName: src?.name, sourceAliases: src?.aliases ?? [],
                                isCloudPlaceholder: candidate.isCloudPlaceholder)
        let result = AIClassifierL0.classify(facts, topics: topics)
        return AIIndexRecord(fingerprint: candidate.fingerprint, identity: candidate.identity, path: candidate.path,
                             folder: candidate.folder, name: candidate.name, topicID: result.topicID,
                             confidence: result.confidence, summary: result.summary, keywords: result.keywords,
                             reason: result.reason, status: result.status, layer: result.layer,
                             isCloudPlaceholder: candidate.isCloudPlaceholder, updated: now)
    }

    /// 页面上的分组：有把握的建议按主题分组（主题顺序同主题列表），拿不准的单独一组。
    /// 主题已经被删掉的建议也算拿不准。确认 / 忽略 / 不再建议的不在这里。
    static func group(_ records: [AIIndexRecord], topics: [AITopic]) -> AIGroupedSuggestions {
        var byTopic: [UUID: [AIIndexRecord]] = [:]
        var uncertain: [AIIndexRecord] = []
        let known = Set(topics.map(\.id))
        for record in records {
            switch record.status {
            case .pending:
                if let id = record.topicID, known.contains(id) {
                    byTopic[id, default: []].append(record)
                } else {
                    uncertain.append(record)
                }
            case .uncertain:
                uncertain.append(record)
            case .confirmed, .ignored, .never:
                continue
            }
        }
        let groups = topics.compactMap { topic in byTopic[topic.id].map { AITopicGroup(topic: topic, records: $0) } }
        return AIGroupedSuggestions(byTopic: groups, uncertain: uncertain)
    }

    /// 扫描用的规则：设置里的排除 / 私密 + 所有主题的目标文件夹。
    static func rules(settings: AIOrganizeSettings, topics: [AITopic], home: String) -> AIScanRules {
        AIScanRules(home: home, exclusions: settings.exclusions,
                    targetFolders: topics.compactMap(\.targetPath).filter { !$0.isEmpty },
                    privateFolders: settings.privateFolders)
    }
}
