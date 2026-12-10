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
    /// 翻訳では本文を失ったり並べ替えたりする方が、つなぎ損ねや余分な区切りより害が大きいので、
    /// 行は抽出された順のまま使う（脚注も動かさない）。
    public static func paragraphs(fromPages pages: [String]) -> String {
        let cleaned = removePageFurniture(pages.map(lines(of:)))
        var all: [String] = []
        var pageOf: [Int] = []
        var pageStarts = Set<Int>()
        for (p, page) in cleaned.enumerated() {
            if p > 0, let first = page.firstIndex(where: { !isBlank($0) }) { pageStarts.insert(all.count + first) }
            all += page
            pageOf += Array(repeating: p, count: page.count)
        }
        let context = Context(lines: all, pageOf: pageOf)
        return reflow(all, context, pageStarts: pageStarts).joined(separator: "\n\n")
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
    /// 本文を消すより柱を残す方がまし、という方針で、次のどれかに当たるページの端の行だけを柱とみなす。
    /// - 英字・和文を含み、まったく同じ文言（空白・大文字小文字は問わない）が 3 分の 1 以上（2 ページ以上）のページの端にある行
    ///   （左右のページで柱が交互に変わる文書も、奇数ページの文書も拾える）。
    /// - 数字を `#` にすると同じ形になり、その数がページとともに 1 ずつ増える（数 − ページの位置が一定の）行が
    ///   半数以上（2 ページ以上）のページの端にある行（"Page 3 of 10" "表題 3"）。英字を含まない行
    ///   （"12" "— 3 —" "3 / 10"）はページ番号の形に一致することも求める。表の数字の行（"2023 41 197"）は消さない。
    /// 1 ページに同じ形の行が複数あっても取り除くのは端に近い 1 行だけなので、1 ページ目の表題が柱と同じ文言でも本文の表題は残る。
    /// 1 ページだけの文書は、最初か最後の行がページ番号の形なら取り除く。
    static func removePageFurniture(_ pages: [[String]]) -> [[String]] {
        let n = pages.count
        // 空行を除いた行の位置
        let content: [[Int]] = pages.map { page in page.indices.filter { !isBlank(page[$0]) } }
        if n == 1 {
            let c = content[0]
            guard c.count >= 2 else { return pages }
            var page = pages[0]
            if isPageNumber(page[c[c.count - 1]]) {
                page.remove(at: c[c.count - 1])
            } else if isPageNumber(page[c[0]]) {
                page.remove(at: c[0])
            }
            return [page]
        }
        func edges(_ p: Int) -> [(index: Int, fromTop: Bool, distance: Int)] {
            let c = content[p]
            var out: [(Int, Bool, Int)] = []
            for (k, i) in c.enumerated() {
                if k < edgeTop { out.append((i, true, k)) } else if k >= c.count - edgeBottom { out.append((i, false, c.count - 1 - k)) }
            }
            return out
        }
        var exactPages: [String: Set<Int>] = [:]
        var numbered: [String: [(page: Int, numbers: [Int?])]] = [:]
        var topVotes: [String: Int] = [:]
        for p in pages.indices {
            for (i, top, _) in edges(p) {
                let line = pages[p][i]
                let sig = signature(line)
                exactPages[exactText(line), default: []].insert(p)
                numbered[sig, default: []].append((p, numbers(in: line)))
                topVotes[sig, default: 0] += top ? 1 : -1
            }
        }
        // 数字を # にした形ごとに、ページとともに増える数の位置（何番目の数か）と「数 − ページの位置」、その行があるページ
        var tracking: [String: (position: Int, offset: Int, pages: Set<Int>)] = [:]
        for (sig, occurrences) in numbered {
            var pagesBy: [Int: [Int: Set<Int>]] = [:]   // 位置 → 差 → ページ
            for o in occurrences {
                for (k, v) in o.numbers.enumerated() {
                    guard let v = v else { continue }
                    pagesBy[k, default: [:]][v - o.page, default: []].insert(o.page)
                }
            }
            var best: (position: Int, offset: Int, pages: Set<Int>)?
            for k in pagesBy.keys.sorted() {
                for d in pagesBy[k]!.keys.sorted() {
                    let s = pagesBy[k]![d]!
                    if best == nil || s.count > best!.pages.count { best = (k, d, s) }
                }
            }
            if let best = best { tracking[sig] = best }
        }
        func isFurniture(_ line: String, page p: Int) -> Bool {
            let hasLetters = line.contains { $0.isLetter }
            if hasLetters, let c = exactPages[exactText(line)]?.count, c >= 2, c * 3 >= n { return true }
            guard hasLetters || isPageNumber(line) else { return false }
            guard let t = tracking[signature(line)], t.pages.count >= 2, t.pages.count * 2 >= n else { return false }
            let nums = numbers(in: line)
            return t.position < nums.count && nums[t.position].map { $0 - p } == t.offset
        }
        var result = pages
        for p in pages.indices {
            var remove = Set<Int>()
            var done = Set<String>()
            // 端に近い行から順に見る（上端は上から、下端は下から）
            for (i, top, _) in edges(p).sorted(by: { $0.distance < $1.distance }) {
                let line = pages[p][i]
                let sig = signature(line)
                guard !done.contains(sig), isFurniture(line, page: p) else { continue }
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

    /// 柱の比較用（文言が同じか）：空白をまとめ、小文字にする。数字はそのまま
    static func exactText(_ line: String) -> String {
        line.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// 行の中の数（`signature` の # と同じ並び）。0〜9 の数字だけでできていない・長すぎるものは nil
    static func numbers(in line: String) -> [Int?] {
        var out: [Int?] = []
        var value: Int? = 0, digits = 0
        func end() {
            if digits > 0 { out.append(digits <= 9 ? value : nil) }
            value = 0
            digits = 0
        }
        for ch in line {
            guard ch.isNumber else { end(); continue }
            digits += 1
            if digits <= 9, let v = value, let d = ch.wholeNumberValue, (0...9).contains(d) {
                value = v * 10 + d
            } else {
                value = nil
            }
        }
        end()
        return out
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
        /// 行ごとの、本文の 1 行に入る幅の目安（その行のページの値）
        var capacities: [Double]
        var vocabulary: Vocabulary

        /// `pageOf` は各行のページの位置（省略すると全体で 1 ページ）
        init(lines raw: [String], pageOf: [Int]? = nil) {
            let texts = raw.map { $0.trimmingCharacters(in: .whitespaces) }
            let widths = texts.map(width)
            let pageOf = pageOf ?? Array(repeating: 0, count: raw.count)
            let nonEmpty = texts.indices.filter { !texts[$0].isEmpty }
            let global = nonEmpty.isEmpty ? 0 : lineCapacity(nonEmpty.map { widths[$0] })
            // ページによって段の幅・文字の大きさが違うことがあるので、ページごとにも求める。ただし、全体の値との差が
            // 小さい（同じ組版の）ページや行が少ないページは全体の値を使う（ページごとの値は行が少ないぶん揺れるため）
            var byPage: [Int: [Double]] = [:]
            for i in nonEmpty { byPage[pageOf[i], default: []].append(widths[i]) }
            let pageCapacity = byPage.mapValues { (w: [Double]) -> Double in
                guard w.count >= minLinesForPageCapacity else { return global }
                let own = lineCapacity(w)
                return abs(own - global) > global * pageCapacityTolerance ? own : global
            }
            capacities = pageOf.map { pageCapacity[$0] ?? global }
            vocabulary = Vocabulary(lines: texts.filter { !$0.isEmpty })
        }
    }

    /// ページごとに行の幅の目安を求めるのに必要な行数。これより少ないページは文書全体の値を使う
    static let minLinesForPageCapacity = 8
    /// ページごとの行の幅の目安を使うのは、全体の値とこの割合以上違うときだけ
    static let pageCapacityTolerance = 0.15

    /// 段落がこの文字数を超えたら、次に行が文で終わるところで区切る（区切りの無い長いテキストで、
    /// 翻訳の 1 単位が大きくなりすぎないように）
    static let maxParagraphLength = 5000

    /// 行を段落にまとめる
    static func reflow(_ raw: [String], _ context: Context, pageStarts: Set<Int> = []) -> [String] {
        // nil = 空行（段落の区切り）
        let lines: [Line?] = raw.map { r in
            let t = r.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return nil }
            // 全角空白は .whitespaces に含まれるので、取り除く前に字下げを調べる
            let indented = r.drop(while: { $0 == " " || $0 == "\t" }).first == "\u{3000}"
            return Line(text: t, indented: indented, width: width(t))
        }
        var paragraphs: [String] = []
        var current = ""
        var length = 0
        func flush() {
            let p = current.trimmingCharacters(in: .whitespaces)
            if !p.isEmpty { paragraphs.append(p) }
            current = ""
            length = 0
        }
        for (i, l) in lines.enumerated() {
            guard let line = l else { flush(); continue }
            // 段落の文字列は作り直さずに後ろへ足していく（長い段落で 2 乗の時間がかからないように）
            if current.isEmpty { current = line.text } else { append(line.text, to: &current, vocabulary: context.vocabulary) }
            length += line.text.count + 1
            guard i + 1 < lines.count, let next = lines[i + 1] else { flush(); continue }
            if length > maxParagraphLength, endsSentence(line.text) { flush(); continue }
            let after = i + 2 < lines.count ? lines[i + 2] : nil
            if endsParagraph(line, next: next, after: after, capacity: context.capacities[i],
                             nextCapacity: context.capacities[i + 1],
                             nextOnNewPage: pageStarts.contains(i + 1)) { flush() }
        }
        flush()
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

    /// 行末で段落が終わるか（`line` の次に `next`、さらに `after` が続く）。
    /// `capacity` は `line` の、`nextCapacity` は `next` の行の幅の目安（省略すると同じ）
    static func endsParagraph(_ line: Line, next: Line, after: Line?, capacity: Double,
                              nextCapacity: Double? = nil, nextOnNewPage: Bool = false) -> Bool {
        // 全角空白の字下げは日本語の段落の始まり
        if next.indented { return true }
        if let b = next.text.first, "•●◦▪■".contains(b) { return true }
        // 単語の途中のハイフネーション（次の行が小文字で始まる）→ 段落の途中
        if endsWithWordHyphen(line.text), next.text.first?.isLowercase == true { return false }
        if nextWordFits(line, next, capacity: capacity) { return true }
        // ここから先は行が右端まで埋まっている（段落の途中か、最終行がちょうど埋まった）
        guard endsSentence(line.text), let last = line.text.last, let first = next.text.first else { return false }
        // ページの最後の行が文で終わり、次のページが小文字以外で始まる → ページの区切りで段落も終わることが多い。
        // 大文字・小文字の無い文字（日本語・中国語・韓国語）では続きかどうかを判断できないので使わない
        if nextOnNewPage, !first.isLowercase, !isCaseless(last), !isCaseless(first) { return true }
        // 文で終わる行の次に、箇条書きの記号・図表の番号・独立した短い行（見出し）が来たら区切る
        if isListItem(next.text) || isCaption(next.text) { return true }
        if isStandaloneShortLine(next, after: after, capacity: nextCapacity ?? capacity) { return true }
        return false
    }

    /// 大文字・小文字の区別の無い文字（日本語・中国語・韓国語）
    static func isCaseless(_ c: Character) -> Bool {
        isCJK(c) || isHangul(c)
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
            if isCJK(ch) || isHangul(ch) { w += 1.0; continue }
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

    /// 2 行をつなぐ。英語・韓国語は空白でつなぎ、日本語・中国語は空白を入れない。
    /// 行末のハイフンは、単語を途中で折り返すために入れたもの（"transla-" + "tion"）なら外し、
    /// 複合語のハイフン（"well-" + "known"）なら残す。どちらかは文書の中のほかの箇所から判断する。
    static func join(_ a: String, _ b: String, vocabulary: Vocabulary = Vocabulary(lines: [])) -> String {
        var s = a
        append(b, to: &s, vocabulary: vocabulary)
        return s
    }

    /// `join` と同じつなぎ方で、`a` の後ろに `b` を足す（`a` は作り直さない）
    static func append(_ b: String, to a: inout String, vocabulary: Vocabulary) {
        guard let last = a.last, let first = b.first else { a += b; return }
        if endsWithWordHyphen(a) {
            // 改行のために入った文字（ソフトハイフン・U+2010）は常に外す。
            // "-" は、複合語のハイフン（次が大文字、または文書にハイフン付きの形がある）でなければ外す
            if last != "-" || first.isLowercase && !vocabulary.keepsHyphen(head: trailingLetters(a.dropLast()),
                                                                           tail: leadingLetters(b)) {
                a.removeLast()
            }
            a += b
            return
        }
        if !isCJK(last) && !isCJK(first) { a += " " }
        a += b
    }

    static func trailingLetters<S: StringProtocol>(_ s: S) -> String {
        String(s.reversed().prefix(while: { $0.isLetter }).reversed())
    }

    static func leadingLetters<S: StringProtocol>(_ s: S) -> String {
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

    /// 語の間に空白を入れない文字（日本語・中国語、全角の記号）。韓国語（ハングル）は語の間に空白を入れるので含めない
    static func isCJK(_ c: Character) -> Bool {
        c.unicodeScalars.contains { s in
            switch s.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
                return true
            default:
                return false
            }
        }
    }

    /// ハングル（音節・字母・互換字母）
    static func isHangul(_ c: Character) -> Bool {
        c.unicodeScalars.contains { s in
            switch s.value {
            case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F:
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
