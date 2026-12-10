// LlamaEngine の KV キャッシュ再利用の結合テスト（実モデルを使う）。
// 環境変数 PLAMO_MODEL に GGUF のパスを指定したときだけ実行し、無ければスキップする。
#if canImport(llama)
import Foundation
import XCTest
import PlamoTranslateCore
import PlamoTranslateKit

final class EngineKVTests: XCTestCase {
    private static var shared: LlamaEngine?

    private func engine() throws -> LlamaEngine {
        guard let path = ProcessInfo.processInfo.environment["PLAMO_MODEL"], !path.isEmpty else {
            throw XCTSkip("PLAMO_MODEL is not set")
        }
        if let e = Self.shared { return e }
        let e = try LlamaEngine(modelURL: URL(fileURLWithPath: path), contextLength: 2048, threads: 3)
        Self.shared = e
        return e
    }

    override func setUp() async throws {
        if let e = Self.shared {
            // 前のテストの KV を持ち越さない
            await e.setPromptCacheReuse(false)
            await e.setPromptCacheReuse(true)
            await e.resetStats()
        }
    }

    private struct Run {
        var text: String
        var reason: FinishReason?
        var stats: EngineStats
    }

    /// 1 リクエストを実行し、出力とそのリクエスト分のカウンタを返す。
    private func complete(_ e: LlamaEngine, _ prompt: String, maxTokens: Int = 40) async throws -> Run {
        let before = await e.stats
        var text = ""
        var reason: FinishReason?
        for try await ev in e.completeEvents(prompt: prompt, maxTokens: maxTokens, stop: PFML3.stopStrings) {
            switch ev {
            case .text(let s): text += s
            case .finished(let r): reason = r
            }
        }
        let after = await e.stats
        var d = EngineStats()
        d.requests = after.requests - before.requests
        d.promptTokens = after.promptTokens - before.promptTokens
        d.promptTokensDecoded = after.promptTokensDecoded - before.promptTokensDecoded
        d.reusedTokens = after.reusedTokens - before.reusedTokens
        d.generatedTokens = after.generatedTokens - before.generatedTokens
        return Run(text: text, reason: reason, stats: d)
    }

    /// KV を使わずに（全体を decode して）得た出力。
    private func fresh(_ e: LlamaEngine, _ prompt: String, maxTokens: Int = 40) async throws -> Run {
        await e.setPromptCacheReuse(false)
        let r = try await complete(e, prompt, maxTokens: maxTokens)
        await e.setPromptCacheReuse(true)
        return r
    }

    private func prompt(_ text: String, history: [HistoryPair] = [], target: String = "ja") throws -> String {
        try PFML3.buildPrompt(TranslationRequest(text: text, targetLang: target, sourceLang: target == "ja" ? "en" : "ja",
                                                 history: history))
    }

    private let p1 = "The museum will close early on Friday because of a staff training session."
    private let p2 = "Visitors who bought tickets for that afternoon can use them on any day next week."
    private let p3 = "The café on the ground floor stays open until six o'clock as usual."

    // 1. 同じプロンプトの再送は最後の 1 トークンだけを decode し、出力は変わらない
    func testIdenticalPromptDecodesOnlyLastToken() async throws {
        let e = try engine()
        let p = try prompt(p1)
        let a = try await complete(e, p)
        let b = try await complete(e, p)
        XCTAssertEqual(a.stats.promptTokensDecoded, a.stats.promptTokens)
        XCTAssertEqual(b.stats.reusedTokens, b.stats.promptTokens - 1)
        XCTAssertEqual(b.stats.promptTokensDecoded, 1)
        XCTAssertEqual(a.text, b.text)
        XCTAssertFalse(a.text.isEmpty)
    }

    // 2. 末尾の文だけを編集したプロンプトは、一致する先頭を再利用し、出力は全体を decode した場合と同じ
    func testEditedSuffixReusesPrefix() async throws {
        let e = try engine()
        let original = try prompt(p1 + " " + p2)
        let edited = try prompt(p1 + " Tickets for that afternoon remain valid for one month.")
        _ = try await complete(e, original)
        let b = try await complete(e, edited)
        let ref = try await fresh(e, edited)
        let prefix = try await e.tokenCount(of: "<|plamo:tag|>dataset<|plamo:msg|>translation<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>" + p1)
        XCTAssertGreaterThanOrEqual(b.stats.reusedTokens, prefix - 2)
        XCTAssertEqual(b.stats.reusedTokens + b.stats.promptTokensDecoded, b.stats.promptTokens)
        XCTAssertEqual(b.text, ref.text)
    }

    // 3. 前回の生成トークン（訳文）も KV に残り、それを history に含む次の段落で再利用される
    func testGeneratedTokensAreReusedAsHistory() async throws {
        let e = try engine()
        let first = try prompt(p1)
        let a = try await complete(e, first, maxTokens: 200)
        XCTAssertEqual(a.reason, .stop)
        let out = PFML3.cleanOutput(a.text)
        let second = try prompt(p2, history: [HistoryPair(source: p1, translation: out)])
        let b = try await complete(e, second)
        // 前回のプロンプト全体（＋訳文の大部分）が再利用される
        XCTAssertGreaterThanOrEqual(b.stats.reusedTokens, a.stats.promptTokens)
        let ref = try await fresh(e, second)
        XCTAssertEqual(b.text, ref.text)
    }

    // 4. 履歴を追記していく一連の段落で、再利用あり／なしの出力が一致し、decode するトークンが減る
    func testAppendOnlyHistorySequenceMatchesNoReuse() async throws {
        let e = try engine()
        let texts = [p1, p2, p3]
        func runSequence(reuse: Bool) async throws -> ([String], Int) {
            await e.setPromptCacheReuse(false)
            await e.setPromptCacheReuse(reuse)
            var history: [HistoryPair] = []
            var outs: [String] = []
            var decoded = 0
            for t in texts {
                let r = try await complete(e, try prompt(t, history: history), maxTokens: 120)
                let o = PFML3.cleanOutput(r.text)
                outs.append(o)
                decoded += r.stats.promptTokensDecoded
                history.append(HistoryPair(source: t, translation: o))
            }
            return (outs, decoded)
        }
        let (withReuse, decodedReuse) = try await runSequence(reuse: true)
        let (without, decodedFull) = try await runSequence(reuse: false)
        await e.setPromptCacheReuse(true)
        XCTAssertEqual(withReuse, without)
        XCTAssertLessThan(decodedReuse, decodedFull / 2)
    }

    // 5. 生成途中で購読をやめても（キャンセル）、次のリクエストは正しい KV から続けられる
    func testCancelledGenerationLeavesUsableCache() async throws {
        let e = try engine()
        let p = try prompt(p1 + " " + p2 + " " + p3)
        let stream = e.completeEvents(prompt: p, maxTokens: 200, stop: PFML3.stopStrings)
        for try await ev in stream {
            if case .text = ev { break }   // 最初の差分で中断
        }
        // 中断したタスクが actor を離れるのを待つ（次の run は actor で直列化される）
        let b = try await complete(e, p)
        let ref = try await fresh(e, p)
        XCTAssertGreaterThan(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.text, ref.text)
    }

    // 6. 再利用を切ると毎回プロンプト全体を decode する
    func testReuseDisabledDecodesWholePrompt() async throws {
        let e = try engine()
        await e.setPromptCacheReuse(false)
        let p = try prompt(p2)
        let a = try await complete(e, p, maxTokens: 8)
        let b = try await complete(e, p, maxTokens: 8)
        await e.setPromptCacheReuse(true)
        XCTAssertEqual(a.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.promptTokensDecoded, b.stats.promptTokens)
        XCTAssertEqual(a.text, b.text)
    }

    // 7. トークン予算で打ち切られた（最後のトークンを decode していない）後も、次のリクエストは正しい
    func testTruncatedGenerationThenContinue() async throws {
        let e = try engine()
        let p = try prompt(p3)
        let a = try await complete(e, p, maxTokens: 3)
        XCTAssertEqual(a.reason, .length)
        XCTAssertEqual(a.stats.generatedTokens, 3)
        let b = try await complete(e, p)
        let ref = try await fresh(e, p)
        XCTAssertEqual(b.stats.promptTokensDecoded, 1)
        XCTAssertEqual(b.text, ref.text)
    }

    // 8. 先頭（BOS とヘッダ）しか一致しない別の言語方向のプロンプトでも、出力は全体を decode した場合と同じ
    func testUnrelatedPromptMatchesFreshDecode() async throws {
        let e = try engine()
        _ = try await complete(e, try prompt(p1))
        let other = try prompt("来週の月曜日は祝日のため、図書館は休館します。", target: "en")
        let b = try await complete(e, other)
        let ref = try await fresh(e, other)
        XCTAssertLessThan(b.stats.reusedTokens, 20)
        XCTAssertEqual(b.text, ref.text)
    }
}
#endif
