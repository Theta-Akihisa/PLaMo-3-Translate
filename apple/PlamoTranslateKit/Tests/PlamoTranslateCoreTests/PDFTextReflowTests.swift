import Foundation
import XCTest
@testable import PlamoTranslateCore

/// `PDFTextReflow`（PDF の行を段落に組み直す）の挙動を固定するテスト。
/// 精度の計測は `tools/pdf-bench`（結果は docs/benchmarks/pdf-reflow.md）。
final class PDFTextReflowTests: XCTestCase {
    private func paras(_ pages: [String]) -> [String] {
        PDFTextReflow.paragraphs(fromPages: pages).components(separatedBy: "\n\n")
    }

    private func paras(_ text: String) -> [String] {
        paras([text])
    }

    /// 右端まで埋まった本文の行。同じ語を並べ替えて、幅は同じで内容の違う行を作る
    /// （同じ行がページの端に繰り返し現れると柱とみなされるため）。行の幅の目安として、どのテストでも数行含める
    private static let words = "engine runs on the device and the text never leaves your computer".split(separator: " ")
    private func line(_ k: Int) -> String {
        let n = Self.words.count
        return (0..<n).map { String(Self.words[($0 + k) % n]) }.joined(separator: " ")
    }
    private var full: String { line(7) }
    private var body: [String] { (0..<4).map(line) }
    /// 2 つ目の段落（最初の語を大文字にして、新しい文で始まるようにする）
    private var body2: [String] { (4..<8).map { $0 == 4 ? capitalized(line($0)) : line($0) } }
    private func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
    private var bodyJoined: String { body.joined(separator: " ") }
    private var body2Joined: String { body2.joined(separator: " ") }
    /// 0〜23 で互いに違う、右端まで埋まった行（12 を超えると語の順を逆にする）
    private func uniqueLine(_ k: Int) -> String {
        let l = line(k % Self.words.count)
        return k < Self.words.count ? l : l.split(separator: " ").reversed().joined(separator: " ")
    }
    /// 空白（と、指定すればハイフン）を除いた文字列。文字が失われず順序が保たれたかを比べる
    private func squeezed(_ s: String, hyphens: Bool = false) -> String {
        String(s.filter { !$0.isWhitespace && !(hyphens && $0 == "-") })
    }
    /// 右端近くまで埋まり、文で終わる行
    private let sentenceEnd = "The engine runs on the device and so your text never leaves it, ever."

    // MARK: - 基本

    func testEmptyInput() {
        XCTAssertEqual(PDFTextReflow.paragraphs(fromPages: []), "")
        XCTAssertEqual(PDFTextReflow.paragraphs(fromPages: ["", "  \n \n"]), "")
        XCTAssertEqual(PDFTextReflow.paragraphs(fromPageText: ""), "")
    }

    func testFullLinesAreJoinedWithSpace() {
        XCTAssertEqual(paras(body.joined(separator: "\n")), [bodyJoined])
    }

    func testBlankLineSeparatesParagraphs() {
        XCTAssertEqual(paras((body + ["", full]).joined(separator: "\n")), [bodyJoined, full])
    }

    func testCRLFAndCRLineEndings() {
        XCTAssertEqual(paras(body.joined(separator: "\r\n")), [bodyJoined])
        XCTAssertEqual(paras(body.joined(separator: "\r")), [bodyJoined])
    }

    func testSinglePageTextAPI() {
        XCTAssertEqual(PDFTextReflow.paragraphs(fromPageText: (body + ["The end."]).joined(separator: "\n")),
                       bodyJoined + " The end.")
    }

    func testEstimatedFullLineWidthIsTheCapacity() {
        let widths = body.map(PDFTextReflow.width)
        XCTAssertEqual(PDFTextReflow.lineCapacity(widths + [1, 2]), widths[0], accuracy: 0.001)
    }

    func testPageWithANarrowerLayoutUsesItsOwnLineCapacity() {
        // 2 ページ目だけ段が狭い（行の幅が全体の目安より大きく短い）→ そのページの目安で判断し、行ごとに切らない
        let narrowWords = "engine runs on the device and".split(separator: " ")
        let narrow: [String] = (0..<10).map { k in
            (0..<narrowWords.count).map { String(narrowWords[($0 + k) % narrowWords.count]) }.joined(separator: " ")
        }
        let wide: [String] = (0..<12).map { line($0) }
        let out = paras([wide.joined(separator: "\n"), narrow.joined(separator: "\n")])
        XCTAssertEqual(out, [(wide + narrow).joined(separator: " ")])
    }

    // MARK: - 「次の語がこの行に入ったか」の規則

    func testShortLastLineEndsParagraph() {
        let text = (body + ["This is the end.", full]).joined(separator: "\n")
        XCTAssertEqual(paras(text), [bodyJoined + " This is the end.", full])
    }

    func testFullLineEndingWithFullStopIsNotABreak() {
        // 右端そろえでない文書でも、文末で終わる行の次の語が入らなければ段落の途中（旧規則では区切っていた）
        let text = (body + [sentenceEnd, "Interoperability with older documents was the goal."]).joined(separator: "\n")
        XCTAssertEqual(paras(text), [(body + [sentenceEnd, "Interoperability with older documents was the goal."])
            .joined(separator: " ")])
    }

    func testLineWithRoomForTheNextWordIsABreak() {
        // 文末記号が無くても、次の行の最初の語が入る余白を残して改行されていれば段落の終わり
        let text = (body + ["Summary of the results", full]).joined(separator: "\n")
        XCTAssertEqual(paras(text), [bodyJoined + " Summary of the results", full])
    }

    // MARK: - ページをまたぐ段落・柱・ページ番号

    func testParagraphContinuingOnNextPageIsJoined() {
        let pages = [body.joined(separator: "\n"), (body2 + ["and it ends here."]).joined(separator: "\n")]
        XCTAssertEqual(paras(pages), [(body + body2 + ["and it ends here."]).joined(separator: " ")])
    }

    func testParagraphEndingWithShortLineAtPageEndIsNotJoined() {
        let pages = [(body + ["It ends here."]).joined(separator: "\n"), body2.joined(separator: "\n")]
        XCTAssertEqual(paras(pages), [bodyJoined + " It ends here.", body2Joined])
    }

    func testFullSentenceEndAtPageEndBreaksBeforeCapitalisedLine() {
        // ページ最後の行が右端まで埋まって文で終わり、次のページが大文字で始まる → 段落の区切り
        let pages = [(body + [sentenceEnd]).joined(separator: "\n"), body2.joined(separator: "\n")]
        XCTAssertEqual(paras(pages), [(body + [sentenceEnd]).joined(separator: " "), body2Joined])
    }

    func testRunningHeaderAndPageNumbersAreRemoved() {
        let pages = (1...3).map { n in
            (["Design Notes for the Import Pipeline"] + [line(n), line(n + 4), line(n + 8)] + ["Page \(n) of 3"])
                .joined(separator: "\n")
        }
        let expected = (1...3).flatMap { n in [line(n), line(n + 4), line(n + 8)] }.joined(separator: " ")
        XCTAssertEqual(paras(pages), [expected])
    }

    func testRunningHeaderAtPageEndInContentStreamOrderIsRemoved() {
        // Chromium などは柱を本文の後に描くので、PDFKit の文字列ではページの最後に来ることがある
        let pages = [(body + ["Annual Review 2024", "- 1 -"]).joined(separator: "\n"),
                     (body2 + ["Annual Review 2024", "- 2 -"]).joined(separator: "\n")]
        XCTAssertEqual(paras(pages), [(body + body2).joined(separator: " ")])
    }

    func testTitleEqualToRunningHeaderIsKeptOnFirstPage() {
        let title = "Notes on Importing PDF Documents"
        let pages = [([title] + body + [title, "1"]).joined(separator: "\n"),
                     (body2 + [title, "2"]).joined(separator: "\n")]
        let out = paras(pages)
        XCTAssertEqual(out.first, title)
        XCTAssertEqual(out.filter { $0.contains(title) }.count, 1)
    }

    func testNumberOnlyLinesInsideThePageAreKept() {
        // 年・表の値だけの行は、ページの端に繰り返し現れるのでなければ消さない（旧規則では消していた）
        let page1 = (["Engineering Review", "2024", "First public release", "128", "Supported languages"] + body)
            .joined(separator: "\n")
        let out = paras([page1, body2.joined(separator: "\n")])
        XCTAssertEqual(Array(out.prefix(5)), ["Engineering Review", "2024", "First public release", "128",
                                              "Supported languages"])
    }

    func testPageNumberOfSinglePageIsRemoved() {
        XCTAssertEqual(paras((body + ["— 1 —"]).joined(separator: "\n")), [bodyJoined])
    }

    func testPageNumberPatterns() {
        for s in ["12", "- 3 -", "— 3 —", "Page 3", "page 3 of 10", "3 / 10", "p. 7"] {
            XCTAssertTrue(PDFTextReflow.isPageNumber(s), s)
        }
        for s in ["2.5 GB", "Page three", "12 of the 40 runs"] {
            XCTAssertFalse(PDFTextReflow.isPageNumber(s), s)
        }
    }

    // MARK: - 見出し・箇条書き・図表

    func testNumberedHeadingAfterFullSentenceLine() {
        let text = (body + [sentenceEnd, "2 Method"] + body2).joined(separator: "\n")
        XCTAssertEqual(paras(text), [(body + [sentenceEnd]).joined(separator: " "), "2 Method", body2Joined])
    }

    func testUnnumberedHeadingAfterFullSentenceLine() {
        let text = (body + [sentenceEnd, "Background"] + body2).joined(separator: "\n")
        XCTAssertEqual(paras(text), [(body + [sentenceEnd]).joined(separator: " "), "Background", body2Joined])
    }

    func testWrappedLineStartingWithNumberIsNotAHeading() {
        // 旧規則は「数字で始まる 40 文字以下の行」を見出しとみなして段落を切っていた
        let lines = body + ["10 percent of the requests were longer than two thousand tokens in all", "cases."]
        let text = lines.joined(separator: "\n")
        XCTAssertEqual(paras(text), [lines.joined(separator: " ")])
    }

    func testBulletItemsAreSeparateParagraphs() {
        let items = ["• Remove running headers", "• Join paragraphs across pages", "• Keep numbers"]
        XCTAssertEqual(paras((body + items).joined(separator: "\n")), [bodyJoined] + items)
    }

    func testNumberedItemsAfterSentenceAreSeparated() {
        let first = "1. The engine runs on the device and your text never leaves it, ever."
        let lines = [first, "2. Headings are short.", "3. Lists are common."]
        XCTAssertEqual(paras((body + [sentenceEnd] + lines).joined(separator: "\n")),
                       [(body + [sentenceEnd]).joined(separator: " ")] + lines)
    }

    func testWrappedLinesStartingWithDashParenOrBracketAreJoined() {
        // 文の途中で折り返した行が "- " "(2)" "[3]" で始まっても箇条書きにしない
        let lines = body + [
            "- which is small - is reused between requests and we measured three",
            "(1) the time to the first token, (2) the total time and the memory use of",
            "[3] reports for the same machine in the first release of the engine on",
            "last year.",
        ]
        XCTAssertEqual(paras(lines.joined(separator: "\n")), [lines.joined(separator: " ")])
    }

    func testListItemPatterns() {
        for s in ["• item", "- item", "1. item", "2) item", "(3) item", "[4] A. Tanaka", "（5）項目", "6．項目", "①項目", "・項目"] {
            XCTAssertTrue(PDFTextReflow.isListItem(s), s)
        }
        for s in ["2019. The", "-based", "10 percent", "(see above)", "[2], line"] {
            XCTAssertFalse(PDFTextReflow.isListItem(s), s)
        }
    }

    func testReferenceItemsAreSeparated() {
        let refs = [
            "[1] A. Tanaka and B. Lee. Streaming inference on consumer hardware 2022.",
            "[2] C. Moreau. A practical guide to PDF text extraction. Report, 2020.",
            "[3] H. Berg. Line breaking for proportional fonts revisited in 2019.",
        ]
        XCTAssertEqual(paras((body + ["The end."] + refs).joined(separator: "\n")),
                       [bodyJoined + " The end."] + refs)
    }

    func testCaptionAfterFullSentenceLineIsSeparated() {
        let caption = "Figure 2: Memory use of a long translation."
        let out = paras((body + [sentenceEnd, caption] + body2).joined(separator: "\n"))
        XCTAssertEqual(out, [(body + [sentenceEnd]).joined(separator: " "), caption, body2Joined])
    }

    // MARK: - ハイフン

    func testLineEndHyphenationIsRemoved() {
        let lines = body + ["The engine runs on the device and the text never leaves the transla-",
                            "tion engine."]
        XCTAssertTrue(paras(lines.joined(separator: "\n"))[0].hasSuffix("leaves the translation engine."))
    }

    func testCompoundWordHyphenIsKeptWhenTheDocumentUsesIt() {
        // "well-known" がほかの箇所にハイフン付きで出てくる → 行末のハイフンは複合語のもの
        let lines = body + ["This is well-known. The engine runs on the device and it is well-",
                            "known to users."]
        XCTAssertTrue(paras(lines.joined(separator: "\n"))[0].hasSuffix("it is well-known to users."))
    }

    func testSoftHyphenUnicodeHyphenAndCapitalisedContinuation() {
        XCTAssertEqual(PDFTextReflow.join("inter\u{00AD}", "national"), "international")
        XCTAssertEqual(PDFTextReflow.join("inter\u{2010}", "national"), "international")
        XCTAssertEqual(PDFTextReflow.join("non-", "English"), "non-English")
        XCTAssertEqual(PDFTextReflow.join("well-", "known", vocabulary: .init(lines: ["a well-known b"])), "well-known")
        XCTAssertEqual(PDFTextReflow.join("well-", "known"), "wellknown")
    }

    // MARK: - 日本語

    func testJapaneseLinesJoinWithoutSpace() {
        let lines = [
            "翻訳はすべて端末の中で行われ、文書が外部に送信されることはありませ",
            "ん。段落ごとに翻訳し、直前の段落を文脈としてモデルに渡しています。",
            "最初の試作版は2019年の秋に作られました。",
        ]
        XCTAssertEqual(paras(lines.joined(separator: "\n")), [lines.joined()])
    }

    func testJapaneseFullWidthIndentStartsParagraph() {
        // 前の段落の最後の行が右端まで埋まっていても、全角空白の字下げで新しい段落とわかる
        let lines = [
            "\u{3000}翻訳はすべて端末の中で行われ、文書が外部に送信されることはありませ",
            "ん。段落ごとに翻訳し、直前の段落を文脈としてモデルに渡しています。",
            "\u{3000}最初の試作版は二〇一九年の秋に作られました。計測にはノートパソコン",
            "を使いました。",
        ]
        XCTAssertEqual(paras(lines.joined(separator: "\n")),
                       [(lines[0] + lines[1]).trimmingCharacters(in: .whitespaces),
                        (lines[2] + lines[3]).trimmingCharacters(in: .whitespaces)])
    }

    func testFullPageFinalJapaneseSentenceDoesNotForceABreak() {
        // 日本語は次のページの先頭で続きかどうかを判断できないので、「ページ末の文末で区切る」規則を使わない
        let page1 = ["翻訳はすべて端末の中で行われ、文書が外部に送信されることはありませ",
                     "ん。段落ごとに翻訳し、直前の段落を文脈としてモデルに渡しています。"]
        let page2 = ["計測には同じノートパソコンを使い、ほかのアプリケーションは閉じまし",
                     "た。"]
        XCTAssertEqual(paras([page1.joined(separator: "\n"), page2.joined(separator: "\n")]),
                       [(page1 + page2).joined()])
    }

    func testKoreanLinesJoinWithSpace() {
        XCTAssertEqual(PDFTextReflow.join("번역은 모두 기기 안에서", "이루어집니다."), "번역은 모두 기기 안에서 이루어집니다.")
        XCTAssertEqual(PDFTextReflow.join("ㄱ", "ㄴ"), "ㄱ ㄴ")
        let lines = ["번역은 모두 기기 안에서 이루어지며 문서가 외부로 전송되는 일은", "없습니다."]
        XCTAssertEqual(paras(lines.joined(separator: "\n")), [lines.joined(separator: " ")])
    }

    func testMixedJapaneseAndLatinSpacing() {
        XCTAssertEqual(PDFTextReflow.join("PLaMo 3 Translate は Apple", "Silicon の Mac で動きます"),
                       "PLaMo 3 Translate は Apple Silicon の Mac で動きます")
        XCTAssertEqual(PDFTextReflow.join("llama.cpp を使って", "動作します"), "llama.cpp を使って動作します")
        XCTAssertEqual(PDFTextReflow.join("モデルは", "GGUF 形式です"), "モデルはGGUF 形式です")
    }

    // MARK: - 脚注（動かさない）

    func testFootnoteStaysInPlace() {
        // 脚注を段落の後ろへ移す処理は、本文を脚注と誤認して並べ替えることがあったので取りやめた。抽出された順のまま
        let note = "1 The machine was otherwise idle during all measurements."
        let page1 = (body + [note]).joined(separator: "\n")
        let page2 = (["halves, which is why it is joined.", "Next."]).joined(separator: "\n")
        let out = paras([page1, page2])
        XCTAssertTrue(out[0].hasPrefix(bodyJoined + " " + note))
        XCTAssertEqual(squeezed(out.joined()), squeezed(page1 + page2))
    }

    func testBodyLineStartingWithNumberNearPageBottomKeepsTextOrder() {
        // "12 engines …" は脚注の形（数字＋空白）だが本文。次のページが小文字で続いても、行の順序は変えない
        let numbered = "12 engines run on the device and the text never leaves your computer"
        let page1 = (body + [numbered, line(9)]).joined(separator: "\n")
        let page2 = (["and it ends here.", "Next."]).joined(separator: "\n")
        let out = paras([page1, page2])
        XCTAssertEqual(out, [(body + [numbered, line(9), "and it ends here."]).joined(separator: " "), "Next."])
    }

    func testNumberedLineAtPageEndIsNotAFootnoteWhenNextPageStartsAParagraph() {
        let item = "2 Method"
        let page1 = (body + ["The end.", item]).joined(separator: "\n")
        let out = paras([page1, body2.joined(separator: "\n")])
        XCTAssertEqual(out, [bodyJoined + " The end.", item, body2Joined])
    }

    // MARK: - 柱の誤検出（本文を消さない）

    func testTablePagesWithoutPageNumbersKeepNumericRows() {
        // 表の数字だけの行がページの端にそろっても、ページ番号（ページとともに 1 ずつ増える数）でなければ消さない
        let third: [String] = (8..<12).map { line($0) }
        let pageLines: [[String]] = [
            ["Year Requests Tokens"] + body + ["2023 41 197", "128"],
            ["2024 60 770", "2024"] + body2 + ["2025 75 912", "7"],
            ["2026 81 999", "64"] + third + ["2027 90 1024", "3"],
        ]
        let pages = pageLines.map { $0.joined(separator: "\n") }
        let out = PDFTextReflow.paragraphs(fromPages: pages)
        for row in ["2023 41 197", "128", "2024 60 770", "2024", "2025 75 912", "7", "2026 81 999", "64",
                    "2027 90 1024", "3"] {
            XCTAssertTrue(out.contains(row), row)
        }
        XCTAssertEqual(squeezed(out), squeezed(pages.joined()))
    }

    func testOddPageCountWithAlternatingHeadersRemovesThem() {
        // 左右のページで柱が交互に変わる 5 ページの文書：右の柱は 2 ページにしか無い（半数未満）が、同じ文言なので柱
        let bodyLines: [[String]] = (0..<5).map { (p: Int) -> [String] in (0..<4).map { uniqueLine(p * 4 + $0) } }
        let pages: [String] = (0..<5).map { (p: Int) -> String in
            let header = p % 2 == 0 ? "Design Notes for the Import Pipeline" : "Chapter Two: Line Breaking"
            let lines: [String] = [header] + bodyLines[p] + ["\(p + 1)"]
            return lines.joined(separator: "\n")
        }
        XCTAssertEqual(paras(pages), [bodyLines.joined().joined(separator: " ")])
    }

    func testSinglePageNumberIsOnlyRemovedAtTheFirstOrLastLine() {
        let text = (body + ["128", "the end of the table."]).joined(separator: "\n")
        XCTAssertTrue(PDFTextReflow.paragraphs(fromPageText: text).contains("128"))
        XCTAssertEqual(paras((["3"] + body).joined(separator: "\n")), [bodyJoined])
    }

    // MARK: - 長い段落

    func testVeryLongRunIsSplitAtASentenceEndWithoutLosingText() {
        // 区切りの無い長いテキストは、5000 字を超えたら次の文末で区切る。文字は失わない
        var lines: [String] = []
        // 10 行ごとに文で終わる（どの行も右端まで埋まっているので、長さの上限が無ければ 1 段落になる）
        for k in 0..<160 { lines.append(k % 10 == 9 ? line(k) + "." : line(k)) }
        let out = paras(lines.joined(separator: "\n"))
        XCTAssertGreaterThan(out.count, 1)
        for p in out.dropLast() {
            XCTAssertTrue(p.hasSuffix("."))
            XCTAssertGreaterThan(p.count, PDFTextReflow.maxParagraphLength)
            XCTAssertLessThan(p.count, PDFTextReflow.maxParagraphLength + 1000)
        }
        XCTAssertEqual(out.joined(separator: " "), lines.joined(separator: " "))
    }

    // MARK: - 失わない・並べ替えない（コーパスに似た入力）

    /// 各ページの行。"@" で始まる行は柱・ページ番号（取り除かれてよい）
    private var corpusLikeFixtures: [(name: String, pages: [[String]])] {
        typealias Pages = [[String]]
        let ja = ["翻訳はすべて端末の中で行われ、文書が外部に送信されることはありませ", "ん。段落ごとに翻訳し、直前の段落を文脈としてモデルに渡しています。"]
        let splits = [("transla-", "tion"), ("docu-", "ment"), ("compu-", "ter")]
        let headers: Pages = (1...3).map { (n: Int) -> [String] in
            let header = ["@Design Notes for the Import Pipeline", line(n), line(n + 4)]
            return header + ["the " + splits[n - 1].0, splits[n - 1].1 + " of page \(n).", "@Page \(n) of 3"]
        }
        let footnotes: Pages = [body + ["1 The machine was otherwise idle.", "* Measured twice."], ["halves of it.", "Next."]]
        let numberedBody: Pages = [body + ["12 engines run on the device and the text never leaves your computer", "@- 1 -"],
                                   ["and it ends here.", "@- 2 -"]]
        let table: Pages = [body + ["2023 41 197", "@1"], ["2024 60 770"] + body2 + ["@2"], ["2025 75 912", "128", "@3"]]
        let reportTitle = "Annual Engineering Review 2024"
        let report: Pages = [["@" + reportTitle, reportTitle, "2024"] + body + ["@1 / 2"],
                             ["@" + reportTitle] + body2 + ["Figure 2: Memory use.", "@2 / 2"]]
        let japanese: Pages = [["@開発ガイド", "\u{3000}" + ja[0], ja[1], "@— 1 —"],
                               ["@開発ガイド", "計測には同じノートパソコンを使い、ほかのアプリケーションは閉じまし", "た。", "@— 2 —"]]
        let alternating: Pages = (0..<5).map { (p: Int) -> [String] in
            let header = "@" + (p % 2 == 0 ? "Design Notes" : "Line Breaking")
            let lines: [String] = (0..<3).map { uniqueLine(p * 3 + $0) }
            return [header] + lines + ["@\(p + 1)"]
        }
        let lists: Pages = [body + [sentenceEnd, "• Remove headers", "(1) the first item", "[2] A. Tanaka. Report, 2020."],
                            ["- which is small", "2) last"]]
        let korean: Pages = [["번역은 모두 기기 안에서 이루어지며 문서가 외부로 전송되는 일은", "없습니다. 단락마다 번역합니다."]]
        let singlePage: Pages = [body + ["@— 1 —"]]
        return [("headers", headers), ("footnotes", footnotes), ("numbered-body", numberedBody), ("table", table),
                ("report", report), ("japanese", japanese), ("alternating", alternating), ("lists", lists),
                ("korean", korean), ("single-page", singlePage)]
    }

    func testCorpusLikeFixturesLoseNoTextAndKeepOrder() {
        for (name, fixture) in corpusLikeFixtures {
            let pages = fixture.map { $0.map { $0.hasPrefix("@") ? String($0.dropFirst()) : $0 }.joined(separator: "\n") }
            let kept = fixture.flatMap { $0.filter { !$0.hasPrefix("@") } }
            let out = PDFTextReflow.paragraphs(fromPages: pages)
            // 空白と行末のハイフン（外してよい）を除いて、残すべき行の文字が同じ順にちょうど 1 回ずつ出る
            XCTAssertEqual(squeezed(out, hyphens: true), squeezed(kept.joined(), hyphens: true), name)
        }
    }

    // MARK: - 補助

    func testWidthAndFirstWord() {
        XCTAssertEqual(PDFTextReflow.width("日本語"), 3.0, accuracy: 0.001)
        XCTAssertGreaterThan(PDFTextReflow.width("MMMM"), PDFTextReflow.width("iiii"))
        XCTAssertEqual(PDFTextReflow.firstWord("well-known words"), "well-")
        XCTAssertEqual(PDFTextReflow.firstWord("ん。段落"), "ん。")
        XCTAssertEqual(PDFTextReflow.firstWord("Swift で"), "Swift")
    }
}
