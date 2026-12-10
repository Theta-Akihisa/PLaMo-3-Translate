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
    /// LlamaEngine の KV キャッシュ再利用
    var reuse = true
    /// history の方式: "sliding"（基準: 直前 limit 件）/ "window"（HistoryWindow: 追記のみで伸ばして一度に縮める）
    var history = "sliding"
    var capacity: Int?
    var maxCharacters: Int? = HistoryWindow.defaultMaxCharacters
    var coldRepeats = 3
    var editRepeats = 5
    var editShortMaxTokens = 8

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
            case "--reuse": o.reuse = value() == "on"
            case "--cold-repeats": o.coldRepeats = Int(value())!
            case "--history": o.history = value()
            case "--capacity": o.capacity = Int(value())!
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
    var documents: [CorpusDocument]
    var midEdit: MidEdit
    var cold: Single
    var edit: Edit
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

struct PassResult: Codable {
    var pass: Int
    var warmup: Bool
    /// 起動直後のエンジン（毎回作り直す）に送った 1 段落（`coldRepeats` 回）
    var colds: [RequestResult]
    var documents: [DocumentResult]
    var midEdit: RequestResult?
    /// 約 300 トークンの段落とその最後の文を編集した版を交互に送る（`editRepeats` 回。
    /// 1 回目は全文を生成し、2 回目以降は TTFT を測るために生成を `editShortMaxTokens` で打ち切る）
    var editOriginals: [RequestResult]
    var editEditeds: [RequestResult]
    var engineLoadSeconds: Double
}

struct BenchResult: Codable {
    var label: String
    var config: [String: String]
    var passes: [PassResult]
    /// 1 パス目（計測用の最初のパス）で送ったプロンプト（G1 の再生用）
    var prompts: [String]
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
func sampleAnon() {
    if let v = procStatusKiB("RssAnon") { peakAnonKiB = max(peakAnonKiB, v) }
}

/// `Translator.translate` と同じ手順で 1 リクエストを処理する
/// （history を PromptBudget で調整 → PFML3 でプロンプト化 → completeEvents → cleanOutput）。
final class Runner {
    let engine: LlamaEngine
    let options: Options
    var recordPrompts = false
    var prompts: [String] = []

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
        if recordPrompts { prompts.append(prompt) }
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
        sampleAnon()
        let after = await engine.stats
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
/// `Array(history.suffix(limit))` と同じ列を返す）、window は Translator と同じ `HistoryWindow`。
func makeHistory(_ options: Options, limit: Int) -> HistoryWindow {
    switch options.history {
    case "sliding": return .sliding(limit: limit)
    case "window": return HistoryWindow(limit: limit, capacity: options.capacity, maxCharacters: options.maxCharacters)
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
func translateDocument(_ text: String, id: String, settings: TranslationSettings, runner: Runner,
                       cache: inout [String: String]) async throws -> DocumentResult {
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
        let r = try await runner.run(req, kind: "paragraph", index: index, historyTrimTarget: history.limit)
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
    precondition(!options.reuse, "baseline engine has no KV reuse; pass --reuse off")
    return try LlamaEngine(modelURL: URL(fileURLWithPath: options.model), contextLength: options.contextLength,
                           threads: options.threads)
    #else
    return try LlamaEngine(modelURL: URL(fileURLWithPath: options.model), contextLength: options.contextLength,
                           threads: options.threads, reusePromptCache: options.reuse)
    #endif
}

func log(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

// MARK: - Passes

func runPass(_ pass: Int, warmup: Bool, corpus: Corpus, texts: [String: String], options: Options,
             recordPrompts: Bool) async throws -> (PassResult, [String]) {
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
        for i in stride(from: 1, to: options.coldRepeats, by: 1) {
            let e = try makeEngine(options)
            result.colds.append(try await Runner(engine: e, options: options).run(request, kind: "cold", index: i))
            await e.shutdown()
        }
    }
    for doc in corpus.documents where options.only.isEmpty || options.only.contains(doc.id) {
        let s = settings(for: doc, options: options)
        var cache: [String: String] = [:]
        let text = texts[doc.id]!
        let r = try await translateDocument(text, id: doc.id, settings: s, runner: runner, cache: &cache)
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
    }
    await engine.shutdown()
    return (result, runner.prompts)
}

/// G1: 記録したプロンプト列をそのままの順序で送り、出力を記録する。
func replay(_ path: String, options: Options) async throws -> PassResult {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let source = try JSONDecoder().decode(BenchResult.self, from: data)
    let engine = try makeEngine(options)
    let runner = Runner(engine: engine, options: options)
    var rs: [RequestResult] = []
    for (i, p) in source.prompts.enumerated() {
        rs.append(try await runner.run(prompt: p, kind: "replay", index: i, historyPairs: -1))
    }
    await engine.shutdown()
    let total = rs.reduce(0.0) { $0 + $1.seconds }
    return PassResult(pass: 0, warmup: false, colds: [], documents: [DocumentResult(
        id: "replay", seconds: total,
        promptTokens: rs.reduce(0) { $0 + $1.promptTokens },
        promptTokensDecoded: rs.reduce(0) { $0 + $1.promptTokensDecoded },
        reusedTokens: rs.reduce(0) { $0 + $1.reusedTokens },
        generatedTokens: rs.reduce(0) { $0 + $1.generatedTokens },
        paragraphs: rs)], editOriginals: [], editEditeds: [], engineLoadSeconds: 0)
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
            "reuse": options.reuse ? "on" : "off",
            "history": options.history, "capacity": options.capacity.map(String.init) ?? "default",
            "maxCharacters": options.maxCharacters.map(String.init) ?? "none",
            "coldRepeats": "\(options.coldRepeats)", "editRepeats": "\(options.editRepeats)",
        ]
        var passes: [PassResult] = []
        var prompts: [String] = []
        if !options.replay.isEmpty {
            config["replay"] = options.replay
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
                let (r, ps) = try await runPass(p, warmup: warm, corpus: corpus, texts: texts, options: options,
                                                recordPrompts: p == options.warmup)
                passes.append(r)
                if !ps.isEmpty { prompts = ps }
            }
        }
        let result = BenchResult(label: options.label, config: config, passes: passes, prompts: prompts,
                                 peakRSSKiB: peakRSSKiB(), peakRssAnonKiB: peakAnonKiB > 0 ? peakAnonKiB : nil)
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
