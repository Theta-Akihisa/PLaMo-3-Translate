import Foundation

/// PDF から取り出した「1 行ずつ改行されたテキスト」を段落単位に組み直す。
/// 段落ごとに翻訳する（直前の段落を文脈として渡す）ため、行の途中で文が切れないようにする。
///
/// 入力は PDFKit の `PDFPage.string`（または文字認識の結果）をページごとに並べたもの。
/// 純 Swift（Foundation のみ）なので Linux でもテスト・計測できる（`tools/pdf-bench`）。
public enum PDFTextReflow {
    /// 文書全体（ページごとのテキスト）を段落に組み直し、段落を空行で区切って返す。
    ///
    /// 段落はページをまたぐことがあるので、ページごとではなく文書全体を 1 つの行の列として組み直す。
    /// その前に、ページの上端・下端に繰り返し現れる行（柱・ページ番号）を取り除く。
    public static func paragraphs(fromPages pages: [String]) -> String {
        let cleaned = removePageFurniture(pages.map(lines(of:)))
        return paragraphs(fromLines: cleaned.flatMap { $0 })
    }

    /// 1 ページ分（または改行区切りの任意のテキスト）を段落に組み直す。
    public static func paragraphs(fromPageText text: String) -> String {
        paragraphs(fromPages: [text])
    }

    static func lines(of text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    // MARK: - 柱・ページ番号

    /// ページの端（上 2 行・下 3 行）として調べる行数
    static let edgeTop = 2, edgeBottom = 3

    /// 柱（ページ上下の見出し）・ページ番号を取り除く。
    ///
    /// 数字を `#` に置き換えて比べ、半数以上（2 ページ以上）のページの端に現れる行を柱とみなす
    /// （"Page 3 of 10" "— 3 —" も同じ形になる）。1 ページに複数あっても取り除くのは端に近い 1 行だけなので、
    /// 1 ページ目の表題が柱と同じ文言でも本文の表題は残る。ページの途中の数字だけの行（年・表の値）は残す。
    static func removePageFurniture(_ pages: [[String]]) -> [[String]] {
        // 空行を除いた行の位置
        let content: [[Int]] = pages.map { page in page.indices.filter { !isBlank(page[$0]) } }
        func edges(_ p: Int) -> [(index: Int, fromTop: Bool)] {
            let c = content[p]
            var out: [(Int, Bool)] = []
            for (k, i) in c.enumerated() {
                if k < edgeTop { out.append((i, true)) } else if k >= c.count - edgeBottom { out.append((i, false)) }
            }
            return out
        }
        var pagesWith: [String: Set<Int>] = [:]
        var topVotes: [String: Int] = [:]
        for p in pages.indices {
            for (i, top) in edges(p) {
                let sig = signature(pages[p][i])
                pagesWith[sig, default: []].insert(p)
                topVotes[sig, default: 0] += top ? 1 : -1
            }
        }
        let n = pages.count
        var result = pages
        for p in pages.indices {
            var remove = Set<Int>()
            var done = Set<String>()
            // 端に近い行から順に見る（上端は上から、下端は下から）
            let ordered = edges(p).sorted { a, b in
                let da = a.fromTop ? content[p].firstIndex(of: a.index)! : content[p].count - 1 - content[p].firstIndex(of: a.index)!
                let db = b.fromTop ? content[p].firstIndex(of: b.index)! : content[p].count - 1 - content[p].firstIndex(of: b.index)!
                return da < db
            }
            for (i, top) in ordered {
                let line = pages[p][i]
                let sig = signature(line)
                guard !done.contains(sig) else { continue }
                let count = pagesWith[sig]?.count ?? 0
                let running = n >= 2 && count >= 2 && count * 2 >= n
                let lonePageNumber = n == 1 && isPageNumber(line)
                guard running || lonePageNumber else { continue }
                // 柱が主に上端にあるなら上端の行だけ、下端なら下端の行だけを取り除く
                let votes = topVotes[sig] ?? 0
                if votes > 0 && !top || votes < 0 && top { continue }
                remove.insert(i)
                done.insert(sig)
            }
            result[p] = pages[p].enumerated().filter { !remove.contains($0.offset) }.map(\.element)
        }
        return result
    }

    /// 柱の比較用：数字を # にし、空白をまとめ、小文字にする
    static func signature(_ line: String) -> String {
        var s = ""
        var lastSpace = false
        for ch in line.trimmingCharacters(in: .whitespaces) {
            if ch.isNumber { if !s.hasSuffix("#") { s.append("#") }; lastSpace = false; continue }
            if ch.isWhitespace { if !lastSpace { s.append(" ") }; lastSpace = true; continue }
            s.append(contentsOf: ch.lowercased())
            lastSpace = false
        }
        return s
    }

    static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// "12" "- 3 -" "— 3 —" "Page 3" "3 / 10" "Page 3 of 10" "p. 3" のようなページ番号だけの行
    static func isPageNumber(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.range(of: #"^[-–—\s]*((page|p\.)\s*)?\d{1,4}(\s*(/|of)\s*\d{1,4})?[-–—\s]*$"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - 行の連結

    static func paragraphs(fromLines raw: [String]) -> String {
        let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }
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

    static func isListItem(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if "•・●◦▪■-–*".contains(first) { return true }
        // "1." "2)" "(3)" など
        let head = line.prefix(4)
        return head.range(of: #"^\(?\d{1,2}[.)）]"#, options: .regularExpression) != nil
    }
}
