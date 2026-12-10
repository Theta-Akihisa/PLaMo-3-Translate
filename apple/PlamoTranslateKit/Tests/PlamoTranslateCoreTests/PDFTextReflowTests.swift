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

    func testMixedJapaneseAndLatinSpacing() {
        XCTAssertEqual(PDFTextReflow.join("PLaMo 3 Translate は Apple", "Silicon の Mac で動きます"),
                       "PLaMo 3 Translate は Apple Silicon の Mac で動きます")
        XCTAssertEqual(PDFTextReflow.join("llama.cpp を使って", "動作します"), "llama.cpp を使って動作します")
        XCTAssertEqual(PDFTextReflow.join("モデルは", "GGUF 形式です"), "モデルはGGUF 形式です")
    }

    // MARK: - 脚注

    func testFootnoteIsMovedAfterTheContinuedParagraph() {
        let note = "1 The machine was otherwise idle during all measurements."
        let page1 = (body + [note]).joined(separator: "\n")
        let page2 = (["halves, which is why it is joined.", "Next."]).joined(separator: "\n")
        XCTAssertEqual(paras([page1, page2]), [bodyJoined + " halves, which is why it is joined.", note, "Next."])
    }

    func testNumberedLineAtPageEndIsNotAFootnoteWhenNextPageStartsAParagraph() {
        let item = "2 Method"
        let page1 = (body + ["The end.", item]).joined(separator: "\n")
        let out = paras([page1, body2.joined(separator: "\n")])
        XCTAssertEqual(out, [bodyJoined + " The end.", item, body2Joined])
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
