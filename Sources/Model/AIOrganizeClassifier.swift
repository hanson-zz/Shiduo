import Foundation

// 拾掇 Pro「AI 智能整理」：L0 分类器（规则 + 关键词，不需要任何模型）。单元测试也编译这个文件。
//
// 依据：扩展名、下载来源、主题名 / 描述 / 关键词（含拼音）和文件名 + 正文的匹配。
// 每次给出：推荐主题（只能是已有主题）+ 置信度 + 一句人看得懂的「判断依据」。拿不准的进「待确认」。

/// 一个文件分类时用到的信息（都是只读拿到的）。
struct AIFileFacts: Equatable {
    var name: String
    var ext: String
    var text: String = ""
    var textMethod: AITextMethod = .none
    /// 下载来源（微信、Gmail……），认不出来是 nil。
    var sourceName: String?
    var sourceAliases: [String] = []
    var isCloudPlaceholder = false
}

/// 命中的一项依据。
enum AIHit: Equatable {
    case nameKeyword(String)
    case namePinyin(String)
    case extensionMatch(String)
    case textKeyword(String)
    case sourceMatch(String)
    case descriptionWord(String)
}

struct AITopicScore: Equatable {
    var topicID: UUID
    var score: Double
    var hits: [AIHit]
    /// 命中了排除词（不归这个主题）。
    var excludedBy: String?
}

/// 存进索引的状态。
enum AIFileStatus: String, CaseIterable, Codable {
    /// 有把握的建议，等用户确认。
    case pending
    /// 拿不准：进「待确认」。
    case uncertain
    /// 用户确认了（只是在拾掇里标到主题，不动文件）。
    case confirmed
    /// 用户忽略了这条建议（文件变了以后也不再问）。
    case ignored
    /// 以后不再建议。
    case never

    /// 认不出的状态（以后版本加的、手改的）当「拿不准」，不当已确认。
    static func lenient(_ raw: String?) -> AIFileStatus {
        raw.flatMap(AIFileStatus.init(rawValue:)) ?? .uncertain
    }

    /// 用户已经做过决定的（文件内容变了也沿用，不重新问）。
    var isDecided: Bool { self == .confirmed || self == .ignored || self == .never }
}

struct AIClassification: Equatable {
    var topicID: UUID?
    var confidence: Double
    var status: AIFileStatus
    /// 判断依据（已脱敏）。
    var reason: String
    /// 命中的关键词（逗号分开）。
    var keywords: [String]
    /// 一句摘要：正文开头（已脱敏），以后 MCP 搜索用。
    var summary: String
    /// 来源层：0 = 规则 + 关键词。
    var layer: Int = 0
}

enum AIClassifierL0 {
    /// 最高分到这个数才算有把握。
    static let confidentThreshold = 0.5
    /// 第一名和第二名差得比这个少：两个都像，进「待确认」。
    static let ambiguityGap = 0.1
    static let summaryLength = 120

    static func classify(_ facts: AIFileFacts, topics: [AITopic]) -> AIClassification {
        var scores: [AITopicScore] = []
        for topic in topics {
            let s: AITopicScore = score(facts, topic: topic)
            if s.excludedBy == nil && s.score > 0 { scores.append(s) }
        }
        scores.sort { (a: AITopicScore, b: AITopicScore) -> Bool in a.score > b.score }
        let summary = AIRedactor.redact(String(facts.text.prefix(summaryLength)))
        var extras: [String] = []
        if let source = facts.sourceName { extras.append(String(localized: "来自\(source)")) }
        if facts.isCloudPlaceholder || facts.textMethod == .cloudSkipped {
            extras.append(String(localized: "只在云端，只看了文件名"))
        }
        guard let best = scores.first, topics.contains(where: { $0.id == best.topicID }) else {
            let reason = ([String(localized: "没有匹配到任何主题")] + extras).joined(separator: " · ")
            return AIClassification(topicID: nil, confidence: 0, status: .uncertain, reason: AIRedactor.redact(reason),
                                    keywords: [], summary: summary)
        }
        var parts = describe(best.hits)
        parts.append(contentsOf: extras)
        var status: AIFileStatus = best.score >= confidentThreshold ? .pending : .uncertain
        if let second = scores.dropFirst().first, best.score - second.score < ambiguityGap,
           let other = topics.first(where: { $0.id == second.topicID }) {
            status = .uncertain
            parts.append(String(localized: "也可能是「\(other.name)」"))
        }
        if status == .uncertain && best.score < confidentThreshold {
            parts.append(String(localized: "依据不多，请确认"))
        }
        return AIClassification(topicID: best.topicID, confidence: (best.score * 100).rounded() / 100, status: status,
                                reason: AIRedactor.redact(parts.joined(separator: " · ")),
                                keywords: keywords(best.hits), summary: summary)
    }

    /// 一个主题的分数（0…0.99）和命中项。
    static func score(_ facts: AIFileFacts, topic: AITopic) -> AITopicScore {
        let stem = ((facts.name as NSString).deletingPathExtension).lowercased()
        let text = facts.text.lowercased()
        for word in topic.excludeWords {
            let w = word.lowercased()
            if contains(stem, w) || contains(text, w) {
                return AITopicScore(topicID: topic.id, score: 0, hits: [], excludedBy: word)
            }
        }
        var hits: [AIHit] = []
        var nameScore = 0.0
        var textScore = 0.0
        let words = AITopicLogic.normalizedWords([topic.name] + topic.keywords)
        for word in words {
            let w = word.lowercased()
            if contains(stem, w) {
                hits.append(.nameKeyword(word))
                nameScore += nameScore == 0 ? 0.55 : 0.15
            } else if pinyinMatches(fileName: stem, keyword: w) {
                hits.append(.namePinyin(word))
                nameScore += nameScore == 0 ? 0.4 : 0.1
            }
            if !text.isEmpty, contains(text, w) {
                hits.append(.textKeyword(word))
                textScore += textScore == 0 ? 0.35 : 0.15
            }
        }
        var score = min(nameScore, 0.8) + min(textScore, 0.6)
        if !facts.ext.isEmpty, topic.extensions.contains(facts.ext.lowercased()) {
            hits.append(.extensionMatch(facts.ext.lowercased()))
            score += 0.5
        }
        if let source = facts.sourceName {
            let names = ([source] + facts.sourceAliases).map { $0.lowercased() }
            if words.contains(where: { names.contains($0.lowercased()) }) {
                hits.append(.sourceMatch(source))
                score += 0.2
            }
        }
        // 描述里的词：权重低，只在别的都没命中时帮一把。
        var descScore = 0.0
        let known = Set(words.map { $0.lowercased() })
        for word in descriptionWords(topic.detail) where !known.contains(word) {
            if contains(stem, word) {
                hits.append(.descriptionWord(word))
                descScore += 0.25
            } else if !text.isEmpty, contains(text, word) {
                hits.append(.descriptionWord(word))
                descScore += 0.1
            }
        }
        score += min(descScore, 0.25)
        return AITopicScore(topicID: topic.id, score: min(score, 0.99), hits: hits)
    }

    /// 描述拆成词：按标点、空格和「的、和、与、及、或、等」分开，只留 2–8 个字的。
    static func descriptionWords(_ detail: String) -> [String] {
        let separators = CharacterSet.punctuationCharacters
            .union(.whitespacesAndNewlines)
            .union(.symbols)
            .union(CharacterSet(charactersIn: "的和与及或等"))
        let parts = detail.lowercased().components(separatedBy: separators)
        return AITopicLogic.normalizedWords(parts.filter { $0.count >= 2 && $0.count <= 8 })
    }

    /// 关键词在文字里：中文直接找；3 个字母以内的英文 / 数字要前后不是字母数字（「ai」不算「email」里的）。
    static func contains(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty, !haystack.isEmpty else { return false }
        let isShortASCII = needle.count <= 3 && needle.unicodeScalars.allSatisfy { $0.isASCII }
        if !isShortASCII { return haystack.contains(needle) }
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            let beforeOK = found.lowerBound == haystack.startIndex || !isWordChar(haystack[haystack.index(before: found.lowerBound)])
            let afterOK = found.upperBound == haystack.endIndex || !isWordChar(haystack[found.upperBound])
            if beforeOK && afterOK { return true }
            searchRange = found.upperBound..<haystack.endIndex
        }
        return false
    }

    private static func isLowerLetter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return scalar.value >= 97 && scalar.value <= 122
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    /// 拼音匹配（4 个字母以上，免得太短误伤）：
    /// - 关键词是拼音（「fapiao」）、文件名是中文（「发票.pdf」）；
    /// - 关键词是中文（「发票」）、文件名里写的是拼音（「fapiao_2024.pdf」）。
    static func pinyinMatches(fileName: String, keyword: String) -> Bool {
        if keyword.unicodeScalars.allSatisfy({ $0.isASCII }) {
            guard keyword.count >= 4, Pinyin.isPlausiblePinyin(keyword), Pinyin.containsHan(fileName) else { return false }
            return Pinyin.matches(fileName, query: keyword)
        }
        guard Pinyin.containsHan(keyword) else { return false }
        let spelled: String = Pinyin.syllables(keyword).joined()
        guard spelled.count >= 4, spelled.allSatisfy(isLowerLetter) else { return false }
        var letters = ""
        for ch in fileName.lowercased() {
            letters.append(isLowerLetter(ch) ? ch : Character(" "))
        }
        return letters.split(separator: " ").contains { (run: Substring) -> Bool in run.contains(spelled) }
    }

    /// 命中项 → 依据（一项一句）。
    static func describe(_ hits: [AIHit]) -> [String] {
        func quoted(_ list: [String]) -> String { list.prefix(3).map { "「\($0)」" }.joined() }
        var name: [String] = [], pinyin: [String] = [], text: [String] = [], desc: [String] = []
        var ext: String?
        for hit in hits {
            switch hit {
            case .nameKeyword(let w): name.append(w)
            case .namePinyin(let w): pinyin.append(w)
            case .textKeyword(let w): text.append(w)
            case .descriptionWord(let w): desc.append(w)
            case .extensionMatch(let e): ext = e
            case .sourceMatch: continue
            }
        }
        var parts: [String] = []
        if !name.isEmpty { parts.append(String(localized: "文件名含\(quoted(name))")) }
        if !pinyin.isEmpty { parts.append(String(localized: "文件名拼音对上\(quoted(pinyin))")) }
        if let ext { parts.append(String(localized: "扩展名 .\(ext)")) }
        if !text.isEmpty { parts.append(String(localized: "正文提到\(quoted(text))")) }
        if !desc.isEmpty { parts.append(String(localized: "和主题描述里的\(quoted(desc))有关")) }
        return parts
    }

    static func keywords(_ hits: [AIHit]) -> [String] {
        var list: [String] = []
        for hit in hits {
            switch hit {
            case .nameKeyword(let w), .namePinyin(let w), .textKeyword(let w), .descriptionWord(let w): list.append(w)
            case .extensionMatch, .sourceMatch: continue
            }
        }
        return AITopicLogic.normalizedWords(list)
    }
}
