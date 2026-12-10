// plamo-bench: 翻訳エンジンの速度を実モデルで計測し、生データを JSON で書き出す。
// 指標（E1〜E4・ガード）の定義は docs/benchmarks/README.md。集計・比較は scripts/compare.py。
//
// 文書翻訳のループは `Translator.translateDocument` と同じ Core 型（DocumentAssembler / PromptBudget /
// PFML3 / TextSegmenter）で薄く再実装し、推論は本物の `LlamaEngine` を使う
// （Translator は ObservableObject なので Linux ではビルドされない）。
#if canImport(llama)
import Foundation
import PlamoTranslateCore
import PlamoTranslateKit
import llama
#if canImport(Glibc)
import Glibc
#endif

// MARK: - Options

struct Options {
    var model = ProcessInfo.processInfo.environment["PLAMO_MODEL"] ?? ""
    var corpus = "corpus"
    var out = ""
    var label = ""
    var runs = 3
    var warmup = 1
    var threads = 3
    var contextLength = 8192
    var maxTokens = 2048
    var historyLimit = 3
    var only: Set<String> = []
    var extras = true
    var replay = ""
    /// LlamaEngine の KV キャッシュ再利用: off / prefix（on）/ aligned / segments / segments-noreuse
    var reuse = "off"
    /// n_ubatch（nil ならエンジンの既定）
    var microBatch: Int?
    /// `segments` で最後の区間を分ける大きさ（nil ならエンジンの既定）
    var segmentBlock: Int?
    /// `segments` のブロックの区切り方（nil ならエンジンの既定）: structure / tail / alternate
    var segmentLayout: String?
    /// history の方式: "sliding"（基準: 直前 limit 件）/ "document"（Translator の既定 `HistoryWindow.document`）/
    /// "window"（`HistoryWindow(keep:capacity:maxCharacters:)` を --keep / --capacity / --max-chars で指定）
    var history = "sliding"
    var capacity: Int?
    var keep: Int?
    var maxCharacters: Int?
    var coldRepeats = 3
    var editRepeats = 5
    var midEditRepeats = 3
    var editShortMaxTokens = 8
    /// 繰り返し編集（R1）の系列数（各系列: 原文を全文生成 → 最後の文の書き換えを順に送る）
    var reeditSeries = 3
    /// 文書途中の段落の繰り返し編集（R2、コーパスの `repeatedMidEdits`）を測るか。`--no-extras` とは独立
    /// （`--no-extras --only …` で R2 の文書だけを速く測れる）
    var midReedits = true
    /// `--replay` で、記録したプロンプトのうちこの種類のものだけを送る（各連続部分の直前のプロンプトも状態づくりに送る）
    var replayKinds: Set<String> = []

    static func parse(_ args: [String]) -> Options {
        var o = Options()
        var i = 0
        func value() -> String {
            i += 1
            guard i < args.count else { fatalError("missing value for \(args[i - 1])") }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--model": o.model = value()
            case "--corpus": o.corpus = value()
            case "--out": o.out = value()
            case "--label": o.label = value()
            case "--runs": o.runs = Int(value())!
            case "--warmup": o.warmup = Int(value())!
            case "--threads": o.threads = Int(value())!
            case "--ctx": o.contextLength = Int(value())!
            case "--max-tokens": o.maxTokens = Int(value())!
            case "--history-limit": o.historyLimit = Int(value())!
            case "--only": o.only.insert(value())
            case "--no-extras": o.extras = false
            case "--replay": o.replay = value()
            case "--reuse": let v = value(); o.reuse = v == "on" ? "prefix" : v
            case "--ubatch": o.microBatch = Int(value())!
            case "--segment-block": o.segmentBlock = Int(value())!
            case "--segment-layout": o.segmentLayout = value()
            case "--reedit-series": o.reeditSeries = Int(value())!
            case "--no-mid-reedits": o.midReedits = false
            case "--replay-kind": o.replayKinds.insert(value())
            case "--cold-repeats": o.coldRepeats = Int(value())!
            case "--history": o.history = value()
            case "--capacity": o.capacity = Int(value())!
            case "--keep": o.keep = Int(value())!
            case "--max-chars": let v = Int(value())!; o.maxCharacters = v > 0 ? v : nil
            case "--edit-repeats": o.editRepeats = Int(value())!
            default: fatalError("unknown option \(args[i])")
            }
            i += 1
        }
        return o
    }
}

// MARK: - Corpus

struct CorpusDocument: Codable {
    var id: String
    var source: String
    var reference: String?
    var sourceLang: String?
    var targetLang: String
    var context: String?
    var glossary: [GlossaryEntry]?
}

struct Corpus: Codable {
    struct MidEdit: Codable { var document: String; var find: String; var replace: String }
    struct Single: Codable { var sourceLang: String?; var targetLang: String; var text: String }
    struct Edit: Codable { var sourceLang: String?; var targetLang: String; var original: String; var edited: String }
    /// 同じ段落（`edit.original`）の最後の文 `find` を `rewrites` の順に書き換えて再送する（ライブ翻訳の打鍵中の使い方）
    struct RepeatedEdit: Codable { var find: String; var rewrites: [String] }
    /// 文書 `document` の途中の段落の最後の文 `find`（文書中で 1 回だけ現れる）を `rewrites` の順に書き換え、
    /// そのたびに文書全体を再送する（他の段落は段落キャッシュに当たり、編集した段落だけを history つきで翻訳する）
    struct RepeatedMidEdit: Codable { var document: String; var find: String; var rewrites: [String] }
    var documents: [CorpusDocument]
    var midEdit: MidEdit
    var cold: Single
    var edit: Edit
    var repeatedEdit: RepeatedEdit?
    var repeatedMidEdits: [RepeatedMidEdit]?
}

// MARK: - Results

struct RequestResult: Codable {
    var kind: String
    var index: Int
    /// リクエスト開始（history の調整前）から最初のイベントまで
    var ttft: Double
    var seconds: Double
    var promptTokens: Int
    var promptTokensDecoded: Int
    var reusedTokens: Int
    var generatedTokens: Int
    /// 最初のイベント以降の生成速度（tokens/s、生成 2 トークン未満なら nil）
    var genTokensPerSecond: Double?
    var genSeconds: Double
    var historyPairs: Int
    var truncated: Bool
    var output: String
}

struct DocumentResult: Codable {
    var id: String
    var seconds: Double
    var promptTokens: Int
    var promptTokensDecoded: Int
    var reusedTokens: Int
    var generatedTokens: Int
    var paragraphs: [RequestResult]
}

/// R2 の 1 系列: 文書を翻訳した直後から、同じ段落の編集を KV を戻さずに続けて送った結果（`edits[0]` が 1 回目の編集）
struct MidReeditSeries: Codable {
    var document: String
    /// 編集した段落の位置（0 から）
    var paragraph: Int
    var edits: [RequestResult]
}

struct PassResult: Codable {
    var pass: Int
    var warmup: Bool
    /// 起動直後のエンジン（毎回作り直す）に送った 1 段落（`coldRepeats` 回）
    var colds: [RequestResult]
    var documents: [DocumentResult]
    var midEdit: RequestResult?
    /// 2 回目以降の文書途中の編集（文書の最後の段落を送り直して KV を文書翻訳直後の状態に戻してから、
    /// 同じ編集段落のプロンプトを生成 `editShortMaxTokens` で送る。TTFT を測るため）
    var midEditRepeats: [RequestResult]?
    /// 約 300 トークンの段落とその最後の文を編集した版を交互に送る（`editRepeats` 回。
    /// 1 回目は全文を生成し、2 回目以降は TTFT を測るために生成を `editShortMaxTokens` で打ち切る）
    var editOriginals: [RequestResult]
    var editEditeds: [RequestResult]
    /// 繰り返し編集（R1）の系列。各系列の先頭は原文（全文生成）、続いて書き換えた版（生成 `editShortMaxTokens`）。
    /// 系列の間には無関係なプロンプト（初回の段落）を挟む
    var repeatedEdits: [[RequestResult]]?
    /// 文書途中の段落の繰り返し編集（R2）。各文書の翻訳（と文書途中の編集）の直後に、その文書の系列を送る。
    /// 編集のあいだで KV を戻さない（`midEditRepeats` と違い、2 回目以降は直前の編集の KV が残った状態から送る）
    var midDocumentReedits: [MidReeditSeries]?
    /// `segments` で区間ごとのトークン化が全体と一致せず、1 ブロックに戻したリクエスト数（0 であるべき）
    var layoutFallbacks: Int?
    var engineLoadSeconds: Double
}

struct BenchResult: Codable {
    var label: String
    var config: [String: String]
    var passes: [PassResult]
    /// 1 パス目（計測用の最初のパス）で送ったプロンプト（G1 の再生用）
    var prompts: [String]
    /// `prompts` の各リクエストの種類（`RequestResult.kind`。`--replay-kind` で選ぶのに使う）
    var promptKinds: [String]?
    var peakRSSKiB: Int?
    var peakRssAnonKiB: Int?
}

// MARK: - Helpers

let clock = ContinuousClock()

func seconds(_ d: Duration) -> Double {
    let c = d.components
    return Double(c.seconds) + Double(c.attoseconds) / 1e18
}

/// /proc/self/status の項目（KiB）。Linux 以外は nil。
func procStatusKiB(_ key: String) -> Int? {
    guard let s = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return nil }
    for line in s.split(separator: "\n") where line.hasPrefix(key + ":") {
        return Int(line.split(separator: " ").dropFirst().first ?? "")
    }
    return nil
}

/// VmHWM（最大常駐メモリ）。mmap したモデルのページ（ファイル由来）を含むので、ページキャッシュの状態で揺れる。
func peakRSSKiB() -> Int? { procStatusKiB("VmHWM") }

/// 匿名メモリ（KV キャッシュ・計算バッファなど。モデルの mmap を含まない）の最大値。リクエストごとに測る。
var peakAnonKiB = 0
let traceMemory = ProcessInfo.processInfo.environment["PLAMO_BENCH_TRACE_MEMORY"] != nil
func sampleAnon(_ label: @autoclosure () -> String = "") {
    guard let v = procStatusKiB("RssAnon") else { return }
    if traceMemory && v > peakAnonKiB + 1024 { log("RssAnon \(v / 1024) MiB after \(label())") }
    peakAnonKiB = max(peakAnonKiB, v)
}

/// エンジンを閉じたあと、解放済みのヒープを OS に返す。返さないと、閉じたエンジンの分が次のエンジンの
/// 最大メモリに上乗せされる（アプリはエンジンを 1 つだけ持つので、計測もエンジン 1 つ分にそろえる）。
func shutdownAndRelease(_ engine: LlamaEngine) async {
    await engine.shutdown()
    #if canImport(Glibc)
    // malloc_trim は Glibc モジュールに出ていないので dlsym で引く
    typealias MallocTrim = @convention(c) (Int) -> Int32
    if let sym = dlsym(nil, "malloc_trim") { _ = unsafeBitCast(sym, to: MallocTrim.self)(0) }
    #endif
}

/// `Translator.translate` と同じ手順で 1 リクエストを処理する
/// （history を PromptBudget で調整 → PFML3 でプロンプト化 → completeEvents → cleanOutput）。
final class Runner {
    let engine: LlamaEngine
    let options: Options
    var recordPrompts = false
    /// 直前に送ったプロンプト
    var lastPrompt = ""
    var prompts: [String] = []
    var promptKinds: [String] = []

    init(engine: LlamaEngine, options: Options) {
        self.engine = engine
        self.options = options
    }

    func run(_ request: TranslationRequest, kind: String, index: Int, maxTokens: Int? = nil,
             historyTrimTarget: Int? = nil) async throws -> RequestResult {
        let start = clock.now
        var req = request
        if !req.history.isEmpty {
            let engine = self.engine
            req = try await PromptBudget.fitHistory(req, contextLength: engine.contextLength,
                                                    maxTokens: options.maxTokens, trimTo: historyTrimTarget) {
                try await engine.tokenCount(of: $0)
            }
        }
        let prompt = try PFML3.buildPrompt(req)
        return try await run(prompt: prompt, kind: kind, index: index, historyPairs: req.history.count, start: start,
                             maxTokens: maxTokens)
    }

    func run(prompt: String, kind: String, index: Int, historyPairs: Int, start: ContinuousClock.Instant? = nil,
             maxTokens: Int? = nil) async throws -> RequestResult {
        let start = start ?? clock.now
        if recordPrompts { prompts.append(prompt); promptKinds.append(kind) }
        lastPrompt = prompt
        let before = await engine.stats
        var first: ContinuousClock.Instant?
        var raw = ""
        var reason: FinishReason?
        for try await event in engine.completeEvents(prompt: prompt, maxTokens: maxTokens ?? options.maxTokens, stop: PFML3.stopStrings) {
            if first == nil { first = clock.now }
            switch event {
            case .text(let s): raw += s
            case .finished(let r): reason = r
            }
        }
        let end = clock.now
        let after = await engine.stats
        sampleAnon("\(kind)#\(index) prompt=\(after.promptTokens - before.promptTokens) decoded=\(after.promptTokensDecoded - before.promptTokensDecoded) gen=\(after.generatedTokens - before.generatedTokens)")
        let generated = after.generatedTokens - before.generatedTokens
        let firstAt = first ?? end
        let genSeconds = seconds(end - firstAt)
        return RequestResult(
            kind: kind, index: index,
            ttft: seconds(firstAt - start),
            seconds: seconds(end - start),
            promptTokens: after.promptTokens - before.promptTokens,
            promptTokensDecoded: after.promptTokensDecoded - before.promptTokensDecoded,
            reusedTokens: after.reusedTokens - before.reusedTokens,
            generatedTokens: generated,
            genTokensPerSecond: generated >= 2 && genSeconds > 0 ? Double(generated - 1) / genSeconds : nil,
            genSeconds: genSeconds,
            historyPairs: historyPairs,
            truncated: reason == .length,
            output: PFML3.cleanOutput(raw))
    }
}

/// 文書翻訳の history の窓。sliding は基準（直前 `limit` 件。`HistoryWindow.sliding` は従来の
/// `Array(history.suffix(limit))` と同じ列を返す）。iteration 2 の窓は `--history window`
/// （既定: keep = limit, capacity = 3 × limit。計測時は --max-chars 6000 を指定）。
func makeHistory(_ options: Options, limit: Int) -> HistoryWindow {
    switch options.history {
    case "sliding": return .sliding(limit: limit)
    case "document": return .document(limit: limit)
    case "window": return HistoryWindow(keep: options.keep ?? limit, capacity: options.capacity ?? limit * 3,
                                        maxCharacters: options.maxCharacters)
    default: fatalError("unknown --history \(options.history)")
    }
}

func settings(for doc: CorpusDocument, options: Options) -> TranslationSettings {
    TranslationSettings(targetLang: doc.targetLang, sourceLang: doc.sourceLang, form: nil,
                        context: doc.context ?? "", glossary: doc.glossary ?? [],
                        useHistory: true, historyLimit: options.historyLimit,
                        contextLength: options.contextLength, maxTokens: options.maxTokens)
}

/// `Translator.translateDocument` のループ（段落キャッシュ付き）。`cache` はキーを原文だけにした簡易版
/// （同じ文書・同じ設定の中でしか使わないので、アプリのキーと同じ判定になる）。
/// `kind` / `maxTokens` は段落キャッシュに当たらなかった段落のリクエストに付ける種類と生成の上限（nil なら `--max-tokens`）。
func translateDocument(_ text: String, id: String, settings: TranslationSettings, runner: Runner,
                       cache: inout [String: String], kind: String = "paragraph",
                       maxTokens: Int? = nil) async throws -> DocumentResult {
    var doc = DocumentAssembler(source: text)
    var history = makeHistory(runner.options, limit: settings.historyLimit)
    var results: [RequestResult] = []
    let start = clock.now
    var index = 0
    while let src = doc.beginNextParagraph() {
        let hist = settings.useHistory ? history.pairs : []
        let req = settings.makeRequest(text: src, history: hist)
        if let hit = cache[src] {
            doc.complete(output: hit)
            history.append(HistoryPair(source: src, translation: hit))
            index += 1
            continue
        }
        let r = try await runner.run(req, kind: kind, index: index, maxTokens: maxTokens, historyTrimTarget: history.keep)
        doc.complete(output: r.output)
        if !r.truncated && !r.output.isEmpty {
            history.append(HistoryPair(source: src, translation: r.output))
            cache[src] = r.output
        }
        results.append(r)
        index += 1
    }
    return DocumentResult(
        id: id, seconds: seconds(clock.now - start),
        promptTokens: results.reduce(0) { $0 + $1.promptTokens },
        promptTokensDecoded: results.reduce(0) { $0 + $1.promptTokensDecoded },
        reusedTokens: results.reduce(0) { $0 + $1.reusedTokens },
        generatedTokens: results.reduce(0) { $0 + $1.generatedTokens },
        paragraphs: results)
}

func makeEngine(_ options: Options) throws -> LlamaEngine {
    #if BENCH_BASELINE_ENGINE
    // 基準値の計測用（KV 再利用の API が無い版の LlamaEngine でビルドする: -Xswiftc -DBENCH_BASELINE_ENGINE）
    precondition(options.reuse == "off" && options.microBatch == nil && options.segmentBlock == nil
                 && options.segmentLayout == nil,
                 "baseline engine has no KV reuse; pass --reuse off")
    return try LlamaEngine(modelURL: URL(fileURLWithPath: options.model), contextLength: options.contextLength,
                           threads: options.threads)
    #else
    guard let mode = PromptCacheReuse(rawValue: options.reuse) else { fatalError("unknown --reuse \(options.reuse)") }
    let layout = options.segmentLayout.map { v -> SegmentLayout in
        guard let l = SegmentLayout(rawValue: v) else { fatalError("unknown --segment-layout \(v)") }
        return l
    } ?? LlamaEngine.defaultSegmentLayout
    return try LlamaEngine(modelURL: URL(fileURLWithPath: options.model), contextLength: options.contextLength,
                           threads: options.threads, promptCache: mode, microBatch: options.microBatch ?? LlamaEngine.defaultMicroBatch,
                           segmentBlock: options.segmentBlock ?? LlamaEngine.defaultSegmentBlock, segmentLayout: layout)
    #endif
}

func log(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

// MARK: - Passes

func runPass(_ pass: Int, warmup: Bool, corpus: Corpus, texts: [String: String], options: Options,
             recordPrompts: Bool) async throws -> (PassResult, [String], [String]) {
    let loadStart = clock.now
    let engine = try makeEngine(options)
    let loadSeconds = seconds(clock.now - loadStart)
    let runner = Runner(engine: engine, options: options)
    runner.recordPrompts = recordPrompts
    var result = PassResult(pass: pass, warmup: warmup, colds: [], documents: [],
                            editOriginals: [], editEditeds: [], engineLoadSeconds: loadSeconds)

    if options.extras {
        // 初回（コールド）の 1 段落: 起動直後のエンジンに history なしで送る（エンジンを作り直して繰り返す）
        let c = corpus.cold
        let request = TranslationRequest(text: c.text, targetLang: c.targetLang, sourceLang: c.sourceLang)
        result.colds.append(try await runner.run(request, kind: "cold", index: 0))
        // 2 回目以降はこのパスのエンジンを閉じたあとに測る（エンジンを 2 つ同時に持たない）
    }
    for doc in corpus.documents where options.only.isEmpty || options.only.contains(doc.id) {
        let s = settings(for: doc, options: options)
        var cache: [String: String] = [:]
        let text = texts[doc.id]!
        let r = try await translateDocument(text, id: doc.id, settings: s, runner: runner, cache: &cache)
        let lastParagraphPrompt = runner.lastPrompt
        result.documents.append(r)
        log("pass \(pass) \(doc.id): \(String(format: "%.1f", r.seconds))s decoded=\(r.promptTokensDecoded) reused=\(r.reusedTokens) gen=\(r.generatedTokens)")
        if options.extras, doc.id == corpus.midEdit.document {
            // 文書途中の段落を編集して文書全体を再送（他の段落は段落キャッシュに当たる）
            let m = corpus.midEdit
            precondition(text.contains(m.find), "midEdit.find not found")
            let edited = text.replacingOccurrences(of: m.find, with: m.replace)
            let e = try await translateDocument(edited, id: doc.id + "+edit", settings: s, runner: runner, cache: &cache)
            precondition(e.paragraphs.count == 1, "mid edit should miss the cache exactly once")
            result.midEdit = e.paragraphs[0]
            let editedPrompt = runner.lastPrompt
            var reps: [RequestResult] = []
            for i in stride(from: 1, to: options.midEditRepeats, by: 1) {
                _ = try await runner.run(prompt: lastParagraphPrompt, kind: "restore", index: i, historyPairs: -1,
                                         maxTokens: options.editShortMaxTokens)
                reps.append(try await runner.run(prompt: editedPrompt, kind: "midEdit", index: i,
                                                 historyPairs: e.paragraphs[0].historyPairs,
                                                 maxTokens: options.editShortMaxTokens))
            }
            result.midEditRepeats = reps
        }
        if options.midReedits {
            // R2: 文書途中の段落の最後の文を順に書き換え、そのたびに文書全体を再送する（KV は戻さない）。
            // 生成は TTFT を測るため `editShortMaxTokens` で打ち切る（打ち切った訳は段落キャッシュに入らないので、毎回その段落だけを翻訳する）
            for me in corpus.repeatedMidEdits ?? [] where me.document == doc.id {
                precondition(text.components(separatedBy: me.find).count == 2, "repeatedMidEdits.find must occur once in \(doc.id)")
                var edits: [RequestResult] = []
                for (i, rewrite) in me.rewrites.enumerated() {
                    let edited = text.replacingOccurrences(of: me.find, with: rewrite)
                    let e = try await translateDocument(edited, id: doc.id + "+r2", settings: s, runner: runner, cache: &cache,
                                                        kind: "midReedit", maxTokens: options.editShortMaxTokens)
                    precondition(e.paragraphs.count == 1, "mid-document re-edit should miss the cache exactly once")
                    precondition(i == 0 || e.paragraphs[0].index == edits[0].index)
                    edits.append(e.paragraphs[0])
                }
                let first = edits[0]
                log("pass \(pass) \(doc.id) R2 #\(first.index) (history \(first.historyPairs)): ttft "
                    + edits.map { String(format: "%.3f", $0.ttft) }.joined(separator: " ")
                    + " decoded " + edits.map { "\($0.promptTokensDecoded)" }.joined(separator: " "))
                result.midDocumentReedits = (result.midDocumentReedits ?? []) + [
                    MidReeditSeries(document: doc.id, paragraph: first.index, edits: edits)]
            }
        }
    }
    if options.extras {
        // 約 300 トークンの段落 → 最後の文だけ編集して再送
        let e = corpus.edit
        for i in 0..<options.editRepeats {
            let n = i == 0 ? nil : options.editShortMaxTokens
            result.editOriginals.append(try await runner.run(
                TranslationRequest(text: e.original, targetLang: e.targetLang, sourceLang: e.sourceLang),
                kind: "editOriginal", index: i, maxTokens: n))
            result.editEditeds.append(try await runner.run(
                TranslationRequest(text: e.edited, targetLang: e.targetLang, sourceLang: e.sourceLang),
                kind: "editEdited", index: i, maxTokens: n))
        }
        if let re = corpus.repeatedEdit, options.reeditSeries > 0 {
            // 繰り返し編集（R1）: 原文を全文生成 → 最後の文を順に書き換えて再送（2 回目以降の編集の TTFT が R1）
            precondition(e.original.contains(re.find), "repeatedEdit.find not found")
            let texts = [e.original] + re.rewrites.map { e.original.replacingOccurrences(of: re.find, with: $0) }
            let c = corpus.cold
            var series: [[RequestResult]] = []
            for k in 0..<options.reeditSeries {
                // 無関係なプロンプトを挟み、系列ごとに同じ状態から始める
                _ = try await runner.run(TranslationRequest(text: c.text, targetLang: c.targetLang, sourceLang: c.sourceLang),
                                         kind: "reeditSpacer", index: k, maxTokens: options.editShortMaxTokens)
                var rs: [RequestResult] = []
                for (i, t) in texts.enumerated() {
                    rs.append(try await runner.run(TranslationRequest(text: t, targetLang: e.targetLang, sourceLang: e.sourceLang),
                                                   kind: i == 0 ? "reeditOriginal" : "reedit", index: i,
                                                   maxTokens: i == 0 ? nil : options.editShortMaxTokens))
                }
                series.append(rs)
            }
            result.repeatedEdits = series
        }
    }
    #if !BENCH_BASELINE_ENGINE
    result.layoutFallbacks = await engine.stats.layoutFallbacks
    #endif
    await shutdownAndRelease(engine)
    if options.extras {
        let c = corpus.cold
        let request = TranslationRequest(text: c.text, targetLang: c.targetLang, sourceLang: c.sourceLang)
        for i in stride(from: 1, to: options.coldRepeats, by: 1) {
            let e = try makeEngine(options)
            result.colds.append(try await Runner(engine: e, options: options).run(request, kind: "cold", index: i))
            await shutdownAndRelease(e)
        }
    }
    return (result, runner.prompts, runner.promptKinds)
}

/// G1: 記録したプロンプト列をそのままの順序で送り、出力を記録する。
func replay(_ path: String, options: Options) async throws -> PassResult {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let source = try JSONDecoder().decode(BenchResult.self, from: data)
    var selected = Array(source.prompts.indices)
    if !options.replayKinds.isEmpty {
        // 選んだ種類のプロンプトと、その各連続部分の直前のプロンプト（KV の状態を記録時と同じ並びにするため）
        guard let kinds = source.promptKinds, kinds.count == source.prompts.count else {
            fatalError("--replay-kind needs promptKinds in \(path)")
        }
        selected = kinds.indices.filter { i in
            options.replayKinds.contains(kinds[i])
                || (i + 1 < kinds.count && options.replayKinds.contains(kinds[i + 1]) && !options.replayKinds.contains(kinds[i]))
        }
        guard !selected.isEmpty else { fatalError("no prompts of kinds \(options.replayKinds) in \(path)") }
    }
    let engine = try makeEngine(options)
    let runner = Runner(engine: engine, options: options)
    var rs: [RequestResult] = []
    for i in selected {
        rs.append(try await runner.run(prompt: source.prompts[i], kind: "replay", index: i, historyPairs: -1))
    }
    #if BENCH_BASELINE_ENGINE
    let fallbacks: Int? = nil
    #else
    let fallbacks: Int? = await engine.stats.layoutFallbacks
    #endif
    await shutdownAndRelease(engine)
    let total = rs.reduce(0.0) { $0 + $1.seconds }
    var result = PassResult(pass: 0, warmup: false, colds: [], documents: [DocumentResult(
        id: "replay", seconds: total,
        promptTokens: rs.reduce(0) { $0 + $1.promptTokens },
        promptTokensDecoded: rs.reduce(0) { $0 + $1.promptTokensDecoded },
        reusedTokens: rs.reduce(0) { $0 + $1.reusedTokens },
        generatedTokens: rs.reduce(0) { $0 + $1.generatedTokens },
        paragraphs: rs)], editOriginals: [], editEditeds: [], engineLoadSeconds: 0)
    result.layoutFallbacks = fallbacks
    return result
}

@main
struct Bench {
    static func main() async throws {
        let options = Options.parse(Array(CommandLine.arguments.dropFirst()))
        if ProcessInfo.processInfo.environment["PLAMO_BENCH_LLAMA_LOG"] == nil {
            llama_log_set({ _, _, _ in }, nil)   // llama.cpp のログを抑える
        }
        guard !options.model.isEmpty else { fatalError("--model or PLAMO_MODEL is required") }
        var config: [String: String] = [
            "model": URL(fileURLWithPath: options.model).lastPathComponent,
            "threads": "\(options.threads)", "contextLength": "\(options.contextLength)",
            "maxTokens": "\(options.maxTokens)", "historyLimit": "\(options.historyLimit)",
            "runs": "\(options.runs)", "warmup": "\(options.warmup)",
            "reuse": options.reuse, "ubatch": options.microBatch.map(String.init) ?? "default",
            "history": options.history, "capacity": options.capacity.map(String.init) ?? "default",
            "keep": options.keep.map(String.init) ?? "historyLimit",
            "maxCharacters": options.maxCharacters.map(String.init) ?? "none",
            "coldRepeats": "\(options.coldRepeats)", "editRepeats": "\(options.editRepeats)",
            "segmentBlock": options.segmentBlock.map(String.init) ?? "default",
            "segmentLayout": options.segmentLayout ?? "default",
            "reeditSeries": "\(options.reeditSeries)",
            "midReedits": "\(options.midReedits)",
            "only": options.only.sorted().joined(separator: ","),
            "extras": "\(options.extras)",
        ]
        var passes: [PassResult] = []
        var prompts: [String] = []
        var promptKinds: [String] = []
        if !options.replay.isEmpty {
            config["replay"] = options.replay
            config["replayKinds"] = options.replayKinds.sorted().joined(separator: ",")
            passes.append(try await replay(options.replay, options: options))
        } else {
            let dir = URL(fileURLWithPath: options.corpus)
            let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: dir.appendingPathComponent("corpus.json")))
            var texts: [String: String] = [:]
            for d in corpus.documents {
                texts[d.id] = try String(contentsOf: dir.appendingPathComponent(d.source), encoding: .utf8)
            }
            for p in 0..<(options.warmup + options.runs) {
                let warm = p < options.warmup
                let (r, ps, ks) = try await runPass(p, warmup: warm, corpus: corpus, texts: texts, options: options,
                                                    recordPrompts: p == options.warmup)
                passes.append(r)
                if !ps.isEmpty { prompts = ps; promptKinds = ks }
            }
        }
        let result = BenchResult(label: options.label, config: config, passes: passes, prompts: prompts,
                                 promptKinds: promptKinds.isEmpty ? nil : promptKinds, peakRSSKiB: peakRSSKiB(), peakRssAnonKiB: peakAnonKiB > 0 ? peakAnonKiB : nil)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = try enc.encode(result)
        if options.out.isEmpty {
            FileHandle.standardOutput.write(data)
        } else {
            try data.write(to: URL(fileURLWithPath: options.out))
            log("wrote \(options.out)")
        }
    }
}
#else
@main
struct Bench {
    static func main() {
        print("plamo-bench requires llama.cpp (build with -I <llama include dir>, see docs/benchmarks/engine.md)")
    }
}
#endif
