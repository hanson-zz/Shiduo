import Foundation
import PDFKit

// 拾掇 Pro「AI 智能整理」：只读地取一点文件里的文字（最多 2500 字），以及给要存下来的文字脱敏。
// 单元测试也编译这个文件。
//
// - 纯文本 / Markdown / 代码：只读开头一小段（不跟符号链接）。
// - PDF：PDFKit 取前 4 页的文字（扫描件不在这里做 OCR，太慢）。
// - 图片：只用拾掇已有的 OCR 缓存（以前识别过的才有），不新跑 OCR。
// - iCloud / 云盘占位文件：一个字节都不读（读了就会触发下载），只用文件名和元数据。

/// 存到索引里的文字（摘要、依据）先脱敏：身份证号、手机号、银行卡号这类长数字换成 [已隐藏]。
enum AIRedactor {
    static let placeholder = "[已隐藏]"

    private static let patterns: [NSRegularExpression] = {
        let sources = [
            // 18 位身份证号（最后一位可能是 X）。
            #"(?<![0-9])[0-9]{17}[0-9Xx](?![0-9A-Za-z])"#,
            // 分组写的银行卡号：6222 0212 3456 7890 123
            #"(?<![0-9])[0-9]{4}(?:[ -][0-9]{4}){3,4}(?:[ -][0-9]{1,3})?(?![0-9])"#,
            // 分组写的手机号：138 1234 5678 / +86 138-1234-5678
            #"(?<![0-9])(?:\+?86[ -]?)?1[3-9][0-9][ -][0-9]{4}[ -][0-9]{4}(?![0-9])"#,
            // 11 位手机号（可带 +86）。
            #"(?<![0-9])(?:\+?86[ -]?)?1[3-9][0-9]{9}(?![0-9])"#,
            // 其他 12 位以上的连续数字（银行卡、账号……）。
            #"(?<![0-9])[0-9]{12,}(?![0-9])"#,
        ]
        return sources.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    static func redact(_ text: String) -> String {
        guard text.contains(where: { $0.isNumber }) else { return text }
        var result = text
        for regex in patterns {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: NSRegularExpression.escapedTemplate(for: placeholder))
        }
        return result
    }
}

/// 取文字用的是哪种办法（界面上的「判断依据」会说明）。
enum AITextMethod: String, Equatable {
    case none
    case plainText
    case pdf
    case ocrCache
    /// 云端占位：没读。
    case cloudSkipped
}

struct AIExtractedText: Equatable {
    var text: String
    var method: AITextMethod
}

enum AITextExtractor {
    static let maxChars = 2500
    /// 纯文本最多读这么多字节（再多也用不上）。
    static let maxBytes = 16 * 1024
    /// PDF 只看前几页。
    static let maxPDFPages = 4
    /// 太大的 PDF 不打开。
    static let maxPDFBytes: Int64 = 300 * 1024 * 1024

    static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "csv", "tsv", "log", "json", "yaml", "yml", "xml", "html", "htm", "ini", "toml",
        "swift", "py", "js", "ts", "tsx", "jsx", "java", "kt", "go", "rs", "c", "h", "cpp", "m", "mm", "rb", "php",
        "sh", "zsh", "sql", "css", "scss", "srt", "vtt",
    ]

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "tiff", "tif", "bmp", "webp"]

    /// ocrText：拾掇 OCR 缓存里这个文件的文字（没有就 nil）；只有图片会用到。
    static func extract(_ candidate: AIScanCandidate, ocrText: String? = nil) -> AIExtractedText {
        if candidate.isCloudPlaceholder || AIFolderScanner.isDataless(path: candidate.path) {
            return AIExtractedText(text: "", method: .cloudSkipped)
        }
        let ext = candidate.ext
        if textExtensions.contains(ext) {
            let text = readText(candidate.path)
            return AIExtractedText(text: text, method: text.isEmpty ? .none : .plainText)
        }
        if ext == "pdf" {
            guard candidate.size <= maxPDFBytes else { return AIExtractedText(text: "", method: .none) }
            let text = pdfText(candidate.path)
            return AIExtractedText(text: text, method: text.isEmpty ? .none : .pdf)
        }
        if imageExtensions.contains(ext), let ocrText {
            let text = cap(ocrText)
            return AIExtractedText(text: text, method: text.isEmpty ? .none : .ocrCache)
        }
        return AIExtractedText(text: "", method: .none)
    }

    /// 只读、不跟符号链接地读开头一段。
    static func readText(_ path: String) -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return "" }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let read = try? handle.read(upToCount: maxBytes) else { return "" }
        return cap(decode(read))
    }

    /// UTF-8 优先（末尾截断的半个字去掉再试），不行再试 GB18030（中文 Windows 的文本），最后宽松 UTF-8。
    static func decode(_ data: Data) -> String {
        if data.isEmpty { return "" }
        for drop in 0...3 where data.count > drop {
            if let s = String(data: data.dropLast(drop), encoding: .utf8) { return s }
        }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    static func pdfText(_ path: String) -> String {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return "" }
        if doc.isLocked { return "" }
        var parts: [String] = []
        var count = 0
        for index in 0..<min(doc.pageCount, maxPDFPages) {
            guard let page = doc.page(at: index), let s = page.string, !s.isEmpty else { continue }
            parts.append(s)
            count += s.count
            if count >= maxChars { break }
        }
        return cap(parts.joined(separator: "\n"))
    }

    /// 合并连续空白、限制字数。
    static func cap(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(min(text.count, maxChars))
        var lastWasSpace = false
        var count = 0
        for ch in text {
            if ch.isWhitespace || ch == "\u{0}" {
                if !lastWasSpace && count > 0 {
                    out.append(" ")
                    count += 1
                }
                lastWasSpace = true
            } else {
                out.append(ch)
                count += 1
                lastWasSpace = false
            }
            if count >= maxChars { break }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}
