import AppKit
import Foundation

/// 「AI 整理」页右键「移到废纸篓」：这一页唯一会动文件的操作。
///
/// - 只用 FileManager.trashItem（进废纸篓），从不直接删除。
/// - 移之前逐个复查指纹（AITrashLogic.check）：建议之后文件改过、不在了、换成了别的、只在云端的，一律跳过并告诉用户。
/// - 记进「清理记录」（30 天内可以在那里放回），并登记到主窗口的撤销栈：⌘Z 把文件从废纸篓放回原路径；
///   原路径已经有同名文件时在名字后面加数字，绝不覆盖。放回前核对是不是同一个文件（inode + 大小），不是就不动。
/// - 索引跟着改：移走时去掉这几条，放回时按新路径加回（主题、状态、判断依据都还在）。
@MainActor
enum AIOrganizeTrash {
    /// 一个移到废纸篓的文件（撤销 / 重做之间来回更新）。
    final class Entry {
        var record: AIIndexRecord
        /// 原来的完整路径（放回的目标）。
        let originalPath: String
        /// 现在在废纸篓里的路径；放回后为 nil。
        var trashedPath: String?
        /// 清理记录里对应的那一条（放回时标成已恢复）。
        var historyID: UUID?
        /// 移到废纸篓时那个文件的 inode / 大小（放回前核对）。
        var fileNumber: UInt64?
        var fileBytes: Int64?

        init(record: AIIndexRecord, trashedPath: String?) {
            self.record = record
            originalPath = record.path
            self.trashedPath = trashedPath
        }
    }

    /// 后台线程上逐个复查、移到废纸篓的结果。
    private struct TrashOutcome {
        var moved: [(fingerprint: String, trashed: String?, number: UInt64?, bytes: Int64?)] = []
        var skipped: [(name: String, check: AITrashCheck)] = []
        var failed: [String] = []
    }

    // MARK: 移到废纸篓

    static func trash(_ list: [AIIndexRecord]) {
        guard AIOrganizeAccess.require(), !list.isEmpty else { return }
        // 演示模式：不碰任何文件。
        if Demo.isOn {
            LibraryStore.shared?.showToast(String(localized: "演示模式不会移动文件"))
            return
        }
        if let store = LibraryStore.shared, store.refuseProtected(list.map(\.path)) { return }
        let targets = list.map { (fingerprint: $0.fingerprint, path: $0.path, name: $0.name) }
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { perform(targets) }.value
            finish(list, outcome: outcome)
        }
    }

    /// 逐个：复查 → 移到废纸篓（复查紧挨着移动，中间不做别的）。
    nonisolated private static func perform(_ targets: [(fingerprint: String, path: String, name: String)]) -> TrashOutcome {
        var outcome = TrashOutcome()
        let fm = FileManager.default
        for target in targets {
            let check = AITrashLogic.check(expectedFingerprint: target.fingerprint, current: AITrashLogic.snapshot(path: target.path))
            guard check == .ok else {
                outcome.skipped.append((target.name, check))
                continue
            }
            do {
                var resulting: NSURL?
                try fm.trashItem(at: URL(fileURLWithPath: target.path), resultingItemURL: &resulting)
                let trashed = resulting?.path
                let identity = trashed.map { CleanupHistoryLogic.identity(atPath: $0) }
                outcome.moved.append((target.fingerprint, trashed, identity?.number, identity?.bytes))
            } catch {
                outcome.failed.append(target.name)
            }
        }
        return outcome
    }

    private static func finish(_ list: [AIIndexRecord], outcome: TrashOutcome) {
        let byFingerprint = Dictionary(list.map { ($0.fingerprint, $0) }, uniquingKeysWith: { a, _ in a })
        var entries: [Entry] = []
        for moved in outcome.moved {
            guard let record = byFingerprint[moved.fingerprint] else { continue }
            let entry = Entry(record: record, trashedPath: moved.trashed)
            entry.fileNumber = moved.number
            entry.fileBytes = moved.bytes
            entries.append(entry)
        }
        if !entries.isEmpty {
            TrashSound.play()
            recordHistory(entries)
            AIOrganizeStore.shared.removeFromIndex(entries.map(\.record.fingerprint))
            LibraryStore.shared?.forget(paths: Set(entries.map(\.originalPath)))
            FileUndoCenter.shared.registerCustom(
                name: String(localized: "移到废纸篓"),
                toast: String(localized: "已移到废纸篓：\(entries.count) 个 · ⌘Z 可以放回"),
                undo: { await restore(entries) },
                redo: { await trashAgain(entries) })
        }
        report(skipped: outcome.skipped, failed: outcome.failed)
    }

    /// 记进「清理记录」（30 天内可以在那里放回）。
    private static func recordHistory(_ entries: [Entry]) {
        let batch = CleanupHistory.shared.recordTrash(entries.map {
            (name: $0.record.name, original: $0.originalPath, trashed: $0.trashedPath,
             size: AIFingerprint.parts($0.record.fingerprint)?.size ?? 0)
        })
        let records = CleanupHistory.shared.records(inBatch: batch)
        for entry in entries {
            entry.historyID = records.first { $0.originalPath == entry.originalPath && $0.currentPath == entry.trashedPath }?.id
        }
    }

    private static func report(skipped: [(name: String, check: AITrashCheck)], failed: [String]) {
        var notes: [String] = []
        let changed = skipped.filter { $0.check == .changed || $0.check == .notRegular }.map(\.name)
        if !changed.isEmpty {
            notes.append(String(localized: "\(changed.count) 个文件在建议之后改过，没有移到废纸篓（请重新扫描后再看）：\(FileUndoLogic.names(changed))"))
        }
        let missing = skipped.filter { $0.check == .missing }.map(\.name)
        if !missing.isEmpty {
            notes.append(String(localized: "\(missing.count) 个文件已经不在原处，跳过：\(FileUndoLogic.names(missing))"))
        }
        let cloud = skipped.filter { $0.check == .cloudOnly }.map(\.name)
        if !cloud.isEmpty {
            notes.append(String(localized: "\(cloud.count) 个文件只在云端，没有动：\(FileUndoLogic.names(cloud))"))
        }
        if !failed.isEmpty {
            notes.append(String(localized: "\(failed.count) 个文件无法移到废纸篓（可能没有权限）：\(FileUndoLogic.names(failed))"))
        }
        if !notes.isEmpty { LibraryStore.shared?.alertMessage = notes.joined(separator: "\n") }
    }

    // MARK: ⌘Z 放回 / ⌘⇧Z 重做

    /// 后台线程上放回一个文件：核对身份 → 选目标路径（被占了加数字）→ 移动。返回放回后的路径。
    nonisolated private static func moveBack(trashed: String, original: String, number: UInt64?, bytes: Int64?) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashed) else { return nil }
        let identity = CleanupHistoryLogic.identity(atPath: trashed)
        if let number, identity.number != number { return nil }
        if let bytes, identity.bytes != bytes { return nil }
        let target = AITrashLogic.restoreTarget(original: original) { fm.fileExists(atPath: $0) }
        do {
            try fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            // moveItem 遇到同名会失败，不会覆盖。
            try fm.moveItem(atPath: trashed, toPath: target)
            return target
        } catch {
            return nil
        }
    }

    private static func restore(_ entries: [Entry]) async {
        let jobs = entries.compactMap { entry -> (Entry, String)? in
            guard let trashed = entry.trashedPath else { return nil }
            // 用户已经在「清理记录」里放回过：不再动。
            if let id = entry.historyID, CleanupHistory.shared.records.first(where: { $0.id == id })?.restoredAt != nil { return nil }
            return (entry, trashed)
        }
        let inputs = jobs.map { (trashed: $0.1, original: $0.0.originalPath, number: $0.0.fileNumber, bytes: $0.0.fileBytes) }
        let results: [String?] = await Task.detached(priority: .userInitiated) {
            inputs.map { moveBack(trashed: $0.trashed, original: $0.original, number: $0.number, bytes: $0.bytes) }
        }.value
        var restored: [AIIndexRecord] = []
        var renamed: [String] = []
        var lost: [String] = []
        for (index, job) in jobs.enumerated() {
            let entry = job.0
            guard let path = results[index] else {
                lost.append(entry.record.name)
                continue
            }
            if let id = entry.historyID { CleanupHistory.shared.markRestored(id, at: path) }
            entry.trashedPath = nil
            if path != entry.originalPath { renamed.append((path as NSString).lastPathComponent) }
            var record = entry.record
            record.path = path
            record.name = (path as NSString).lastPathComponent
            entry.record = record
            restored.append(record)
        }
        AIOrganizeStore.shared.restoreIntoIndex(restored)
        if !restored.isEmpty {
            LibraryStore.shared?.showToast(String(localized: "已放回原处：\(restored.count) 个"))
        }
        var notes: [String] = []
        if !renamed.isEmpty {
            notes.append(String(localized: "\(renamed.count) 个文件的原位置已经有同名文件，放回时改成了：\(FileUndoLogic.names(renamed))"))
        }
        if !lost.isEmpty {
            notes.append(String(localized: "\(lost.count) 个文件没能放回（废纸篓已清空，或文件已被挪走）：\(FileUndoLogic.names(lost))"))
        }
        if !notes.isEmpty { LibraryStore.shared?.alertMessage = notes.joined(separator: "\n") }
    }

    /// 重做：放回来的文件再移到废纸篓（照样先复查指纹）。
    private static func trashAgain(_ entries: [Entry]) async {
        let pending = entries.filter { $0.trashedPath == nil }
        let targets = pending.map { (fingerprint: $0.record.fingerprint, path: $0.record.path, name: $0.record.name) }
        let outcome = await Task.detached(priority: .userInitiated) { perform(targets) }.value
        var done: [Entry] = []
        for moved in outcome.moved {
            guard let entry = pending.first(where: { $0.record.fingerprint == moved.fingerprint }) else { continue }
            entry.trashedPath = moved.trashed
            entry.fileNumber = moved.number
            entry.fileBytes = moved.bytes
            done.append(entry)
        }
        if !done.isEmpty {
            TrashSound.play()
            recordHistory(done)
            AIOrganizeStore.shared.removeFromIndex(done.map(\.record.fingerprint))
            LibraryStore.shared?.forget(paths: Set(done.map(\.record.path)))
            LibraryStore.shared?.showToast(String(localized: "已重做：\(done.count) 个移到废纸篓"))
        }
        report(skipped: outcome.skipped, failed: outcome.failed)
    }
}
