import XCTest
@testable import PlamoTranslateCore

/// `PFML3.segments(ofPrompt:)`: 推論側の decode の区切り（KV 再利用の単位）。
final class PFML3SegmentsTests: XCTestCase {
    private let tag = "<|plamo:tag|>"

    private func check(_ r: TranslationRequest, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        let p = try PFML3.buildPrompt(r)
        let s = PFML3.segments(ofPrompt: p)
        XCTAssertEqual(s.joined(), p, file: file, line: line)
        XCTAssertEqual(Array(s.joined().utf8), Array(p.utf8), file: file, line: line)
        XCTAssertFalse(s.contains(""), "empty segment", file: file, line: line)
        // どの区間もタグで始まる（テキストの途中では切らない）
        for seg in s { XCTAssertTrue(seg.utf8.starts(with: tag.utf8), seg, file: file, line: line) }
        return s
    }

    func testNoHistoryNoContextIsOneSegment() throws {
        let s = try check(TranslationRequest(text: "Hello.", targetLang: "ja", sourceLang: "en"))
        XCTAssertEqual(s.count, 1)
        XCTAssertTrue(s[0].hasPrefix(tag + "dataset"))
        XCTAssertTrue(s[0].hasSuffix("<|plamo:msg|>"))
    }

    func testContextIsItsOwnSegment() throws {
        let s = try check(TranslationRequest(text: "Hello.", context: "A note about the text."))
        XCTAssertEqual(s, [
            "<|plamo:tag|>dataset<|plamo:msg|>translation<|plamo:tag|>context<|plamo:msg|>A note about the text.",
            "<|plamo:tag|>input<|plamo:msg|>Hello.<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>ja<|plamo:msg|>",
        ])
    }

    func testHistoryPairsAreSegmentsAndHeaderMergesWithoutContext() throws {
        let h = [HistoryPair(source: "One.", translation: "一。"), HistoryPair(source: "Two.", translation: "二。")]
        let s = try check(TranslationRequest(text: "Three.", targetLang: "ja", sourceLang: "en", history: h))
        XCTAssertEqual(s, [
            "<|plamo:tag|>dataset<|plamo:msg|>translation"
                + "<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>One."
                + "<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>ja<|plamo:msg|>一。",
            "<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>Two."
                + "<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>ja<|plamo:msg|>二。",
            "<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>Three."
                + "<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>ja<|plamo:msg|>",
        ])
    }

    func testGlossaryJoinsTheLastSegment() throws {
        let s = try check(TranslationRequest(
            text: "Use the cache.", targetLang: "ja", sourceLang: "en", form: .polite, context: "Docs.",
            glossary: [GlossaryEntry(source: "cache", target: "キャッシュ")],
            history: [HistoryPair(source: "A.", translation: "あ。")]))
        XCTAssertEqual(s.count, 3)
        XCTAssertTrue(s[0].hasSuffix("<|plamo:tag|>context<|plamo:msg|>Docs."))
        XCTAssertTrue(s[1].hasPrefix(tag + "input"))
        XCTAssertTrue(s[1].hasSuffix("あ。"))
        XCTAssertTrue(s[2].hasPrefix(tag + "glossary<|plamo:index|>cache<|plamo:item|>キャッシュ"))
        XCTAssertTrue(s[2].hasSuffix("<|plamo:key|>form<|plamo:val|>polite<|plamo:msg|>"))
    }

    /// history を伸ばした段落では、前の段落のプロンプトの最後以外の区間が、そのまま先頭に残る（再利用の前提）
    func testGrowingHistoryKeepsLeadingSegments() throws {
        for context in [nil, "Shared context."] as [String?] {
            var window = HistoryWindow.document(limit: 3)
            var previous: [String] = []
            var grown = 0
            for k in 0..<10 {
                let r = TranslationRequest(text: "Paragraph \(k).", targetLang: "ja", sourceLang: "en",
                                           context: context, history: window.pairs)
                let s = try check(r)
                XCTAssertEqual(s.count, window.pairs.count + 1 + (context == nil ? 0 : 1))
                if window.pairs.count > 1 {
                    XCTAssertEqual(Array(s.prefix(previous.count - 1)), Array(previous.dropLast()))
                    grown += 1
                }
                if context != nil, !previous.isEmpty {
                    XCTAssertEqual(s[0], previous[0])   // 文脈の区間は毎回同じ
                }
                previous = s
                window.append(HistoryPair(source: "Paragraph \(k).", translation: "段落 \(k)。"))
            }
            XCTAssertGreaterThanOrEqual(grown, 5)
        }
    }

    func testManyShapesJoinBack() throws {
        // 結合文字で始まる・Prepend 文字で終わるテキストも（書記素クラスタがタグの `>` / `<` とつながる）
        let texts = ["x", "Line one.\nLine two.", "  spaced  ", "日本語の文。", "a<b>c|d", "\u{301}e", "x\u{600}", "👍🏽"]
        let contexts: [String?] = [nil, "", " \n", "ctx", "文脈\n二行目", "c\u{600}"]
        let glossaries: [[GlossaryEntry]] = [[], [GlossaryEntry(source: "a", target: "b")],
                                             [GlossaryEntry(source: "a\u{600}", target: "\u{301}b"), GlossaryEntry(source: "c", target: "d")]]
        var count = 0
        for t in texts {
            for c in contexts {
                for g in glossaries {
                    for n in 0..<4 {
                        let h = (0..<n).map { HistoryPair(source: "s\($0) " + t, translation: t + " t\($0)") }
                        for src in [nil, "en"] as [String?] {
                            let r = TranslationRequest(text: t, targetLang: "ja", sourceLang: src, form: n == 2 ? .plain : nil,
                                                       context: c, glossary: g, history: h)
                            let s = try check(r)
                            let hasContext = c.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                            XCTAssertEqual(s.count, n + 1 + (hasContext ? 1 : 0))
                            count += 1
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(count, 500)
    }

    func testNonPFMLStringsJoinBack() {
        for p in ["", "plain text", "<|plamo:tag|>", "<|plamo:tag|>output", "x<|plamo:tag|>output<|plamo:msg|>y<|plamo:tag|>input z",
                  "<|plamo:tag|>context<|plamo:tag|>context", "<|plamo:tag|>outputs<|plamo:msg|>a", "<|plamo:tag"] {
            let s = PFML3.segments(ofPrompt: p)
            XCTAssertEqual(s.joined(), p, p)
            XCTAssertFalse(s.isEmpty)
        }
        // 出力ヘッダの後ろに残る部分は最後の区間に含める
        XCTAssertEqual(PFML3.segments(ofPrompt: "x<|plamo:tag|>output<|plamo:msg|>y<|plamo:tag|>input z"),
                       ["x<|plamo:tag|>output<|plamo:msg|>y<|plamo:tag|>input z"])
        XCTAssertEqual(PFML3.segments(ofPrompt: "<|plamo:tag|>context<|plamo:tag|>context"),
                       ["<|plamo:tag|>context", "<|plamo:tag|>context"])
        XCTAssertEqual(PFML3.segments(ofPrompt: "<|plamo:tag|>outputs<|plamo:msg|>a"), ["<|plamo:tag|>outputs<|plamo:msg|>a"])
    }

    /// `PFML3.contextPrefix`（推論側が最初の区間を「ヘッダ＋文脈」と判定するのに使う）は、文脈があるプロンプトの先頭で、
    /// その最初の区間の先頭でもある。文脈が無い（空白だけを含む）プロンプトはこれで始まらない
    func testContextPrefixMarksPromptsWithContext() throws {
        XCTAssertEqual(PFML3.contextPrefix, "<|plamo:tag|>dataset<|plamo:msg|>translation<|plamo:tag|>context")
        let h = [HistoryPair(source: "One.", translation: "一。")]
        for history in [[], h] {
            for glossary in [[], [GlossaryEntry(source: "one", target: "一")]] {
                let with = try PFML3.buildPrompt(TranslationRequest(text: "Two.", targetLang: "ja", sourceLang: "en",
                                                                    context: "Numbers.", glossary: glossary, history: history))
                XCTAssertTrue(with.hasPrefix(PFML3.contextPrefix))
                XCTAssertEqual(PFML3.segments(ofPrompt: with).first,
                               PFML3.contextPrefix + "<|plamo:msg|>Numbers.")
                for context in [nil, "", " \n "] as [String?] {
                    let without = try PFML3.buildPrompt(TranslationRequest(text: "Two.", targetLang: "ja", sourceLang: "en",
                                                                           context: context, glossary: glossary, history: history))
                    XCTAssertFalse(without.hasPrefix(PFML3.contextPrefix))
                }
            }
        }
    }

    func testTestVectorsJoinBack() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "pfml3-test-vectors", withExtension: "json"))
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let vectors = try XCTUnwrap(obj?["vectors"] as? [[String: Any]])
        XCTAssertFalse(vectors.isEmpty)
        for v in vectors {
            let p = try XCTUnwrap(v["prompt"] as? String)
            let s = PFML3.segments(ofPrompt: p)
            XCTAssertEqual(s.joined(), p)
            XCTAssertTrue(s.last!.hasSuffix("<|plamo:msg|>"))
        }
    }
}
