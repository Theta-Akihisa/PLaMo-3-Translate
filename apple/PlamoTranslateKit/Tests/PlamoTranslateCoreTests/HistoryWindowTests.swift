import XCTest
@testable import PlamoTranslateCore

final class HistoryWindowTests: XCTestCase {
    private func pair(_ i: Int, length: Int = 10) -> HistoryPair {
        let s = "s\(i)"
        let t = "t\(i)"
        return HistoryPair(source: s + String(repeating: "x", count: max(0, length - s.count)), translation: t)
    }

    private func sources(_ w: HistoryWindow) -> [String] { w.pairs.map { String($0.source.prefix(while: { $0 != "x" })) } }

    func testDefaults() {
        let w = HistoryWindow(limit: 3)
        XCTAssertEqual(w.limit, 3)
        XCTAssertEqual(w.capacity, 9)
        XCTAssertEqual(w.maxCharacters, HistoryWindow.defaultMaxCharacters)
        XCTAssertTrue(w.isHysteretic)
        XCTAssertEqual(w.pairs, [])
    }

    func testGrowsAppendOnlyUpToCapacity() {
        var w = HistoryWindow(limit: 3, capacity: 6, maxCharacters: nil)
        var previous: [HistoryPair] = []
        for i in 0..<6 {
            w.append(pair(i))
            // 伸びている間は前回の history が今回の先頭にそのまま残る（プロンプトの先頭が一致する）
            XCTAssertEqual(Array(w.pairs.prefix(previous.count)), previous)
            XCTAssertEqual(w.pairs.count, i + 1)
            previous = w.pairs
        }
    }

    func testTrimsBackToLimitInOneStep() {
        var w = HistoryWindow(limit: 3, capacity: 6, maxCharacters: nil)
        for i in 0..<7 { w.append(pair(i)) }
        XCTAssertEqual(sources(w), ["s4", "s5", "s6"])
        // 縮めた後はまた追記のみで伸びる
        w.append(pair(7))
        XCTAssertEqual(sources(w), ["s4", "s5", "s6", "s7"])
    }

    func testCycleLengthAndCountsOverManyParagraphs() {
        var w = HistoryWindow(limit: 2, capacity: 5, maxCharacters: nil)
        var counts: [Int] = []
        for i in 0..<12 {
            counts.append(w.pairs.count)   // 段落 i のリクエストに渡す件数
            w.append(pair(i))
        }
        XCTAssertEqual(counts, [0, 1, 2, 3, 4, 5, 2, 3, 4, 5, 2, 3])
        XCTAssertTrue(counts.allSatisfy { $0 <= 5 })
    }

    func testSlidingMatchesSuffixOfAll() {
        var w = HistoryWindow.sliding(limit: 3)
        XCTAssertFalse(w.isHysteretic)
        var all: [HistoryPair] = []
        for i in 0..<8 {
            XCTAssertEqual(w.pairs, Array(all.suffix(3)), "i=\(i)")
            w.append(pair(i))
            all.append(pair(i))
        }
        XCTAssertEqual(w.pairs, Array(all.suffix(3)))
    }

    func testCapacityBelowLimitIsClampedToLimit() {
        let w = HistoryWindow(limit: 4, capacity: 2)
        XCTAssertEqual(w.capacity, 4)
        XCTAssertFalse(w.isHysteretic)
    }

    func testZeroOrNegativeLimitKeepsNothing() {
        var w = HistoryWindow(limit: 0)
        w.append(pair(0))
        XCTAssertEqual(w.pairs, [])
        var n = HistoryWindow(limit: -2, capacity: 5)
        n.append(pair(1))
        XCTAssertEqual(n.pairs, [])
        XCTAssertEqual(n.limit, 0)
    }

    func testCharacterBudgetTrimsEarly() {
        // 1 件 = 原文 50 + 訳文 2〜3 文字。上限 200 文字なら 4 件目で超える
        var w = HistoryWindow(limit: 2, capacity: 10, maxCharacters: 200)
        for i in 0..<3 { w.append(pair(i, length: 50)) }
        XCTAssertEqual(w.pairs.count, 3)
        w.append(pair(3, length: 50))
        XCTAssertEqual(sources(w), ["s2", "s3"])
        XCTAssertEqual(w.characters, w.pairs.reduce(0) { $0 + $1.source.utf16.count + $1.translation.utf16.count })
    }

    func testOversizedPairsDegradeToSliding() {
        // limit 件だけで上限を超える場合は、毎回 limit 件に縮める（従来の引き窓と同じ）
        var w = HistoryWindow(limit: 2, capacity: 10, maxCharacters: 50)
        for i in 0..<5 { w.append(pair(i, length: 100)) }
        XCTAssertEqual(sources(w), ["s3", "s4"])
    }

    func testTrimAndRemoveAll() {
        var w = HistoryWindow(limit: 3, capacity: 9, maxCharacters: nil)
        for i in 0..<5 { w.append(pair(i)) }
        w.trim(to: 2)
        XCTAssertEqual(sources(w), ["s3", "s4"])
        w.trim(to: 5)
        XCTAssertEqual(w.pairs.count, 2)
        w.removeAll()
        XCTAssertEqual(w.pairs, [])
        XCTAssertEqual(w.characters, 0)
    }
}

final class PromptBudgetTrimToTests: XCTestCase {
    private static func count(_ s: String) -> Int { s.unicodeScalars.count + 1 }

    private func request(pairs: Int) -> TranslationRequest {
        TranslationRequest(
            text: "The quick brown fox jumps over the lazy dog.",
            targetLang: "ja",
            history: (0..<pairs).map {
                HistoryPair(source: "Source sentence number \($0) with some padding text.",
                            translation: "訳文その\($0)。いくらかの埋め草を含む。")
            })
    }

    private func tokens(_ r: TranslationRequest, keeping k: Int) throws -> Int {
        var r = r
        r.history = Array(r.history.suffix(k))
        return Self.count(try PFML3.buildPrompt(r))
    }

    func testTrimsToPolicyLimitInOneStep() async throws {
        // 9 件は収まらないが 8 件なら収まるコンテキストでも、trimTo: 3 なら一度に 3 件まで縮める
        let r = request(pairs: 9)
        let reserve = PromptBudget.outputReserve(textTokens: Self.count(r.text), maxTokens: 512)
        let ctx = try tokens(r, keeping: 8) + reserve + 1
        let eroded = try await PromptBudget.fitHistory(r, contextLength: ctx, maxTokens: 512) { Self.count($0) }
        XCTAssertEqual(eroded.history.count, 8)
        let trimmed = try await PromptBudget.fitHistory(r, contextLength: ctx, maxTokens: 512, trimTo: 3) { Self.count($0) }
        XCTAssertEqual(trimmed.history, Array(r.history.suffix(3)))
    }

    func testTrimToFallsBackBelowLimitWhenNeeded() async throws {
        let r = request(pairs: 9)
        let reserve = PromptBudget.outputReserve(textTokens: Self.count(r.text), maxTokens: 512)
        let ctx = try tokens(r, keeping: 1) + reserve + 1
        let out = try await PromptBudget.fitHistory(r, contextLength: ctx, maxTokens: 512, trimTo: 3) { Self.count($0) }
        XCTAssertEqual(out.history, Array(r.history.suffix(1)))
    }

    func testTrimToIgnoredWhenEverythingFits() async throws {
        let r = request(pairs: 9)
        let out = try await PromptBudget.fitHistory(r, contextLength: 100_000, maxTokens: 512, trimTo: 3) { Self.count($0) }
        XCTAssertEqual(out, r)
    }
}
