import Foundation

// 工作区配置的读、写、备份（单元测试也编译这个文件，只依赖 Foundation）。
//
// 启动顺序（WorkspaceStore 只调这里，测试可以换成独立的 UserDefaults(suiteName:) 或内存里的假存储）：
// 1. 读 "workspaces" 键；
// 2. 读不懂（损坏 / 不是数据 / 来自更新版本 / 有项目读丢）→ 先把原始内容原样备份到一个新的备份键；备份没写进去 → 这次只读；
// 3. 只有第一次用（键不存在）才马上保存，而且保存的就是刚建好的默认工作区（不是空数组）；
// 4. 写进去的数据里 seededDefault 一定和真正的工作区列表一起写，写失败就当没写。

/// 配置存在哪。UserDefaults 直接就是；测试里可以换成内存里的。
protocol WorkspaceSettingsStorage: AnyObject {
    func object(forKey key: String) -> Any?
    /// 写入一个值；写完读回来一致才返回 true（没写进去返回 false）。
    func writeValue(_ value: Any, forKey key: String) -> Bool
    /// 以 prefix 开头的所有键。
    func keys(withPrefix prefix: String) -> [String]
}

extension UserDefaults: WorkspaceSettingsStorage {
    func writeValue(_ value: Any, forKey key: String) -> Bool {
        set(value, forKey: key)
        guard let back = object(forKey: key) else { return false }
        return WorkspacePersistence.sameValue(back, value)
    }

    func keys(withPrefix prefix: String) -> [String] {
        dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }.sorted()
    }
}

/// 一次启动读到的配置 + 之后的保存。
final class WorkspacePersistence {
    static let key = "workspaces"

    /// 这次为什么只读。
    enum ReadOnlyReason: Equatable {
        /// 配置来自更新版本的拾掇。
        case newerVersion
        /// 读不懂的原始配置没能备份：为了不丢数据，这次不写回去。
        case backupFailed
    }

    let storage: WorkspaceSettingsStorage
    /// 当前配置（内存里）。
    private(set) var file: WorkspacesFile
    /// 只读原因；nil = 可以保存。
    private(set) var readOnlyReason: ReadOnlyReason?
    /// 这次启动备份到的键（同样的内容已经备份过时，是那个已有的键）。
    private(set) var backupKeys: [String] = []

    var readOnly: Bool { readOnlyReason != nil }

    init(storage: WorkspaceSettingsStorage, now: Date = Date()) {
        self.storage = storage
        let stored = storage.object(forKey: Self.key)
        if let stored, !(stored is Data) {
            // 键里存的不是数据（被别的东西写坏了）：原样备份；这次显示一个默认工作区，但不马上保存。
            file = WorkspaceCodec.decode(nil)
            readOnlyReason = nil
            if let backupKey = Self.backup(stored, to: storage, now: now) {
                backupKeys.append(backupKey)
            } else {
                readOnlyReason = .backupFailed
            }
            return
        }
        let loaded = WorkspaceCodec.load(stored as? Data)
        file = loaded.file
        readOnlyReason = loaded.readOnly ? .newerVersion : nil
        if loaded.needsBackup, let raw = stored as? Data {
            if let backupKey = Self.backup(raw, to: storage, now: now) {
                backupKeys.append(backupKey)
            } else if readOnlyReason == nil {
                readOnlyReason = .backupFailed
            }
        }
        // 只有第一次用（键不存在）才马上存：存的是 loaded.file 里刚建好的默认工作区。
        if loaded.needsSave { save(loaded.file.workspaces) }
    }

    /// 保存。只读时不写；写失败时内存里的配置也不变（返回 false）。
    /// seededDefault 只会和真正的工作区列表一起写进去：写进去了，才算「默认工作区已经建过」。
    @discardableResult
    func save(_ workspaces: [Workspace]) -> Bool {
        guard readOnlyReason == nil else { return false }
        var next = file
        next.workspaces = workspaces
        next.seededDefault = true
        guard let data = WorkspaceCodec.encode(next), storage.writeValue(data, forKey: Self.key) else { return false }
        file = next
        return true
    }

    /// 存下来的配置里「默认工作区已经建过」（读存储里真正的数据，不看内存）。
    var persistedSeededDefault: Bool {
        guard let data = storage.object(forKey: Self.key) as? Data,
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return raw["seededDefault"] as? Bool ?? false
    }

    /// 原样备份读不懂的配置。返回备份所在的键；写不进去返回 nil。
    /// 键带毫秒和 UUID，绝不覆盖已有的备份；同样的内容已经备份过就不再备份一份（按内容去重，返回已有的键）。
    /// 不删旧备份：每份备份的内容都不一样（去重之后），删哪份都可能丢掉唯一的一份。
    static func backup(_ value: Any, to storage: WorkspaceSettingsStorage, now: Date = Date()) -> String? {
        for existing in storage.keys(withPrefix: WorkspaceCodec.backupPrefix) {
            if let old = storage.object(forKey: existing), sameValue(old, value) { return existing }
        }
        for _ in 0..<8 {
            let key = WorkspaceCodec.backupKey(now, id: UUID())
            guard storage.object(forKey: key) == nil else { continue }
            return storage.writeValue(value, forKey: key) ? key : nil
        }
        return nil
    }

    /// 两个存储里的值是不是一样（Data 按字节比；其他的按 NSObject.isEqual）。
    static func sameValue(_ a: Any, _ b: Any) -> Bool {
        if let x = a as? Data, let y = b as? Data { return x == y }
        if a is Data || b is Data { return false }
        guard let x = a as AnyObject as? NSObject, let y = b as AnyObject as? NSObject else { return false }
        return x.isEqual(y)
    }
}
