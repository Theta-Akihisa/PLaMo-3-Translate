// LlamaEngine の KV キャッシュ再利用の結合テスト（実モデルを使う）。
// 環境変数 PLAMO_MODEL に GGUF のパスを指定したときだけ実行し、無ければスキップする。
//
// `aligned` は全体 decode と同じ出力になることを確かめる（ブロックを小さくして短いプロンプトでも再利用させる）。
// `segments`（既定）は、同じ区切りで再利用せずに decode した `segmentsNoReuse` と同じ出力になることを確かめる。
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
    /// テスト用の `segmentBlock`（最後の区間を分ける大きさ）。短いプロンプトでも複数ブロックになるよう小さくする
    private static let segmentBlock = 16
    // 共有エンジンの `segments` は区間ごとに区切る `.structure`（既定と同じ。n_ubatch 512 の既定のエンジンは 11・12、
    // `.tail` は 11・18・19 で確かめる）

    /// 共有エンジンを解放してから終わる。Metal ではモデルを解放しないままプロセスが終了すると、llama.cpp の終了処理
    /// （`ggml_metal_device_free` の `GGML_ASSERT([rsets->data count] == 0)`）で abort する（signal 6）。
    override class func tearDown() {
        if let e = shared {
            shared = nil
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await e.shutdown()
                done.signal()
            }
            done.wait()
        }
        super.tearDown()
    }

    private func engine(_ mode: PromptCacheReuse) async throws -> LlamaEngine {
        guard let path = ProcessInfo.processInfo.environment["PLAMO_MODEL"], !path.isEmpty else {
            throw XCTSkip("PLAMO_MODEL is not set")
        }
        let e: LlamaEngine
        if let s = Self.shared {
            e = s
        } else {
            e = try LlamaEngine(modelURL: URL(fileURLWithPath: path), contextLength: 2048, threads: 3,
                                microBatch: Self.block, segmentBlock: Self.segmentBlock, segmentLayout: .structure)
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

    // MARK: - n_ubatch 512（既定）と長いプロンプト

    /// 既定の設定（`.segments`・`.structure`、n_ubatch 512、segmentBlock 128）のエンジン（`layout` を渡せば区切り方だけ変える）。
    /// 長いプロンプト用にコンテキストを広げる。テストごとに作って閉じる
    private func engine512(layout: SegmentLayout? = nil) async throws -> LlamaEngine {
        guard let path = ProcessInfo.processInfo.environment["PLAMO_MODEL"], !path.isEmpty else {
            throw XCTSkip("PLAMO_MODEL is not set")
        }
        if let layout {
            return try LlamaEngine(modelURL: URL(fileURLWithPath: path), contextLength: 4096, threads: 3, segmentLayout: layout)
        }
        return try LlamaEngine(modelURL: URL(fileURLWithPath: path), contextLength: 4096, threads: 3)
    }

    /// 長い段落（英語、1 段落 90〜100 トークン程度）。文脈・入力・history を組み合わせて 600〜1500 トークンのプロンプトを作る
    private static let longParagraphs = [
        "The city of Harrowgate began replacing its water mains in the spring, starting with the oldest district near the river. Engineers estimate that nearly a third of the pipes there were laid more than ninety years ago, and many of them are made of cast iron that has grown brittle with age. During the first month, crews dug up four streets, installed temporary pipes along the pavement, and connected each house to the temporary line before the old main was cut. Residents were warned that the water might look cloudy for a few hours after each connection, and that this was caused by air in the pipes rather than by any contamination.",
        "To keep traffic moving, the work is divided into sections of roughly two hundred meters. Each section is closed for no more than three weeks, and the contractor must restore the road surface before moving on to the next one. Buses have been rerouted around the closed sections, and the city has published a map that is updated every Friday afternoon. Shop owners on the affected streets were initially worried about losing customers, but the council agreed to keep at least one lane open for deliveries and to place signs showing that the shops remain open during the construction period.",
        "The new pipes are made of ductile iron with a cement lining, which engineers expect to last at least a century. They are also slightly larger in diameter than the old ones, allowing the network to handle the growing demand from new apartment buildings in the area. At every junction, the crews are installing valves that can isolate a short stretch of pipe, so that future repairs will affect only a few dozen households instead of an entire neighborhood. Sensors fitted to the valves report pressure and flow to a control room, where operators can spot a leak within minutes.",
        "Funding for the project comes from three sources. About half is covered by a national infrastructure grant, a quarter by a long-term loan that will be repaid through water bills over thirty years, and the remainder by the city's own reserves. The council has promised that the average household bill will rise by no more than four percent per year during the construction period. Critics argue that the city should have started the work a decade ago, when interest rates were lower, while supporters point out that the grant program did not exist at that time.",
        "One unexpected discovery slowed the work in the second month. While excavating beneath the old market square, a crew uncovered the stone foundations of a building that historians believe was a customs house from the seventeenth century. Under national law, construction had to stop until archaeologists could record the site. The excavation took eleven days, and the city decided to reroute the new main around the foundations rather than remove them. A small glass panel will be installed in the pavement so that visitors can see part of the old stonework after the square is restored.",
        "Residents can follow the progress of the project online or attend the monthly information evenings held at the public library. At each meeting, the project manager explains which streets will be closed next, answers questions about water interruptions, and collects complaints about noise or blocked driveways. Most complaints so far have concerned early-morning deliveries of materials, and the contractor has agreed not to begin work before seven o'clock on weekdays or before nine on Saturdays. No work is carried out on Sundays or public holidays, except in emergencies such as a burst main.",
        "Water quality is tested at twelve points across the district every day while the work is under way. Samples are analyzed for bacteria, chlorine levels, and metals such as lead and iron, and the results are published on the city's website within forty-eight hours. So far, every sample has met the national drinking water standards. Households that still have lead service pipes between the main and the house are being offered a free replacement, and around six hundred families have already accepted the offer. Those who decline are given a filter and advice on running the tap before drinking.",
        "The second phase of the project will begin next year and cover the hillside neighborhoods to the north. The pipes there are newer, but the steep streets make excavation more difficult and more expensive. Engineers are considering a technique in which a new plastic pipe is pulled through the old one, avoiding the need to open a trench along the entire length of the street. If the trial on two streets is successful, the method could reduce the cost of the second phase by as much as a fifth and shorten the time each street is closed from three weeks to five days.",
        "When the entire project is finished, the city expects to lose far less treated water to leaks. At present, nearly a quarter of the water that leaves the treatment plant never reaches a tap, which is well above the national average. Cutting these losses will allow the plant to postpone an expensive expansion that would otherwise be needed within ten years. The council also hopes that the experience gained in Harrowgate will be useful to neighboring towns, several of which face similar problems with aging pipes and have already asked to visit the construction sites.",
    ]

    /// 編集再送用の末尾の文（最後の文だけを入れ替える）
    private static let editedEndings = [
        "The council will review the results of the project at the end of each year.",
        "The council will publish a full report on the project when the first phase is complete.",
        "A review of the project's costs is planned for the autumn.",
        "The mayor described the project as the most important investment in the city for a generation.",
        "Opposition councillors have asked for an independent audit of the contracts.",
        "Further information is available from the city's customer service center.",
        "The next information evening will be held on the first Tuesday of next month.",
        "Several schools have arranged visits to the construction sites for their pupils.",
        "Local newspapers have followed the project closely since it began.",
        "The contractor expects to finish the first phase two months ahead of schedule.",
    ]

    private struct Case {
        var name: String
        var prompt: String
        var run: Run
        var seconds: Double
    }

    private static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) * 1e-15
    }

    private func timed(_ e: LlamaEngine, _ name: String, _ prompt: String, maxTokens: Int) async throws -> Case {
        let start = ContinuousClock.now
        let r = try await complete(e, prompt, maxTokens: maxTokens)
        return Case(name: name, prompt: prompt, run: r, seconds: Self.ms(ContinuousClock.now - start) / 1000)
    }

    // 11. 既定（`.segments`・`.structure`、n_ubatch 512、最後の区間を 128 トークンごと）と、区切りだけ `.tail` にしたエンジンで、
    //     600〜1500 トークンのプロンプトを実際に再利用し、同じプロンプト列を `.segmentsNoReuse`（同じ区切りで毎回全体を decode）で
    //     送った出力とバイト単位で一致する（G1 の長いプロンプト版）
    func testSegments512LongPromptsMatchNoReuse() async throws {
        XCTAssertEqual(LlamaEngine.defaultSegmentLayout, .structure)
        try await checkSegments512LongPrompts(layout: nil)
        try await checkSegments512LongPrompts(layout: .tail)
    }

    private func checkSegments512LongPrompts(layout: SegmentLayout?) async throws {
        let e = try await engine512(layout: layout)
        let ps = Self.longParagraphs
        let maxTokens = 80
        var cases: [Case] = []

        await e.setPromptCacheReuse(.segments)
        // A / B: 長い文脈（6 段落、512 トークン超）＋ history を 1〜2 件で回す文書翻訳（`HistoryWindow.document(limit: 2)`）。
        // 文脈が 1 区間なので、history を縮めた段落でも文脈の区間を再利用する
        for (label, contextRange, inputs) in [("A", 3..<9, Array(0..<9)), ("B", 0..<6, Array((0..<9).reversed()))] {
            let context = ps[contextRange].joined(separator: " ")
            var window = HistoryWindow.document(limit: 2)
            for i in inputs {
                let req = TranslationRequest(text: ps[i], targetLang: "ja", sourceLang: "en", context: context,
                                             history: window.pairs)
                let c = try await timed(e, "\(label)\(i)", try PFML3.buildPrompt(req), maxTokens: maxTokens)
                cases.append(c)
                window.append(HistoryPair(source: ps[i], translation: PFML3.cleanOutput(c.run.text)))
            }
        }
        // C: 7 段落の長い入力の最後の文だけを入れ替えて再送する（最後の区間の変わらない先頭を 128 トークン単位で再利用）
        let body = ps[0..<7].joined(separator: " ")
        for (k, ending) in Self.editedEndings.enumerated() {
            let p = try prompt(body + " " + ending)
            cases.append(try await timed(e, "C\(k)", p, maxTokens: maxTokens))
        }
        var ends: [String: [Int]] = [:]
        for c in cases { ends[c.name] = try await e.blockEnds(of: c.prompt) }

        await e.setPromptCacheReuse(.segmentsNoReuse)
        var identical = 0
        var secondsOff = 0.0
        var decodedOff = 0
        for c in cases {
            let ref = try await timed(e, c.name, c.prompt, maxTokens: maxTokens)
            secondsOff += ref.seconds
            decodedOff += ref.run.stats.promptTokensDecoded
            XCTAssertEqual(c.run.text, ref.run.text, "\(c.name): reuse changed the output")
            XCTAssertEqual(ref.run.stats.reusedTokens, 0)
            if c.run.text == ref.run.text { identical += 1 }
        }
        let fallbacks = await e.stats.layoutFallbacks
        await e.shutdown()

        let sizes = cases.map(\.run.stats.promptTokens).sorted()
        let reused = cases.reduce(0) { $0 + $1.run.stats.reusedTokens }
        let reusedCases = cases.filter { $0.run.stats.reusedTokens > 0 }.count
        let decoded = cases.reduce(0) { $0 + $1.run.stats.promptTokensDecoded }
        let secondsOn = cases.reduce(0) { $0 + $1.seconds }
        print("G1-512-segments (\(layout.map { "\($0)" } ?? "default")): identical \(identical)/\(cases.count), prompt tokens min \(sizes.first!) "
              + "median \(sizes[sizes.count / 2]) max \(sizes.last!), reused \(reused) tokens in \(reusedCases) cases, "
              + "decoded segments \(decoded) / no reuse \(decodedOff), "
              + String(format: "time segments %.1f s / no reuse %.1f s", secondsOn, secondsOff))
        for c in cases {
            print("  \(c.name): prompt \(c.run.stats.promptTokens) reused \(c.run.stats.reusedTokens) "
                  + "generated \(c.run.stats.generatedTokens) blocks \(ends[c.name] ?? [])")
        }
        XCTAssertEqual(fallbacks, 0)
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        XCTAssertEqual(identical, cases.count)
        XCTAssertGreaterThanOrEqual(sizes.first!, 600)
        XCTAssertLessThanOrEqual(sizes.last!, 1500)
        // 各系列（A・B・C）の最初の 1 件以外はすべて再利用している
        XCTAssertEqual(reusedCases, cases.count - 3)
        for c in cases {
            let blocks = ends[c.name] ?? []
            // 再利用はブロックの終わりでだけ、最後のブロックは毎回 decode する
            XCTAssertTrue(c.run.stats.reusedTokens == 0 || blocks.dropLast().contains(c.run.stats.reusedTokens), c.name)
            XCTAssertEqual(c.run.stats.reusedTokens + c.run.stats.promptTokensDecoded, c.run.stats.promptTokens)
        }
        // C（末尾の文の編集）は、最後の区間の 128 トークン単位の先頭を再利用する
        for c in cases where c.name.hasPrefix("C") && c.name != "C0" {
            XCTAssertGreaterThanOrEqual(c.run.stats.reusedTokens, c.run.stats.promptTokens - 128 - 40, c.name)
        }
    }

    // 12. 長いプロンプトの decode 中にキャンセルすると、decode の完了を待たずにエンジンが空き、
    //     KV は最後に decode を終えたブロックまで残る。同じプロンプトの再送はそのブロックを再利用し、
    //     出力は新しいエンジン（同じ区切りで全体を decode）と一致する
    func testCancelDuringLongPromptDecode() async throws {
        let e = try await engine512()
        let ps = Self.longParagraphs
        // 約 1800 トークン（n_batch 2048 の 1 回の llama_decode に収まる長さ）。history も文脈も無いので 1 区間で、
        // `segments` では 128 トークンごとのブロックに分かれる
        let long = try prompt((ps + ps).joined(separator: " "))
        let n = try await e.tokenCount(of: long)
        XCTAssertGreaterThan(n, 1500)
        XCTAssertLessThan(n, 2048)
        let blocks = try await e.blockEnds(of: long)
        XCTAssertEqual(blocks.count, (n - 1) / LlamaEngine.defaultSegmentBlock + 1)

        // プロンプト全体の decode にかかる時間（maxTokens 1: decode と 1 トークンのサンプリングだけ）
        await e.setPromptCacheReuse(.segmentsNoReuse)
        var start = ContinuousClock.now
        _ = try await complete(e, long, maxTokens: 1)
        let full = Self.ms(ContinuousClock.now - start)

        await e.setPromptCacheReuse(.segments)
        _ = try await complete(e, try prompt(ps[0]), maxTokens: 4)   // KV に何か入った状態から始める
        let before = await e.stats
        let consumer = Task {
            for try await _ in e.completeEvents(prompt: long, maxTokens: 64, stop: PFML3.stopStrings) {}
        }
        try await Task.sleep(for: .milliseconds(Int(full / 3)))
        start = ContinuousClock.now
        consumer.cancel()
        _ = await e.stats   // actor が空く（run が抜ける）まで待つ
        let latency = Self.ms(ContinuousClock.now - start)
        let after = await e.stats
        let decodedBeforeCancel = after.promptTokensDecoded - before.promptTokensDecoded
        print(String(format: "cancel: %d prompt tokens, full decode %.0f ms, engine free %.0f ms after cancel, "
                     + "%d tokens decoded before cancel", n, full, latency, decodedBeforeCancel))
        XCTAssertEqual(after.requests, before.requests + 1)
        XCTAssertLessThan(decodedBeforeCancel, n, "the aborted decode must not complete")
        XCTAssertEqual(after.generatedTokens, before.generatedTokens)
        XCTAssertLessThan(latency, max(full / 4, 100))

        // 同じプロンプトの再送: 中断前に decode を終えたブロック（の一部）を再利用する
        let resend = try await complete(e, long, maxTokens: 24)
        XCTAssertGreaterThan(resend.stats.reusedTokens, 0)
        XCTAssertTrue(blocks.contains(resend.stats.reusedTokens))
        XCTAssertLessThanOrEqual(resend.stats.reusedTokens, decodedBeforeCancel)
        // 次のリクエスト（先頭のブロックから違う）は再利用しない
        let next = try prompt(ps[2] + " " + ps[3])
        let b = try await complete(e, next)
        XCTAssertEqual(b.stats.reusedTokens, 0)
        await e.shutdown()
        let f = try await engine512()
        await f.setPromptCacheReuse(.segmentsNoReuse)
        let ref2 = try await complete(f, long, maxTokens: 24)
        let ref = try await complete(f, next)
        await f.shutdown()
        XCTAssertFalse(b.text.isEmpty)
        XCTAssertEqual(resend.text, ref2.text)
        XCTAssertEqual(b.text, ref.text)
    }

    // MARK: - segments（構造に沿ったブロック）

    /// ベンチのコーパス（apple/Bench/corpus）。文書の原文と参照訳を段落に分けたもの
    private struct CorpusDoc {
        var id: String
        var sourceLang: String?
        var targetLang: String
        var context: String?
        var glossary: [GlossaryEntry]
        var paragraphs: [String]
        var references: [String]
    }

    private static func corpusDocs() throws -> [CorpusDoc] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("corpus")
        struct D: Decodable {
            var id: String; var source: String; var reference: String?
            var sourceLang: String?; var targetLang: String; var context: String?; var glossary: [GlossaryEntry]?
        }
        struct C: Decodable { var documents: [D] }
        let c = try JSONDecoder().decode(C.self, from: Data(contentsOf: dir.appendingPathComponent("corpus.json")))
        func paragraphs(_ file: String) throws -> [String] {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            var out: [String] = [], cur: [String] = []
            for line in text.components(separatedBy: "\n") {
                if line.trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{3000}\r")).isEmpty {
                    if !cur.isEmpty { out.append(cur.joined(separator: "\n")); cur = [] }
                } else {
                    cur.append(line)
                }
            }
            if !cur.isEmpty { out.append(cur.joined(separator: "\n")) }
            return out
        }
        return try c.documents.map { d in
            CorpusDoc(id: d.id, sourceLang: d.sourceLang, targetLang: d.targetLang, context: d.context,
                      glossary: d.glossary ?? [], paragraphs: try paragraphs(d.source),
                      references: try d.reference.map(paragraphs) ?? [])
        }
    }

    /// 文書翻訳と同じ形（`HistoryWindow.document(limit: 3)`、history の訳文は参照訳）のプロンプト列
    private static func corpusPrompts(_ d: CorpusDoc) throws -> [String] {
        var window = HistoryWindow.document(limit: 3)
        var out: [String] = []
        for (i, p) in d.paragraphs.enumerated() {
            out.append(try PFML3.buildPrompt(TranslationRequest(
                text: p, targetLang: d.targetLang, sourceLang: d.sourceLang, context: d.context,
                glossary: d.glossary, history: window.pairs)))
            window.append(HistoryPair(source: p, translation: i < d.references.count ? d.references[i] : p))
        }
        return out
    }

    // 13. 区間ごとにトークン化して連結した列が、プロンプト全体のトークン化と一致する（コーパスの全プロンプト）。
    //     一致しないと 1 ブロックに戻るので、区間の終わりがすべてブロックの区切りにあることを確かめる
    //     （`blockEnds(of:)` は `stats.layoutFallbacks` を数えない。数えるのは decode したリクエストだけ）
    func testSegmentTokenizationMatchesWholePrompt() async throws {
        let e = try await engine(.segments)
        let before = await e.stats
        var checked = 0
        for d in try Self.corpusDocs() {
            XCTAssertEqual(d.paragraphs.count, d.references.count, d.id)
            for p in try Self.corpusPrompts(d) {
                let ends = try await e.blockEnds(of: p)
                let n = try await e.tokenCount(of: p)
                let segments = PFML3.segments(ofPrompt: p)
                XCTAssertEqual(ends.last, n)
                XCTAssertGreaterThanOrEqual(ends.count, segments.count)
                // 最後以外の区間の終わりは、その区間までの文字列のトークン数（BOS を含む）と同じ
                var acc = ""
                for s in segments.dropLast() {
                    acc += s
                    let k = try await e.tokenCount(of: acc)
                    XCTAssertTrue(ends.contains(k), "\(d.id): segment end \(k) not in \(ends)")
                }
                checked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 60)
        // 区切りを調べただけでは数えない
        let after = await e.stats
        XCTAssertEqual(after, before)
    }

    // 14. 文脈・用語集つきの文書（history を 1〜3 件で回す）で、`.segments` は history を伸ばした段落で前の区間を再利用し、
    //     出力は `.segmentsNoReuse` と完全に一致する
    func testSegmentsContextGlossaryDocumentMatchesNoReuse() async throws {
        let e = try await engine(.segments)
        let ctx = "A notice from the city museum to its members."
        let glossary = [GlossaryEntry(source: "museum", target: "博物館"), GlossaryEntry(source: "café", target: "カフェ")]
        func runSequence(_ mode: PromptCacheReuse) async throws -> ([String], [EngineStats]) {
            await e.setPromptCacheReuse(mode)
            var window = HistoryWindow.document(limit: 3)
            var outs: [String] = []
            var stats: [EngineStats] = []
            for t in [p1, p2, p3, p1 + " " + p3, p2 + " " + p1, p3 + " " + p2] {
                let r = try await complete(e, try PFML3.buildPrompt(TranslationRequest(
                    text: t, targetLang: "ja", sourceLang: "en", context: ctx, glossary: glossary,
                    history: window.pairs)), maxTokens: 120)
                let o = PFML3.cleanOutput(r.text)
                outs.append(o)
                stats.append(r.stats)
                window.append(HistoryPair(source: t, translation: o))
            }
            return (outs, stats)
        }
        let (seg, segStats) = try await runSequence(.segments)
        let (ref, refStats) = try await runSequence(.segmentsNoReuse)
        XCTAssertEqual(seg, ref)
        let decoded = segStats.reduce(0) { $0 + $1.promptTokensDecoded }
        let decodedRef = refStats.reduce(0) { $0 + $1.promptTokensDecoded }
        XCTAssertLessThan(decoded, decodedRef)
        // 2 件目以降は少なくとも文脈の区間を再利用する
        for s in segStats.dropFirst() { XCTAssertGreaterThan(s.reusedTokens, 0) }
        XCTAssertEqual(refStats.reduce(0) { $0 + $1.reusedTokens }, 0)
    }

    // 15. 同じ段落の最後の文を何度も書き換えて再送すると、最後の区間の変わらない先頭のブロックを再利用し、
    //     出力は `.segmentsNoReuse` と一致する
    func testSegmentsRepeatedEditMatchesNoReuse() async throws {
        let e = try await engine(.segments)
        let body = p1 + " " + p2 + " "
        let endings = [p3, "The café closes at five on Friday.", "The café closes at five on Friday and Saturday.",
                       "On Friday the café closes at five.", "On Friday, the café on the ground floor closes at five."]
        var runs: [Run] = []
        for t in endings { runs.append(try await complete(e, try prompt(body + t))) }
        await e.setPromptCacheReuse(.segmentsNoReuse)
        for (i, t) in endings.enumerated() {
            let ref = try await complete(e, try prompt(body + t))
            XCTAssertEqual(runs[i].text, ref.text, "edit \(i)")
        }
        await e.setPromptCacheReuse(.segments)
        XCTAssertEqual(runs[0].stats.reusedTokens, 0)
        for r in runs.dropFirst() {
            XCTAssertGreaterThan(r.stats.reusedTokens, 0)
            XCTAssertLessThan(r.stats.promptTokensDecoded, r.stats.promptTokens)
        }
    }

    // 16. 同じプロンプトの再送は、最後のブロックだけを decode し直して同じ出力
    func testSegmentsIdenticalResendDecodesOnlyLastBlock() async throws {
        let e = try await engine(.segments)
        let p = try prompt(p3, history: [HistoryPair(source: p1, translation: "博物館は金曜日に早く閉まります。"),
                                         HistoryPair(source: p2, translation: "その日の午後のチケットは来週使えます。")])
        let ends = try await e.blockEnds(of: p)
        XCTAssertGreaterThanOrEqual(ends.count, 3)
        let a = try await complete(e, p)
        let b = try await complete(e, p)
        XCTAssertEqual(a.stats.reusedTokens, 0)
        XCTAssertEqual(b.stats.reusedTokens, ends[ends.count - 2])
        XCTAssertEqual(b.stats.promptTokensDecoded, ends[ends.count - 1] - ends[ends.count - 2])
        XCTAssertEqual(a.text, b.text)
    }

    // 17. 生成の途中でキャンセル・打ち切りした後も、次のリクエストはプロンプトのブロックを再利用して `.segmentsNoReuse` と同じ出力
    func testSegmentsAfterCancelledAndTruncatedGeneration() async throws {
        let e = try await engine(.segments)
        let p = try prompt(p1 + " " + p2 + " " + p3)
        for try await ev in e.completeEvents(prompt: p, maxTokens: 200, stop: PFML3.stopStrings) {
            if case .text = ev { break }   // 最初の差分で中断
        }
        let b = try await complete(e, p)
        let t = try await complete(e, p, maxTokens: 3)
        XCTAssertEqual(t.reason, .length)
        let c = try await complete(e, p)
        await e.setPromptCacheReuse(.segmentsNoReuse)
        let ref = try await complete(e, p)
        XCTAssertGreaterThan(b.stats.reusedTokens, 0)
        XCTAssertGreaterThan(c.stats.reusedTokens, 0)
        XCTAssertEqual(b.text, ref.text)
        XCTAssertEqual(c.text, ref.text)
    }

    // MARK: - SegmentLayout（区切りを減らす方式）

    /// 区切り方を指定したエンジン（n_ubatch 32、最後の区間は 16 トークンごと）。テストごとに作って閉じる
    private func engine(layout: SegmentLayout) async throws -> LlamaEngine {
        guard let path = ProcessInfo.processInfo.environment["PLAMO_MODEL"], !path.isEmpty else {
            throw XCTSkip("PLAMO_MODEL is not set")
        }
        return try LlamaEngine(modelURL: URL(fileURLWithPath: path), contextLength: 2048, threads: 3,
                               promptCache: .segments, microBatch: Self.block, segmentBlock: Self.segmentBlock,
                               segmentLayout: layout)
    }

    // 18. 区切りの位置: `structure` は区間ごと、`tail` は文脈と最後の区間の中だけ、`alternate` はさらに history の 2 件目の後ろ。
    //     最後の区間は 2 × segmentBlock 以上のときだけ分ける
    func testSegmentLayoutBlockEnds() async throws {
        let pairs = [HistoryPair(source: p1, translation: "博物館は金曜日に早く閉まります。"),
                     HistoryPair(source: p2, translation: "その日の午後のチケットは来週使えます。"),
                     HistoryPair(source: p3, translation: "一階のカフェはいつもどおり六時まで開いています。")]
        let short = "The café is open."
        let long = p1 + " " + p2 + " " + p3
        for layout in SegmentLayout.allCases {
            let e = try await engine(layout: layout)
            for context in [nil, "A notice from the city museum."] as [String?] {
                for h in 0...3 {
                    for text in [short, long] {
                        let p = try PFML3.buildPrompt(TranslationRequest(text: text, targetLang: "ja", sourceLang: "en",
                                                                         context: context, history: Array(pairs.prefix(h))))
                        let ends = try await e.blockEnds(of: p)
                        let segments = PFML3.segments(ofPrompt: p)
                        var segEnds: [Int] = []
                        var acc = ""
                        for s in segments { acc += s; segEnds.append(try await e.tokenCount(of: acc)) }
                        let n = segEnds.last!
                        let lastStart = segEnds.count >= 2 ? segEnds[segEnds.count - 2] : 0
                        let inLast = ends.filter { $0 > lastStart && $0 < n }
                        let before = ends.filter { $0 <= lastStart }
                        let what = "\(layout) context=\(context != nil) h=\(h) text=\(text == short ? "short" : "long") \(ends)"
                        XCTAssertEqual(ends, ends.sorted(), what)
                        XCTAssertEqual(ends.last, n, what)
                        // 最後の区間の中は、2 × 16 以上なら先頭から 16 ごと、未満なら区切らない
                        if n - lastStart >= 2 * Self.segmentBlock {
                            XCTAssertEqual(inLast, Array(stride(from: lastStart + Self.segmentBlock, to: n, by: Self.segmentBlock)), what)
                        } else {
                            XCTAssertEqual(inLast, [], what)
                        }
                        let ctxEnd = context != nil ? [segEnds[0]] : []
                        let pairEnds = Array(segEnds.dropLast().dropFirst(context != nil ? 1 : 0))
                        switch layout {
                        case .structure:
                            XCTAssertEqual(before, Array(segEnds.dropLast()), what)
                        case .tail:
                            XCTAssertEqual(before, ctxEnd, what)
                        case .alternate:
                            XCTAssertEqual(before, ctxEnd + pairEnds.enumerated().filter { $0.offset % 2 == 1 }.map(\.element), what)
                        }
                    }
                }
            }
            // 区間の終わりの位置の比較（上）が、1 ブロックへの fallback も検出する（`blockEnds(of:)` は stats を数えない）
            await e.shutdown()
        }
    }

    // 19. `tail` / `alternate` でも、文書翻訳（文脈つき・なし、history 1〜3 件）・末尾の編集の繰り返し・同じプロンプトの再送で
    //     `.segmentsNoReuse` と出力が完全に一致し、再利用が起きる
    func testSegmentLayoutsMatchNoReuse() async throws {
        for layout in [SegmentLayout.tail, .alternate] {
            let e = try await engine(layout: layout)
            var prompts: [String] = []
            for context in [nil, "A notice from the city museum to its members."] as [String?] {
                var window = HistoryWindow.document(limit: 3)
                for (k, t) in [p1, p2, p3, p1 + " " + p3, p2 + " " + p1].enumerated() {
                    prompts.append(try PFML3.buildPrompt(TranslationRequest(text: t, targetLang: "ja", sourceLang: "en",
                                                                            context: context, history: window.pairs)))
                    window.append(HistoryPair(source: t, translation: "訳文 \(k)。"))
                }
            }
            let body = p1 + " " + p2 + " "
            for ending in [p3, "The café closes at five on Friday.", "On Friday, the café closes at five."] {
                prompts.append(try prompt(body + ending))
            }
            prompts.append(prompts.last!)   // 同じプロンプトの再送
            var outs: [Run] = []
            for p in prompts { outs.append(try await complete(e, p, maxTokens: 24)) }
            await e.setPromptCacheReuse(.segmentsNoReuse)
            for (i, p) in prompts.enumerated() {
                let ref = try await complete(e, p, maxTokens: 24)
                XCTAssertEqual(outs[i].text, ref.text, "\(layout) #\(i)")
            }
            await e.shutdown()
            let reused = outs.map(\.stats.reusedTokens)
            // 文脈つきの文書の 2 件目以降、末尾の編集（2 件目以降）と再送は再利用する
            for i in 6..<10 { XCTAssertGreaterThan(reused[i], 0, "\(layout) #\(i)") }
            for i in 11..<14 { XCTAssertGreaterThan(reused[i], 0, "\(layout) #\(i)") }
            if layout == .alternate {
                XCTAssertGreaterThan(reused[3], 0, "history 3 件の段落は前の段落の history 2 件を再利用する")
            }
        }
    }
}
#endif
