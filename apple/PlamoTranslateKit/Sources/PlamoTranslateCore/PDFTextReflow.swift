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
        // ページ下部の脚注は、次のページに続く段落の途中に割り込む。本文から外し、続く段落の後ろに置く
        var body: [String] = []
        var notes: [(anchor: Int, lines: [String])] = []
        var pendingNote: [String]?
        var pageStarts = Set<Int>()
        for (p, page) in cleaned.enumerated() {
            var page = page
            if let note = pendingNote, let first = page.firstIndex(where: { !isBlank($0) }) {
                notes.append((anchor: body.count + first, lines: note))
                pendingNote = nil
            }
            if p + 1 < cleaned.count, let k = footnoteStart(page, nextPage: cleaned[p + 1]) {
                pendingNote = Array(page[k...])
                page = Array(page[..<k])
            }
            if p > 0, let first = page.firstIndex(where: { !isBlank($0) }) { pageStarts.insert(body.count + first) }
            body += page
        }
        if let note = pendingNote { notes.append((anchor: body.count, lines: note)) }

        let all = body + notes.flatMap(\.lines)
        let context = Context(lines: all)
        var paragraphs = reflow(body, context, pageStarts: pageStarts)
        // 脚注は、つながった段落（anchor の行を含む段落）の直後に入れる。後ろから入れて位置をずらさない
        for note in notes.reversed() {
            let at = paragraphs.firstIndex(where: { $0.lastLine >= note.anchor }).map { $0 + 1 } ?? paragraphs.count
            paragraphs.insert(contentsOf: reflow(note.lines, context), at: at)
        }
        return paragraphs.map(\.text).joined(separator: "\n\n")
    }

    /// 脚注の始まり："1 ..." "* ..." "† ..." "¹ ..." "※ ..." "注1 ..."
    static func isFootnoteStart(_ s: String) -> Bool {
        s.range(of: #"^([*†‡§※]\s*\S|[¹²³⁴⁵⁶⁷⁸⁹⁰]+\s*\S|\d{1,2}\s+\S|注\s?\d*[\s:：])"#, options: .regularExpression) != nil
    }

    /// ページ下部の脚注の最初の行の位置。次のページが小文字（段落の続き）で始まり、
    /// ページの最後の数行に「文の途中で終わる行」の直後から始まる脚注の記号がある場合だけ脚注とみなす。
    static func footnoteStart(_ page: [String], nextPage: [String]) -> Int? {
        guard let next = nextPage.first(where: { !isBlank($0) }),
              next.trimmingCharacters(in: .whitespaces).first?.isLowercase == true else { return nil }
        let idx = page.indices.filter { !isBlank(page[$0]) }
        guard idx.count >= 2 else { return nil }
        for (k, i) in idx.enumerated().suffix(6) where k > 0 {
            let line = page[i].trimmingCharacters(in: .whitespaces)
            let prev = page[idx[k - 1]].trimmingCharacters(in: .whitespaces)
            if isFootnoteStart(line), !endsSentence(prev) { return i }
        }
        return nil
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

    /// 段落の組み立てに使う 1 行分の情報
    struct Line {
        var text: String        // 前後の空白を除いた行
        var indented: Bool      // 行頭が全角空白（日本語の段落の字下げ）
        var width: Double       // 推定の行幅（em）
    }

    /// 文書全体から求める、行の連結の判断材料
    struct Context {
        var capacity: Double
        var vocabulary: Vocabulary

        init(lines raw: [String]) {
            let texts = raw.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            capacity = texts.isEmpty ? 0 : lineCapacity(texts.map(width))
            vocabulary = Vocabulary(lines: texts)
        }
    }

    /// 行を段落にまとめる。`lastLine` は段落の最後の行の位置（`raw` の添字）
    static func reflow(_ raw: [String], _ context: Context, pageStarts: Set<Int> = []) -> [(text: String, lastLine: Int)] {
        // nil = 空行（段落の区切り）
        let lines: [Line?] = raw.map { r in
            let t = r.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return nil }
            // 全角空白は .whitespaces に含まれるので、取り除く前に字下げを調べる
            let indented = r.drop(while: { $0 == " " || $0 == "\t" }).first == "\u{3000}"
            return Line(text: t, indented: indented, width: width(t))
        }
        var paragraphs: [(text: String, lastLine: Int)] = []
        var current = ""
        func flush(_ i: Int) {
            let p = current.trimmingCharacters(in: .whitespaces)
            if !p.isEmpty { paragraphs.append((p, i)) }
            current = ""
        }
        for (i, l) in lines.enumerated() {
            guard let line = l else { flush(i); continue }
            current = current.isEmpty ? line.text : join(current, line.text, vocabulary: context.vocabulary)
            guard i + 1 < lines.count, let next = lines[i + 1] else { flush(i); continue }
            let after = i + 2 < lines.count ? lines[i + 2] : nil
            if endsParagraph(line, next: next, after: after, capacity: context.capacity,
                             nextOnNewPage: pageStarts.contains(i + 1)) { flush(i) }
        }
        flush(lines.count)
        return paragraphs
    }

    /// 本文の 1 行に入る幅の目安：行幅の 80 パーセンタイル（短い最終行・見出しを除いた本文の行の幅に近い）
    static func lineCapacity(_ widths: [Double]) -> Double {
        let sorted = widths.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.8))]
    }

    /// 次の行の最初の語がこの行に収まる余白が残っているか。
    /// 収まるのに改行されている → 行の長さではなく段落の終わり（見出し・短い行）で改行されている。
    /// 右端がそろっていない文書でも成り立つので、行の長さだけで判断するより誤りが少ない。
    static let fitSlack = 0.03

    static func nextWordFits(_ line: Line, _ next: Line, capacity: Double) -> Bool {
        let word = firstWord(next.text)
        let gap = isCJK(line.text.last ?? " ") || isCJK(word.first ?? " ") ? 0 : spaceWidth
        return line.width + gap + width(word) <= capacity * (1 - fitSlack)
    }

    /// 行末で段落が終わるか（`line` の次に `next`、さらに `after` が続く）
    static func endsParagraph(_ line: Line, next: Line, after: Line?, capacity: Double,
                              nextOnNewPage: Bool = false) -> Bool {
        // 全角空白の字下げは日本語の段落の始まり
        if next.indented { return true }
        if let b = next.text.first, "•●◦▪■".contains(b) { return true }
        // 単語の途中のハイフネーション（次の行が小文字で始まる）→ 段落の途中
        if endsWithWordHyphen(line.text), next.text.first?.isLowercase == true { return false }
        if nextWordFits(line, next, capacity: capacity) { return true }
        // ここから先は行が右端まで埋まっている（段落の途中か、最終行がちょうど埋まった）
        guard endsSentence(line.text) else { return false }
        // ページの最後の行が文で終わり、次のページが小文字以外で始まる → ページの区切りで段落も終わることが多い
        if nextOnNewPage, let first = next.text.first, !first.isLowercase { return true }
        // 文で終わる行の次に、箇条書きの記号・図表の番号・独立した短い行（見出し）が来たら区切る
        if isListItem(next.text) || isCaption(next.text) { return true }
        if isStandaloneShortLine(next, after: after, capacity: capacity) { return true }
        return false
    }

    /// 見出しのような 1 行だけの短い行（文末記号で終わらず、次の行の語が入る余白がある）
    static func isStandaloneShortLine(_ line: Line, after: Line?, capacity: Double) -> Bool {
        guard line.width < capacity * 0.7, !endsSentence(line.text), !line.text.hasSuffix(",") else { return false }
        guard let after = after else { return true }
        return nextWordFits(line, after, capacity: capacity)
    }

    static func endsSentence(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return "。．.!?！？:：」』".contains(last)
    }

    static func endsWithWordHyphen(_ s: String) -> Bool {
        let chars = Array(s.suffix(2))
        return chars.count == 2 && "-\u{2010}\u{00AD}".contains(chars[1]) && chars[0].isLetter
    }

    /// "Figure 2:" "Fig. 3" "Table 1." "図1" "表 2" で始まる図表の説明
    static func isCaption(_ s: String) -> Bool {
        s.range(of: #"^(Figure|Fig\.|Table|図|表)\s*\d+"#, options: .regularExpression) != nil
    }

    /// 次の行の先頭の「これ以上分けられない」まとまり：英数字は空白（または語中のハイフン）まで、
    /// 日本語は 1 文字（行頭に置けない句読点・閉じ括弧が続く場合はそれも含める）
    static func firstWord(_ s: String) -> String {
        guard let first = s.first else { return "" }
        if isCJK(first) {
            var w = String(first)
            for ch in s.dropFirst() {
                guard "、。，．」』）】〕〉》ー・？！ぁぃぅぇぉっゃゅょァィゥェォッャュョ".contains(ch) else { break }
                w.append(ch)
            }
            return w
        }
        var w = ""
        for ch in s {
            if ch == " " || isCJK(ch) { break }
            w.append(ch)
            if ch == "-" && w.count > 1 { break }
        }
        return w
    }

    static let spaceWidth = 0.28

    /// 文字幅の大まかな推定（em）。プロポーショナルフォントの行の幅を比べるためのもので、厳密である必要はない
    static func width(_ s: String) -> Double {
        var w = 0.0
        for ch in s {
            if isCJK(ch) { w += 1.0; continue }
            switch ch {
            case " ": w += spaceWidth
            case "i", "l", "j", "t", "f", "I", ".", ",", ";", ":", "'", "!", "|", "(", ")", "[", "]": w += 0.3
            case "r", "-", "\"", "/", "s": w += 0.4
            case "m", "w", "M", "W": w += 0.85
            default:
                if ch.isUppercase { w += 0.68 } else { w += 0.52 }
            }
        }
        return w
    }

    /// 2 行をつなぐ。英語は空白でつなぎ、日本語・中国語は空白を入れない。
    /// 行末のハイフンは、単語を途中で折り返すために入れたもの（"transla-" + "tion"）なら外し、
    /// 複合語のハイフン（"well-" + "known"）なら残す。どちらかは文書の中のほかの箇所から判断する。
    static func join(_ a: String, _ b: String, vocabulary: Vocabulary = Vocabulary(lines: [])) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        if endsWithWordHyphen(a) {
            // 改行のために入った文字（ソフトハイフン・U+2010）は常に外す
            if last != "-" { return String(a.dropLast()) + b }
            if first.isLowercase, !vocabulary.keepsHyphen(head: trailingLetters(String(a.dropLast())),
                                                          tail: leadingLetters(b)) {
                return String(a.dropLast()) + b
            }
            return a + b
        }
        if isCJK(last) || isCJK(first) { return a + b }
        return a + " " + b
    }

    static func trailingLetters(_ s: String) -> String {
        String(s.reversed().prefix(while: { $0.isLetter }).reversed())
    }

    static func leadingLetters(_ s: String) -> String {
        String(s.prefix(while: { $0.isLetter }))
    }

    /// 文書に出てくる語（行末・行頭で分かれた語は除く）。行末のハイフンを残すかの判断に使う
    struct Vocabulary {
        var words: Set<String> = []      // ハイフンを含まない語
        var hyphenated: Set<String> = [] // 複合語の隣り合う 2 語（"well-known" → "well-known"、"state-of-the-art" → "state-of" …）

        init(lines: [String]) {
            for (i, line) in lines.enumerated() {
                var tokens = line.split(separator: " ").map(String.init)
                if endsWithWordHyphen(line), !tokens.isEmpty { tokens.removeLast() }
                if i > 0, endsWithWordHyphen(lines[i - 1]), !tokens.isEmpty { tokens.removeFirst() }
                for t in tokens {
                    let parts = t.lowercased().split(separator: "-", omittingEmptySubsequences: false)
                        .map { String($0.filter { $0.isLetter }) }
                    if parts.count == 1 {
                        if !parts[0].isEmpty { words.insert(parts[0]) }
                        continue
                    }
                    for (x, y) in zip(parts, parts.dropFirst()) where !x.isEmpty && !y.isEmpty {
                        hyphenated.insert(x + "-" + y)
                    }
                }
            }
        }

        /// 行末で "head-" と "tail" に分かれた語のハイフンを残すか
        func keepsHyphen(head: String, tail: String) -> Bool {
            let h = head.lowercased(), t = tail.lowercased()
            guard !h.isEmpty, !t.isEmpty else { return false }
            if words.contains(h + t) { return false }          // ハイフンなしの形がほかにある
            // ハイフン付きの形がほかにあれば複合語。手がかりが無ければ外す（自動ハイフネーションの方が多い。
            // 「両方の語が単独でも出てくれば残す」規則も試したが、計測では差が無かったので採らなかった）
            return hyphenated.contains(h + "-" + t)
        }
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

    /// 箇条書きの項目の始まり："•" "-" "1." "2)" "(3)" "[4]" "（5）" "6．" "①" "・"
    static func isListItem(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if "•●◦▪■・※".contains(first) { return true }
        return line.range(of: #"^([-–*]\s|\(?\d{1,3}[.)]\s|\[\d{1,3}\]\s|（\d{1,3}）|\d{1,3}．|[①-⑳])"#,
                          options: .regularExpression) != nil
    }
}
