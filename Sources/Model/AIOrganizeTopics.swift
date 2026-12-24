import Foundation

// 拾掇 Pro「AI 智能整理」：主题的模型、存取（带版本号、宽松解码）、内置的几个起步主题。
// 单元测试也编译这个文件，只依赖 Foundation。
//
// 主题存在「应用程序支持/Shiduo/ai-topics.json」。读的时候宽松：缺的字段用默认值、认不出的字段忽略、
// 一个主题坏了只丢那一个；文件来自更新版本的拾掇时这次运行只读，不写回去（和工作区一样）。

/// 一个主题：AI 整理给文件出建议时只能从这些主题里挑（不会自己编新目录）。
struct AITopic: Codable, Identifiable, Equatable, Hashable {
    var id: UUID
    var name: String
    /// 一句话描述，也参与匹配（拆成词，权重低）。
    var detail: String
    /// 颜色下标（界面上的调色板，越界时取模）。
    var colorIndex: Int
    /// SF Symbols 名称。
    var symbol: String
    /// 关键词：中文、英文、拼音都行（例如「发票」「invoice」「fapiao」）。
    var keywords: [String]
    /// 排除词：文件名或正文里出现就不归到这个主题。
    var excludeWords: [String]
    /// 扩展名（不带点、小写），例如安装包的 dmg、pkg。
    var extensions: [String]
    /// 目标文件夹（可空）。第 A 批只记下来：不移动文件，扫描时跳过它（防止以后循环整理）。
    var targetBookmark: Data?
    var targetPath: String?
    /// 内置起步主题的标识（用户删掉后不会再自动加回来）。
    var builtinID: String?

    init(id: UUID = UUID(), name: String, detail: String = "", colorIndex: Int = 0, symbol: String = AITopicLogic.defaultSymbol,
         keywords: [String] = [], excludeWords: [String] = [], extensions: [String] = [],
         targetBookmark: Data? = nil, targetPath: String? = nil, builtinID: String? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
        self.colorIndex = colorIndex
        self.symbol = symbol
        self.keywords = keywords
        self.excludeWords = excludeWords
        self.extensions = extensions
        self.targetBookmark = targetBookmark
        self.targetPath = targetPath
        self.builtinID = builtinID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, detail, colorIndex, symbol, keywords, excludeWords, extensions, targetBookmark, targetPath, builtinID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 名字是唯一必须有的字段；没有名字的主题丢掉。
        let rawName = try c.decode(String.self, forKey: .name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: c, debugDescription: "empty topic name")
        }
        name = rawName
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        detail = (try? c.decode(String.self, forKey: .detail)) ?? ""
        colorIndex = (try? c.decode(Int.self, forKey: .colorIndex)) ?? 0
        let rawSymbol = (try? c.decode(String.self, forKey: .symbol)) ?? ""
        symbol = rawSymbol.isEmpty ? AITopicLogic.defaultSymbol : rawSymbol
        keywords = AITopicLogic.normalizedWords(AITopicLossy.strings(c, .keywords))
        excludeWords = AITopicLogic.normalizedWords(AITopicLossy.strings(c, .excludeWords))
        extensions = AITopicLogic.normalizedExtensions(AITopicLossy.strings(c, .extensions))
        targetBookmark = try? c.decode(Data.self, forKey: .targetBookmark)
        let path = (try? c.decode(String.self, forKey: .targetPath)) ?? ""
        targetPath = path.isEmpty ? nil : path
        builtinID = try? c.decode(String.self, forKey: .builtinID)
    }
}

/// 字符串数组的宽松读法：不是数组 / 某一项不是字符串时跳过那一项。
enum AITopicLossy {
    private struct Item: Decodable {
        let value: String?
        init(from decoder: Decoder) throws { value = try? String(from: decoder) }
    }

    static func strings<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> [String] {
        if let list = try? c.decode([Item].self, forKey: key) { return list.compactMap(\.value) }
        // 旧写法 / 手改的文件：一个字符串，用逗号分开。
        if let single = try? c.decode(String.self, forKey: key) { return AITopicLogic.parseList(single) }
        return []
    }

    private struct TopicItem: Decodable {
        let value: AITopic?
        init(from decoder: Decoder) throws { value = try? AITopic(from: decoder) }
    }

    static func topics<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> (topics: [AITopic], dropped: Int) {
        guard let list = try? c.decode([TopicItem].self, forKey: key) else { return ([], 0) }
        let topics = list.compactMap(\.value)
        return (topics, list.count - topics.count)
    }
}

/// ai-topics.json 的整个文件。
struct AITopicsFile: Codable, Equatable {
    var version: Int
    var topics: [AITopic]
    /// 用户删掉的内置主题（不再自动加回来）。
    var removedBuiltins: [String]

    init(version: Int = AITopicsCodec.currentVersion, topics: [AITopic], removedBuiltins: [String] = []) {
        self.version = version
        self.topics = topics
        self.removedBuiltins = removedBuiltins
    }

    private enum CodingKeys: String, CodingKey { case version, topics, removedBuiltins }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        topics = AITopicLossy.topics(c, .topics).topics
        removedBuiltins = AITopicLossy.strings(c, .removedBuiltins)
    }
}

/// 读出来的结果：要不要先备份原文件、这次能不能写回去。
struct AITopicsLoad: Equatable {
    var file: AITopicsFile
    /// 原文件读不出来 / 有主题读丢了 / 来自更新版本：写之前先原样备份一份。
    var needsBackup = false
    /// 来自更新版本的拾掇：这次运行只读，不写回去。
    var readOnly = false
    /// 第一次用（还没有文件）：马上存一次内置主题。
    var needsSave = false
}

enum AITopicsCodec {
    static let currentVersion = 1
    static let fileName = "ai-topics.json"

    /// data 为 nil：还没有文件，用内置起步主题。
    static func decode(_ data: Data?) -> AITopicsLoad {
        guard let data else {
            return AITopicsLoad(file: AITopicsFile(topics: AITopicLogic.starterTopics()), needsSave: true)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let file = try? JSONDecoder().decode(AITopicsFile.self, from: data) else {
            // 读不出来：不覆盖原文件（先备份），这次先用内置主题。
            return AITopicsLoad(file: AITopicsFile(topics: AITopicLogic.starterTopics()), needsBackup: true)
        }
        var load = AITopicsLoad(file: file)
        let rawCount = (object["topics"] as? [Any])?.count ?? 0
        if rawCount != file.topics.count { load.needsBackup = true }
        if file.version > currentVersion {
            load.readOnly = true
            load.needsBackup = true
        }
        // 同一个 id 出现两次（手改文件）：后面的换个新 id，免得界面上两个主题互相串。
        var seen = Set<UUID>()
        for index in load.file.topics.indices where !seen.insert(load.file.topics[index].id).inserted {
            load.file.topics[index].id = UUID()
        }
        return load
    }

    static func encode(_ file: AITopicsFile) -> Data {
        var file = file
        file.version = max(file.version, currentVersion)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(file)) ?? Data()
    }

    /// 备份文件名：ai-topics.backup.<UTC 时间到毫秒>-<UUID>.json（同一毫秒也不撞名）。
    static func backupName(_ date: Date, id: UUID = UUID()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss.SSS"
        return "ai-topics.backup.\(formatter.string(from: date))-\(id.uuidString).json"
    }
}

enum AITopicLogic {
    static let defaultSymbol = "tag"
    /// 调色板的颜色个数（界面上的颜色在 AIOrganizeViews.swift）。
    static let colorCount = 10
    static let maxWords = 60
    static let maxWordLength = 40

    /// 主题编辑页里可选的图标。
    static let symbols: [String] = [
        "tag", "folder", "doc.text", "doc.richtext", "yensign.circle", "signature", "camera.viewfinder",
        "photo", "paintpalette", "shippingbox", "archivebox", "briefcase", "person.crop.rectangle",
        "graduationcap", "book", "music.note", "film", "chart.bar", "cart", "house", "car",
        "airplane", "heart", "star", "bolt", "hammer", "wrench.and.screwdriver", "terminal",
        "lock", "creditcard", "building.2", "leaf",
    ]

    private static let quoteMarks: Set<Character> = ["\"", "“", "”"]
    private static let listSeparators: Set<Character> = [",", "，", "、", ";", "；", "\n", "\r", "\r\n", "\t", " "]

    /// 把「发票, 报销、收据 invoice」这种一行字拆成词：逗号（中英文）、顿号、分号、换行都算分隔；
    /// 空格也算分隔，但「Screen Shot」这种中间有空格的英文词组可以用引号包起来。
    static func parseList(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        for ch in text {
            if quoteMarks.contains(ch) {
                if quoted { words.append(current); current = "" }
                quoted.toggle()
                continue
            }
            if !quoted && listSeparators.contains(ch) {
                words.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        words.append(current)
        return normalizedWords(words)
    }

    /// 去空白、去重（不分大小写）、限制个数和长度。
    static func normalizedWords(_ words: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in words {
            let word = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxWordLength))
            guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { continue }
            result.append(word)
            if result.count >= maxWords { break }
        }
        return result
    }

    static func normalizedExtensions(_ list: [String]) -> [String] {
        normalizedWords(list.map { raw in
            var e = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while e.hasPrefix(".") { e.removeFirst() }
            return e
        }).filter { $0.allSatisfy { $0.isLetter || $0.isNumber } }
    }

    /// 关键词在界面上的一行显示（编辑框里）：词里有空格的加引号。
    static func joinList(_ words: [String]) -> String {
        words.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: ", ")
    }

    /// 主题名检查：空的、和别的主题重名（不分大小写）都不行。返回要显示的错误，nil 表示可以。
    static func validateName(_ name: String, id: UUID, in topics: [AITopic]) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return String(localized: "主题名不能为空") }
        if topics.contains(where: { $0.id != id && $0.name.compare(trimmed, options: .caseInsensitive) == .orderedSame }) {
            return String(localized: "已经有同名的主题了")
        }
        return nil
    }

    /// 内置起步主题（固定 id：重装 / 恢复时认得出是同一个）。不多，用户可以改、可以删。
    static func starterTopics() -> [AITopic] {
        [
            AITopic(id: UUID(uuidString: "A10E0001-0000-4000-8000-000000000001")!,
                    name: String(localized: "发票报销"),
                    detail: String(localized: "电子发票、收据、行程单等报销用的票据"),
                    colorIndex: 0, symbol: "yensign.circle",
                    keywords: ["发票", "报销", "收据", "电子发票", "增值税", "价税合计", "税额", "行程单", "invoice", "receipt", "fapiao", "baoxiao"],
                    extensions: ["ofd"], builtinID: "invoice"),
            AITopic(id: UUID(uuidString: "A10E0001-0000-4000-8000-000000000002")!,
                    name: String(localized: "合同"),
                    detail: String(localized: "合同、协议、补充协议"),
                    colorIndex: 1, symbol: "signature",
                    keywords: ["合同", "协议", "甲方", "乙方", "补充协议", "contract", "agreement", "hetong", "xieyi"],
                    builtinID: "contract"),
            AITopic(id: UUID(uuidString: "A10E0001-0000-4000-8000-000000000003")!,
                    name: String(localized: "截图"),
                    detail: String(localized: "屏幕截图、截屏"),
                    colorIndex: 2, symbol: "camera.viewfinder",
                    keywords: ["截图", "截屏", "屏幕快照", "Screenshot", "Screen Shot", "CleanShot", "Snipaste", "jietu"],
                    builtinID: "screenshot"),
            AITopic(id: UUID(uuidString: "A10E0001-0000-4000-8000-000000000004")!,
                    name: String(localized: "设计素材"),
                    detail: String(localized: "设计源文件、效果图、海报、模板"),
                    colorIndex: 3, symbol: "paintpalette",
                    keywords: ["素材", "效果图", "海报", "模板", "mockup", "logo", "sucai"],
                    extensions: ["psd", "ai", "sketch", "fig", "xd", "svg", "eps", "indd", "afdesign"],
                    builtinID: "design"),
            AITopic(id: UUID(uuidString: "A10E0001-0000-4000-8000-000000000005")!,
                    name: String(localized: "安装包"),
                    detail: String(localized: "下载回来的 App 安装包"),
                    colorIndex: 4, symbol: "shippingbox",
                    keywords: ["安装包", "installer", "setup"],
                    extensions: ["dmg", "pkg", "mpkg", "exe", "msi", "apk", "ipa"],
                    builtinID: "installer"),
        ]
    }

    /// 「恢复内置主题」：把用户删掉的内置主题加回来（已有的不动）。
    static func restoringStarters(_ file: AITopicsFile) -> AITopicsFile {
        var file = file
        let present = Set(file.topics.compactMap(\.builtinID))
        for starter in starterTopics() where !present.contains(starter.builtinID ?? "") {
            if file.topics.contains(where: { $0.id == starter.id }) { continue }
            file.topics.append(starter)
        }
        file.removedBuiltins = []
        return file
    }
}
