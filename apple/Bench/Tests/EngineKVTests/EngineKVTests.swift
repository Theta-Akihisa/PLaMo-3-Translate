// LlamaEngine の KV キャッシュ再利用の結合テスト（実モデルを使う）。
// 環境変数 PLAMO_MODEL に GGUF のパスを指定したときだけ実行し、無ければスキップする。
//
// `aligned` は全体 decode と同じ出力になることを確かめる（ブロックを小さくして短いプロンプトでも再利用させる）。
// `prefix` は decode 量だけを確かめる（バッチの分け方が変わるので出力の完全一致は保証しない）。
#if canImport(llama)
import Foundation
import XCTest
import PlamoTranslateCore
import PlamoTranslateKit

final class EngineKVTests: XCTestCase {
    private static var shared: LlamaEngine?
    /// テスト用の n_ubatch（`aligned` のブロック）。短いプロンプトでも複数ブロックになるよう小さくする
    private static let block = 32

    private func engine(_ mode: PromptCacheReuse) async throws -> LlamaEngine {
        guard let path = ProcessInfo.processInfo.environment["PLAMO_MODEL"], !path.isEmpty else {
            throw XCTSkip("PLAMO_MODEL is not set")
        }
        let e: LlamaEngine
        if let s = Self.shared {
            e = s
        } else {
            e = try LlamaEngine(modelURL: URL(fileURLWithPath: path), contextLength: 2048, threads: 3,
                                microBatch: Self.block)
            Self.shared = e
        }
        await e.setPromptCacheReuse(mode)   // 前のテストの KV を持ち越さない
        await e.resetStats()
        return e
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

    /// KV を使わずに（全体を decode して）得た出力。終わったら `mode` に戻す（KV は空になる）。
    private func fresh(_ e: LlamaEngine, _ prompt: String, maxTokens: Int = 40,
                       restore mode: PromptCacheReuse = .aligned) async throws -> Run {
        await e.setPromptCacheReuse(.off)
        let r = try await complete(e, prompt, maxTokens: maxTokens)
        await e.setPromptCacheReuse(mode)
        return r
    }

    private func prompt(_ text: String, history: [HistoryPair] = [], target: String = "ja") throws -> String {
        try PFML3.buildPrompt(TranslationRequest(text: text, targetLang: target, sourceLang: target == "ja" ? "en" : "ja",
                                                 history: history))
    }

    private let p1 = "The museum will close early on Friday because of a staff training session."
    private let p2 = "Visitors who bought tickets for that afternoon can use them on any day next week."
    private let p3 = "The café on the ground floor stays open until six o'clock as usual."

    // MARK: - prefix

    // 1. 同じプロンプトの再送は最後の 1 トークンだけを decode する
    func testPrefixIdenticalPromptDecodesOnlyLastToken() async throws {
        let e = try await engine(.prefix)
        let p = try prompt(p1)
        let a = try await complete(e, p)
        let b = try await complete(e, p)
        XCTAssertEqual(a.stats.promptTokensDecoded, a.stats.promptTokens)
        XCTAssertEqual(a.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.reusedTokens, b.stats.promptTokens - 1)
        XCTAssertEqual(b.stats.promptTokensDecoded, 1)
        XCTAssertFalse(a.text.isEmpty)
    }

    // 2. 末尾の文だけを編集したプロンプトは、一致する先頭をすべて再利用する
    func testPrefixEditedSuffixReusesCommonPrefix() async throws {
        let e = try await engine(.prefix)
        _ = try await complete(e, try prompt(p1 + " " + p2))
        let b = try await complete(e, try prompt(p1 + " Tickets for that afternoon remain valid for one month."))
        let prefix = try await e.tokenCount(of: "<|plamo:tag|>dataset<|plamo:msg|>translation<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>" + p1)
        XCTAssertGreaterThanOrEqual(b.stats.reusedTokens, prefix - 2)
        XCTAssertEqual(b.stats.reusedTokens + b.stats.promptTokensDecoded, b.stats.promptTokens)
    }

    // 3. 前回の生成トークン（訳文）も KV に残り、それを history に含む次の段落で再利用される
    func testPrefixReusesGeneratedTokensAsHistory() async throws {
        let e = try await engine(.prefix)
        let a = try await complete(e, try prompt(p1), maxTokens: 200)
        XCTAssertEqual(a.reason, .stop)
        let second = try prompt(p2, history: [HistoryPair(source: p1, translation: PFML3.cleanOutput(a.text))])
        let b = try await complete(e, second)
        XCTAssertGreaterThanOrEqual(b.stats.reusedTokens, a.stats.promptTokens)
    }

    // MARK: - aligned

    // 4. 再利用するのは前回のプロンプトの完全なブロックだけ（生成トークンは使わない）
    func testAlignedReusesOnlyWholePromptBlocks() async throws {
        let e = try await engine(.aligned)
        let first = try prompt(p1 + " " + p2)
        let a = try await complete(e, first, maxTokens: 200)
        let second = try prompt(p3, history: [HistoryPair(source: p1 + " " + p2, translation: PFML3.cleanOutput(a.text))])
        let b = try await complete(e, second)
        XCTAssertGreaterThan(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.reusedTokens % Self.block, 0)
        XCTAssertLessThanOrEqual(b.stats.reusedTokens, a.stats.promptTokens / Self.block * Self.block)
        XCTAssertEqual(b.stats.reusedTokens + b.stats.promptTokensDecoded, b.stats.promptTokens)
        // 同じプロンプトの再送も、ブロック境界から decode し直す
        let c = try await complete(e, second)
        XCTAssertEqual(c.stats.reusedTokens, (b.stats.promptTokens - 1) / Self.block * Self.block)
        XCTAssertEqual(c.text, b.text)
    }

    // 5. 履歴を追記していく一連の段落で、全体 decode と出力が完全に一致し、decode するトークンが減る
    func testAlignedHistorySequenceMatchesFullDecode() async throws {
        let e = try await engine(.aligned)
        func runSequence(_ mode: PromptCacheReuse) async throws -> ([String], Int) {
            await e.setPromptCacheReuse(mode)
            var history: [HistoryPair] = []
            var outs: [String] = []
            var decoded = 0
            for t in [p1, p2, p3, p1 + " " + p3] {
                let r = try await complete(e, try prompt(t, history: history), maxTokens: 120)
                let o = PFML3.cleanOutput(r.text)
                outs.append(o)
                decoded += r.stats.promptTokensDecoded
                history.append(HistoryPair(source: t, translation: o))
            }
            return (outs, decoded)
        }
        let (aligned, decodedAligned) = try await runSequence(.aligned)
        let (full, decodedFull) = try await runSequence(.off)
        XCTAssertEqual(aligned, full)
        XCTAssertLessThan(decodedAligned, decodedFull)
    }

    // 6. 末尾の文だけを編集して再送しても、全体 decode と同じ出力
    func testAlignedEditedSuffixMatchesFullDecode() async throws {
        let e = try await engine(.aligned)
        _ = try await complete(e, try prompt(p1 + " " + p2 + " " + p3))
        let edited = try prompt(p1 + " " + p2 + " The café closes at five on Friday.")
        let b = try await complete(e, edited)
        let ref = try await fresh(e, edited)
        XCTAssertGreaterThan(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.text, ref.text)
    }

    // 7. 生成途中で購読をやめても（キャンセル）、次のリクエストは正しい KV から続けられる
    func testAlignedCancelledGenerationLeavesUsableCache() async throws {
        let e = try await engine(.aligned)
        let p = try prompt(p1 + " " + p2 + " " + p3)
        for try await ev in e.completeEvents(prompt: p, maxTokens: 200, stop: PFML3.stopStrings) {
            if case .text = ev { break }   // 最初の差分で中断
        }
        let b = try await complete(e, p)
        let ref = try await fresh(e, p)
        XCTAssertGreaterThan(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.text, ref.text)
    }

    // 8. トークン予算で打ち切られた（最後のトークンを decode していない）後も、次のリクエストは正しい
    func testAlignedTruncatedGenerationThenContinue() async throws {
        let e = try await engine(.aligned)
        let p = try prompt(p2 + " " + p3)
        let a = try await complete(e, p, maxTokens: 3)
        XCTAssertEqual(a.reason, .length)
        XCTAssertEqual(a.stats.generatedTokens, 3)
        let b = try await complete(e, p)
        let ref = try await fresh(e, p)
        XCTAssertGreaterThan(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.text, ref.text)
    }

    // 9. 先頭（BOS とヘッダ）しか一致しない別の言語方向のプロンプトでも、全体 decode と同じ出力
    func testAlignedUnrelatedPromptMatchesFullDecode() async throws {
        let e = try await engine(.aligned)
        _ = try await complete(e, try prompt(p1))
        let other = try prompt("来週の月曜日は祝日のため、図書館は休館します。", target: "en")
        let b = try await complete(e, other)
        let ref = try await fresh(e, other)
        XCTAssertLessThanOrEqual(b.stats.reusedTokens, Self.block)
        XCTAssertEqual(b.text, ref.text)
    }

    // MARK: - off

    // 10. 再利用を切ると毎回プロンプト全体を decode する
    func testOffDecodesWholePrompt() async throws {
        let e = try await engine(.off)
        let p = try prompt(p2)
        let a = try await complete(e, p, maxTokens: 8)
        let b = try await complete(e, p, maxTokens: 8)
        XCTAssertEqual(a.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.promptTokensDecoded, b.stats.promptTokens)
        XCTAssertEqual(a.text, b.text)
    }
}
#endif
