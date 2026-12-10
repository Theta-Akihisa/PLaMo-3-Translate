import Foundation

/// PDF から取り出した「1 行ずつ改行されたテキスト」を段落単位に組み直す。
/// 段落ごとに翻訳する（直前の段落を文脈として渡す）ため、行の途中で文が切れないようにする。
///
/// 入力は PDFKit の `PDFPage.string`（または文字認識の結果）をページごとに並べたもの。
/// 純 Swift（Foundation のみ）なので Linux でもテスト・計測できる（`tools/pdf-bench`）。
public enum PDFTextReflow {
    /// 文書全体（ページごとのテキスト）を段落に組み直し、段落を空行で区切って返す。
    public static func paragraphs(fromPages pages: [String]) -> String {
        pages.map { paragraphs(fromPageText: $0) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public static func paragraphs(fromPageText text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let nonEmpty = lines.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return "" }

        // 本文の行の長さの目安（短い行 = 段落の最終行・見出しとみなす）
        let lengths = nonEmpty.map(\.count).sorted()
        let typical = lengths[min(lengths.count - 1, lengths.count * 3 / 4)]

        var paragraphs: [String] = []
        var current = ""
        func flush() {
            let p = current.trimmingCharacters(in: .whitespaces)
            if !p.isEmpty { paragraphs.append(p) }
            current = ""
        }

        for (i, line) in lines.enumerated() {
            if line.isEmpty { flush(); continue }
            if isPageNumber(line) { continue }
            if current.isEmpty {
                current = line
            } else {
                current = join(current, line)
            }
            let next = i + 1 < lines.count ? lines[i + 1] : ""
            if endsParagraph(line, next: next, typical: typical) { flush() }
        }
        flush()
        return paragraphs.joined(separator: "\n\n")
    }

    /// 行末で段落が終わるか
    static func endsParagraph(_ line: String, next: String, typical: Int) -> Bool {
        guard !next.isEmpty else { return true }
        if isListItem(next) || isHeading(next) || isHeading(line) { return true }
        let length = Double(line.count), t = Double(typical)
        // 文末記号で終わり、本文の行より少し短い → 段落の最終行
        if let last = line.last, "。．.!?！？:：」』)）".contains(last), length < t * 0.85 { return true }
        // かなり短く、次の行が大文字・CJK で始まる → 見出しや段落の区切り
        if length < t * 0.7, let first = next.first, first.isUppercase || isCJK(first) { return true }
        return false
    }

    /// "2 Method" "3.1 Results" "第2章 …" のような番号付き見出し
    static func isHeading(_ line: String) -> Bool {
        guard line.count <= 40, let last = line.last, !"。．.!?！？,、".contains(last) else { return false }
        return line.range(of: #"^(\d+(\.\d+)*|第\d+[章節])\s*\S"#, options: .regularExpression) != nil
    }

    /// 2 行をつなぐ。英語は空白でつなぎ、行末のハイフネーションは外す。日本語・中国語は空白を入れない。
    static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        if last == "-", a.count >= 2, a[a.index(before: a.index(before: a.endIndex))].isLetter, first.isLowercase {
            return String(a.dropLast()) + b
        }
        if isCJK(last) || isCJK(first) { return a + b }
        return a + " " + b
    }

    static func isCJK(_ c: Character) -> Bool {
        c.unicodeScalars.contains { s in
            switch s.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0xAC00...0xD7AF:
                return true
            default:
                return false
            }
        }
    }

    static func isPageNumber(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: CharacterSet(charactersIn: "-–— "))
        return !t.isEmpty && t.count <= 4 && t.allSatisfy(\.isNumber)
    }

    static func isListItem(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if "•・●◦▪■-–*".contains(first) { return true }
        // "1." "2)" "(3)" など
        let head = line.prefix(4)
        return head.range(of: #"^\(?\d{1,2}[.)）]"#, options: .regularExpression) != nil
    }
}
