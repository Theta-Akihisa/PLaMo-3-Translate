#if canImport(llama)
import Foundation
#if canImport(Darwin)
import Darwin
#endif
import llama
import PlamoTranslateCore
#if canImport(os)
import os
#endif

public enum LlamaEngineError: LocalizedError {
    case modelLoadFailed(String)
    case contextInitFailed
    case tokenizeFailed
    case promptTooLong(promptTokens: Int, contextLength: Int)
    case decodeFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .modelLoadFailed(let p): return "モデルを読み込めませんでした: \(p)"
        case .contextInitFailed: return "推論コンテキストの作成に失敗しました（メモリ不足の可能性があります）。"
        case .tokenizeFailed: return "プロンプトのトークナイズに失敗しました。"
        case .promptTooLong(let n, let c): return "入力が長すぎます（\(n) トークン / コンテキスト \(c)）。"
        case .decodeFailed(let c): return "推論に失敗しました（コード \(c)）。"
        }
    }
}

/// 生成が終わった理由。
public enum FinishReason: String, Sendable {
    /// EOG トークンまたは停止文字列で終わった
    case stop
    /// トークン予算（`maxTokens`、またはコンテキストの残り）を使い切った（出力は途中で切れている）
    case length
}

/// `LlamaEngine.completeEvents` が流すイベント。
public enum CompletionEvent: Sendable {
    /// UTF-8 として完結したテキスト差分（停止文字列は含まない）
    case text(String)
    /// 生成の終了。正常終了時に必ず最後に 1 回だけ流れる
    case finished(FinishReason)
}

/// `LlamaEngine` の累積カウンタ（計測・テスト用。加算のみで、推論の挙動には影響しない）。
public struct EngineStats: Sendable, Equatable {
    /// `run` を開始したリクエスト数（プロンプトをトークナイズし、コンテキストに収まったもの。`promptTooLong` は数えない）
    public var requests = 0
    /// `requests` に数えたリクエストのプロンプトのトークン数の合計（BOS を含む）
    public var promptTokens = 0
    /// `llama_decode` に渡したプロンプトトークン数の合計
    public var promptTokensDecoded = 0
    /// 前回までの KV キャッシュから再利用したプロンプトトークン数の合計
    public var reusedTokens = 0
    /// サンプリングした（EOG 以外の）生成トークン数の合計
    public var generatedTokens = 0
    /// `segments` で、区間ごとのトークン化が全体のトークン化と一致せず、プロンプト全体を 1 ブロックとして扱ったリクエスト数
    /// （`run` で decode したリクエストだけを数える。`blockEnds(of:)` は数えない）
    public var layoutFallbacks = 0

    public init() {}
}

/// 前回までのリクエストの KV キャッシュをどう再利用するか。
///
/// `aligned` / `segments` / `segmentsNoReuse` は、プロンプトだけから決まる「ブロック」の区切りで decode する
/// （ブロックごとに、その先頭から `n_batch` 単位で `llama_decode` に渡す。llama.cpp はさらに先頭から `n_ubatch` 単位に分ける）。
/// 再利用するのは、前回までのリクエストでブロックとして decode を終えた、区切りもトークンも一致する先頭のブロックだけなので、
/// 各ブロックの計算は再利用の有無に関係なく同じになり、出力は同じ区切りで毎回全体を decode した場合と一致する。
/// 最後のブロックは logits のため毎回 decode し、生成したトークンは（1 トークンずつ計算したものなので）再利用しない。
public enum PromptCacheReuse: String, Sendable, CaseIterable {
    /// 再利用しない（毎回 KV を破棄してプロンプト全体を 1 ブロックとして decode する）
    case off
    /// 新しいプロンプトと先頭が一致する部分（最長共通接頭辞）をすべて再利用する。decode 量は最小だが、
    /// バッチの分け方（と生成時の 1 トークンずつの decode）が全体 decode と変わるため、浮動小数点の丸めが変わり、
    /// greedy でも出力が全体 decode と食い違うことがある
    case prefix
    /// 一致する部分のうち、全体 decode と同じ分け方（`n_ubatch` 単位の完全なブロック）で
    /// プロンプトとして計算済みのものだけを再利用する。続きもブロック境界から decode するので、
    /// 出力は全体 decode と同じになる（同じ端末・同じ設定なら）。ブロックは位置 0 からの `n_ubatch` 単位
    case aligned
    /// プロンプトの構造（`PFML3.segments(ofPrompt:)`: 「ヘッダ＋文脈」「history の 1 組」「用語集＋入力＋出力ヘッダ」）を
    /// ブロックにし、最後の区間はさらにその先頭から `segmentBlock` トークンごとに分ける。history を伸ばした段落では
    /// 前の段落の区間を、同じ段落の末尾の編集では最後の区間の変わらない先頭を、`n_ubatch` に関係なく再利用できる。
    /// 出力は `segmentsNoReuse`（同じ区切りで毎回全体を decode）と一致する
    case segments
    /// `segments` と同じ区切りで decode するが、再利用しない（比較・計測用）
    case segmentsNoReuse = "segments-noreuse"
}

/// `segments` で、どの区間の境目をブロックの区切りにするか。
///
/// ブロックが 1 つ増えるごとに `llama_decode` の ubatch が 1 つ増え、重みを 1 回余分に読む（CPU では 1 ブロックあたり
/// 約 40 ms。生成 1 トークン分）。再利用できないリクエスト（文書途中の編集など）はその分だけ遅くなるので、区切りを減らす選択肢を持つ。
public enum SegmentLayout: String, Sendable, CaseIterable {
    /// 区間ごと（「ヘッダ＋文脈」、history の各組、最後の区間）。history を伸ばした段落で前の段落の区間をすべて再利用できる
    case structure
    /// 「ヘッダ＋文脈」（文脈があるときだけ）と最後の区間の中の区切りだけ。history と最後の区間の先頭は 1 ブロックにまとめる。
    /// 同じ段落の末尾の編集と文脈は再利用できるが、文書翻訳で前の段落の history は再利用しない
    case tail
    /// `tail` に加えて、history の 2 件目（4 件目…）の後ろでも区切る。history が 3 件になった段落で、前の段落の
    /// 「ヘッダ＋history 2 件」を再利用できる。history があるプロンプトのブロックは `tail` より最大 1 つ多いだけ
    case alternate
}

/// 実行中の生成タスクの登録簿（nonisolated な `completeEvents` から使うのでロックで保護する）。
private final class GenerationRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var tasks: [UUID: Task<Void, Never>] = [:]

    /// 閉じていなければ `make` でタスクを作って登録する（閉じていれば nil）。
    /// タスク側の `remove` はこのロックを待つので、登録より先に削除されることはない。
    func start(_ make: (UUID) -> Task<Void, Never>) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return nil }
        let id = UUID()
        let task = make(id)
        tasks[id] = task
        return task
    }

    func remove(_ id: UUID) {
        lock.lock()
        tasks[id] = nil
        lock.unlock()
    }

    /// 以降の登録を拒否し、実行中のタスクを返す。
    func close() -> [Task<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        return Array(tasks.values)
    }
}

/// 1 リクエストのキャンセル状態（`completeEvents` のタスクのキャンセルで立つ）。
private final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// `llama_set_abort_callback` に渡す状態。実行中のリクエストのトークンを持ち、それがキャンセルされたら
/// `llama_decode` の計算を途中で止めさせる（長いプロンプトの decode を待たずにキャンセルを返すため）。
/// エンジンが（コンテキストより長く）強参照で保持し、コールバックには `Unmanaged` の非保持ポインタだけを渡す。
private final class DecodeAbortState: @unchecked Sendable {
    private let lock = NSLock()
    private var token: CancelToken?

    func begin(_ t: CancelToken) {
        lock.lock()
        token = t
        lock.unlock()
    }

    func end() {
        lock.lock()
        token = nil
        lock.unlock()
    }

    /// llama.cpp の計算スレッドから呼ばれる
    var shouldAbort: Bool {
        lock.lock()
        let t = token
        lock.unlock()
        return t?.isCancelled ?? false
    }
}

/// llama.cpp のモデル／コンテキストを 1 つ保持する。actor なのでリクエストは直列化される。
public actor LlamaEngine {
    // C ポインタは init で設定後、actor 内からのみ使う（shutdown または deinit で解放）。
    private let model: OpaquePointer
    private let ctx: OpaquePointer
    private let vocab: OpaquePointer
    private let sampler: UnsafeMutablePointer<llama_sampler>
    /// shutdown で C 側のリソースを解放済みか
    private var released = false
    private nonisolated let registry = GenerationRegistry()
    /// `llama_decode` の中断判定（`ctx` の abort コールバックが非保持ポインタで参照する。`ctx` より先に解放しない）
    private nonisolated let abortState = DecodeAbortState()
    public nonisolated let contextLength: Int
    /// 累積カウンタ（`stats` で読む）
    private var counters = EngineStats()
    /// 前回までのリクエストの KV の再利用方式
    private var promptCache: PromptCacheReuse
    /// `n_ubatch`（`aligned` のブロックの大きさ）
    private let microBatch: Int
    /// `segments` で最後の区間を分ける大きさ（トークン数。0 以下なら分けない）
    private let segmentBlock: Int
    /// `segments` のブロックの区切り方
    private let segmentLayout: SegmentLayout
    /// KV キャッシュ（シーケンス 0、位置 0 から連続）に入っているトークン。
    /// `llama_decode` が成功したものだけを入れる（EOG・停止文字列で終わったときの最後のトークンは
    /// サンプリングしただけで decode していないので含まない）。
    private var kvTokens: [llama_token] = []
    /// `kvTokens` のうち、プロンプトのブロックとして decode を終えたブロックの終わりの位置（昇順）。
    /// ブロックをすべて decode し終えたときだけ加える（生成トークンは含まない）。再利用はこの位置でだけ行う
    private var kvBlockEnds: [Int] = []
    /// 区間ごとのトークン化が全体と一致しなかったことを記録済みか（エンジンごとに 1 回だけ記録する）
    private var loggedLayoutFallback = false

    /// static let は遅延・スレッドセーフに 1 回だけ評価される。
    private static let backendInitialized: Void = { llama_backend_init() }()

    private static func ensureBackend() { _ = backendInitialized }

    /// `n_ubatch` の既定値（llama.cpp の既定と同じ 512）。`aligned` はこの単位でしか KV を再利用できないので、
    /// 小さくすると再利用は増えるが（128 で、末尾を編集した段落の再送の TTFT が約 1/4）、プロンプトの decode が遅くなり、
    /// 再利用の無いリクエスト（文書途中の編集など）が遅くなる。計測は docs/benchmarks/engine.md。
    public static let defaultMicroBatch = 512

    /// KV キャッシュの再利用方式の既定値。`segments` は n_ubatch に関係なく構造の区切りで再利用し、出力は
    /// 同じ区切りで再利用せずに decode した場合（`segmentsNoReuse`）と一致する（docs/benchmarks/engine.md「トラック 1b」）。
    public static let defaultPromptCache: PromptCacheReuse = .segments

    /// `segments` で最後の区間（用語集＋入力＋出力ヘッダ）を分ける大きさの既定値。小さいほど、段落の末尾を
    /// 編集して再送したときに再利用できる部分が増えるが、プロンプトの decode が細かい呼び出しに分かれる。
    public static let defaultSegmentBlock = 128

    /// `segments` のブロックの区切り方の既定値。`structure` は文書翻訳の decode 量を最も減らし、文書途中の段落を続けて編集したとき
    /// （2 回目以降）も history の区間を再利用する。その代わり CPU（3 スレッド）では、再利用できない 1 回目の文書途中の編集が
    /// 1 ブロックあたり約 40 ms 遅くなる（+10〜14%）。ユーザーの判断でこのガードを緩め（≤ 1.15 × final-c）、`structure` を既定にした
    /// （`tail` は選べる。docs/benchmarks/engine.md「トラック 1b」）。
    public static let defaultSegmentLayout: SegmentLayout = .structure

    /// `threads` を省略したときのスレッド数（1〜8 に丸める前）。Apple では性能コアの数（取れなければ論理コア数 − 1）、
    /// それ以外では論理コア数 − 1。
    static func defaultThreadCount() -> Int {
        #if canImport(Darwin)
        var n: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &n, &size, nil, 0) == 0, n > 0 {
            return Int(n)
        }
        #endif
        return ProcessInfo.processInfo.activeProcessorCount - 1
    }

    /// - Parameters:
    ///   - threads: 計算スレッド数（省略時は `defaultThreadCount()`）。
    ///   - promptCache: 直前のリクエストの KV キャッシュの再利用方式（`PromptCacheReuse`）。
    ///   - microBatch: `n_ubatch`（プロンプトを一度に計算するトークン数）。
    ///   - segmentBlock: `segments` で最後の区間を分ける大きさ（0 以下なら分けない）。
    ///   - segmentLayout: `segments` のブロックの区切り方（`SegmentLayout`）。
    public init(modelURL: URL, contextLength: Int = 8192, gpuLayers: Int32 = 99, threads: Int? = nil,
                promptCache: PromptCacheReuse = LlamaEngine.defaultPromptCache,
                microBatch: Int = LlamaEngine.defaultMicroBatch,
                segmentBlock: Int = LlamaEngine.defaultSegmentBlock,
                segmentLayout: SegmentLayout = LlamaEngine.defaultSegmentLayout) throws {
        Self.ensureBackend()

        var mp = llama_model_default_params()
        mp.n_gpu_layers = gpuLayers
        guard let m = llama_model_load_from_file(modelURL.path, mp) else {
            throw LlamaEngineError.modelLoadFailed(modelURL.lastPathComponent)
        }

        let nThreads = Int32(max(1, min(threads ?? Self.defaultThreadCount(), 8)))
        var cp = llama_context_default_params()
        cp.n_ctx = UInt32(contextLength)
        cp.n_batch = UInt32(max(512, min(contextLength, 2048)))
        cp.n_ubatch = min(cp.n_batch, UInt32(max(1, microBatch)))
        cp.n_threads = nThreads
        cp.n_threads_batch = nThreads
        cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        guard let c = llama_init_from_model(m, cp) else {
            llama_model_free(m)
            throw LlamaEngineError.contextInitFailed
        }

        let sp = llama_sampler_chain_default_params()
        let chain = llama_sampler_chain_init(sp)!
        llama_sampler_chain_add(chain, llama_sampler_init_greedy())

        self.model = m
        self.ctx = c
        self.vocab = llama_model_get_vocab(m)!
        self.sampler = chain
        self.contextLength = Int(llama_n_ctx(c))
        self.promptCache = promptCache
        self.microBatch = Int(llama_n_ubatch(c))
        self.segmentBlock = segmentBlock
        self.segmentLayout = segmentLayout
        // キャンセルされたリクエストの decode を途中で止める（llama_decode は 2 を返す）。
        // abortState はこのインスタンスが ctx の解放まで保持するので、非保持ポインタで足りる
        llama_set_abort_callback(c, { data in
            guard let data else { return false }
            return Unmanaged<DecodeAbortState>.fromOpaque(data).takeUnretainedValue().shouldAbort
        }, Unmanaged.passUnretained(abortState).toOpaque())
    }

    deinit {
        if !released {
            llama_sampler_free(sampler)
            llama_free(ctx)
            llama_model_free(model)
        }
    }

    // MARK: - Lifecycle

    /// 実行中・待機中の生成をすべて中止して停止を待ち、llama.cpp のモデル／コンテキストを解放する。
    /// 以降の生成・トークン数計算は `CancellationError` で失敗する。何度呼んでもよい。
    /// 戻った時点でモデルのメモリは解放済み（このインスタンスへの参照がどこかに残っていても）。
    public func shutdown() async {
        let tasks = registry.close()
        for t in tasks { t.cancel() }
        // 待っている間は actor が空くので、実行中・待機中の run はキャンセルを検知して抜けられる
        for t in tasks { await t.value }
        guard !released else { return }
        released = true
        kvTokens = []
        kvBlockEnds = []
        llama_sampler_free(sampler)
        llama_free(ctx)
        llama_model_free(model)
    }

    // MARK: - Tokenize / detokenize

    /// - Parameter addSpecial: 先頭に BOS を付けるか（プロンプトの 2 つ目以降の区間では付けない）。
    private func tokenize(_ text: String, addSpecial: Bool = true) throws -> [llama_token] {
        let utf8Count = text.utf8.count
        guard utf8Count < Int(Int32.max) - 16 else { throw LlamaEngineError.tokenizeFailed }
        var cap = utf8Count + 16
        var buf = [llama_token](repeating: 0, count: cap)
        var n = llama_tokenize(vocab, text, Int32(utf8Count), &buf, Int32(cap), addSpecial, true)
        if n < 0 && n != Int32.min {   // INT32_MIN はオーバーフロー
            cap = Int(-n)
            buf = [llama_token](repeating: 0, count: cap)
            n = llama_tokenize(vocab, text, Int32(utf8Count), &buf, Int32(cap), addSpecial, true)
        }
        guard n >= 0 else { throw LlamaEngineError.tokenizeFailed }
        return Array(buf.prefix(Int(n)))
    }

    /// special=true: 制御トークン（<|plamo:tag|> など）も文字列として出力させ、停止判定に使う。
    private func piece(_ token: llama_token) -> [UInt8] {
        var buf = [CChar](repeating: 0, count: 64)
        var n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, true)
        if n < 0 {
            buf = [CChar](repeating: 0, count: Int(-n))
            n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, true)
        }
        guard n > 0 else { return [] }
        return buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }
    }

    // MARK: - Public API

    /// 累積カウンタ（計測・テスト用）。
    public var stats: EngineStats { counters }

    /// 累積カウンタを 0 に戻す。
    public func resetStats() { counters = EngineStats() }

    /// KV キャッシュの再利用方式を切り替える（計測・テスト用）。保持中の KV は破棄する。
    public func setPromptCacheReuse(_ mode: PromptCacheReuse) {
        promptCache = mode
        if !released { clearKV() }
    }

    // MARK: - KV cache

    private func clearKV() {
        llama_memory_clear(llama_get_memory(ctx), true)
        kvTokens.removeAll(keepingCapacity: true)
        kvBlockEnds.removeAll(keepingCapacity: true)
    }

    /// KV を位置 `n` より前だけに戻す（`n` 以降を `llama_memory_seq_rm` で消す）。消せなければ全消去する。
    private func truncateKV(to n: Int) {
        guard n > 0 else { clearKV(); return }
        guard llama_memory_seq_rm(llama_get_memory(ctx), 0, llama_pos(n), -1) else { clearKV(); return }
        if n < kvTokens.count { kvTokens.removeSubrange(n...) }
        kvBlockEnds.removeAll { $0 > n }
    }

    /// プロンプトのトークン列と decode のブロックの区切り（各ブロックの終わりの位置、昇順。最後は `tokens.count`）。
    private struct PromptLayout {
        var tokens: [llama_token]
        var blockEnds: [Int]
        /// `segments` で区間ごとのトークン化が全体と一致せず、全体を 1 ブロックにした
        var fellBack = false
    }

    /// 区切りは再利用の有無に関係なくプロンプトだけから決まる（同じプロンプトなら常に同じ分け方で計算する）。
    private func layout(for prompt: String) throws -> PromptLayout {
        switch promptCache {
        case .off, .prefix:
            let t = try tokenize(prompt)
            return PromptLayout(tokens: t, blockEnds: [t.count])
        case .aligned:
            let t = try tokenize(prompt)
            return PromptLayout(tokens: t, blockEnds: Self.split(0, t.count, every: microBatch))
        case .segments, .segmentsNoReuse:
            let whole = try tokenize(prompt)
            var tokens: [llama_token] = []
            tokens.reserveCapacity(whole.count)
            var ends: [Int] = []
            for (i, s) in PFML3.segments(ofPrompt: prompt).enumerated() {
                tokens += try tokenize(s, addSpecial: i == 0)
                ends.append(tokens.count)
            }
            // 特殊トークンの直前で切っているので、区間ごとのトークン化は全体と同じ列になるはず。
            // 違えば（トークナイザの変更など）、全体を 1 ブロックとして扱う
            // （数えるのは `run` だけ。ここは `blockEnds(of:)` からも呼ばれる）
            guard tokens == whole, let lastEnd = ends.popLast() else {
                return PromptLayout(tokens: whole, blockEnds: [whole.count], fellBack: true)
            }
            let lastStart = ends.last ?? 0
            // 最初の区間が「ヘッダ＋文脈」か（`PFML3.buildPrompt` は文脈があるときこの形で始まる）
            let hasContext = prompt.utf8.starts(with: PFML3.contextPrefix.utf8)
            return PromptLayout(tokens: tokens, blockEnds: Self.blockEnds(
                segmentEnds: ends, hasContext: hasContext, lastStart: lastStart, lastEnd: lastEnd,
                layout: segmentLayout, block: segmentBlock))
        }
    }

    /// 区間ごとのトークン化が全体と一致しなかったことを 1 回だけ記録する（トークナイザか PFML3 の区切りの変更を疑う）。
    private func noteLayoutFallback(promptTokens: Int) {
        counters.layoutFallbacks += 1
        guard !loggedLayoutFallback else { return }
        loggedLayoutFallback = true
        let message = "LlamaEngine: per-segment tokenization differs from whole-prompt tokenization "
            + "(\(promptTokens) tokens); decoding the prompt as one block. Further occurrences are counted in stats.layoutFallbacks only."
        #if canImport(os)
        Logger(subsystem: "PlamoTranslateKit", category: "LlamaEngine").error("\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((message + "\n").utf8))
        #endif
    }

    /// `segments` のブロックの区切り。
    /// - Parameters:
    ///   - segmentEnds: 最後以外の区間の終わり（昇順）。`hasContext` なら最初は「ヘッダ＋文脈」、残りは history の組
    ///   - lastStart / lastEnd: 最後の区間（用語集＋入力＋出力ヘッダ）の範囲
    static func blockEnds(segmentEnds: [Int], hasContext: Bool, lastStart: Int, lastEnd: Int,
                          layout: SegmentLayout, block: Int) -> [Int] {
        var ends: [Int]
        let pairs = hasContext ? Array(segmentEnds.dropFirst()) : segmentEnds
        let context = hasContext ? Array(segmentEnds.prefix(1)) : []
        switch layout {
        case .structure:
            ends = segmentEnds
        case .tail:
            ends = context
        case .alternate:
            // history の 2 件目・4 件目…の後ろ（文脈が無ければ最初の組はヘッダを含む）
            ends = context + pairs.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        }
        // 最後の区間は、`2 × block` 以上のときだけ先頭から `block` ごとに分ける（短い段落でブロックを増やさない）
        let lastBlocks = block > 0 && lastEnd - lastStart >= 2 * block
            ? Self.split(lastStart, lastEnd, every: block) : [lastEnd]
        if layout == .structure || ends.last == lastStart {
            return ends + lastBlocks
        }
        // 最後の区間の先頭で区切らない（直前の部分は最後の区間の最初のブロックに含める）
        return ends.filter { $0 > 0 && $0 < lastStart } + lastBlocks
    }

    /// [start, end) を start から `size` ごとに分けた区切り（各区間の終わりの位置。最後は `end`）。
    private static func split(_ start: Int, _ end: Int, every size: Int) -> [Int] {
        guard size > 0, end - start > size else { return [end] }
        return Array(stride(from: start + size, to: end, by: size)) + [end]
    }

    /// `layout` を decode する前の KV を用意し、再利用できる先頭のトークン数を返す（0 なら KV は空）。
    /// `aligned` / `segments`: 前回までに decode を終えたブロックのうち、区切りもトークンも一致する先頭のブロック
    /// （最後のブロックは除く）だけを残す。`prefix`: 最長共通接頭辞（最後のトークンは除く）。
    /// 残りは `llama_memory_seq_rm` で削る。削れない・先頭が欠けている（SWA の窓外を捨てたキャッシュなど）場合は全消去する。
    /// KV のシフト（`seq_add`）は行わない。
    private func prepareKV(for layout: PromptLayout) -> Int {
        let tokens = layout.tokens
        var reuse = 0
        switch promptCache {
        case .off, .segmentsNoReuse:
            break
        case .prefix:
            let n = min(kvTokens.count, tokens.count - 1)
            while reuse < n && kvTokens[reuse] == tokens[reuse] { reuse += 1 }
        case .aligned, .segments:
            var i = 0
            while i < layout.blockEnds.count - 1, i < kvBlockEnds.count, layout.blockEnds[i] == kvBlockEnds[i] {
                let end = layout.blockEnds[i]
                guard end <= kvTokens.count, kvTokens[reuse..<end].elementsEqual(tokens[reuse..<end]) else { break }
                reuse = end
                i += 1
            }
        }
        guard reuse > 0 else { clearKV(); return 0 }
        if reuse < kvTokens.count {
            truncateKV(to: reuse)
            guard !kvTokens.isEmpty else { return 0 }   // 削れずに全消去した
        }
        let mem = llama_get_memory(ctx)
        guard llama_memory_seq_pos_min(mem, 0) == 0,
              llama_memory_seq_pos_max(mem, 0) == llama_pos(reuse - 1) else { clearKV(); return 0 }
        return reuse
    }

    /// テキストのトークン数（推論時と同じく BOS を含む）。プロンプトがコンテキストに収まるかの判定に使う。
    public func tokenCount(of text: String) throws -> Int {
        guard !released else { throw CancellationError() }
        return try tokenize(text).count
    }

    /// `prompt` を今の再利用方式で decode するときのブロックの終わりの位置（昇順。最後はトークン数）。計測・テスト用
    /// （`segments` で区間ごとのトークン化が全体と一致しなければ 1 ブロックになる。`stats` は変えない）。
    public func blockEnds(of prompt: String) throws -> [Int] {
        guard !released else { throw CancellationError() }
        return try layout(for: prompt).blockEnds
    }

    /// プロンプトを補完し、UTF-8 として完結したテキスト差分を `.text` で流す。
    /// 正常終了時は最後に `.finished` をちょうど 1 回流す。トークン予算（`maxTokens`、または
    /// コンテキストの残り）を EOG・停止文字列より先に使い切った場合は `.finished(.length)`
    /// （`maxTokens <= 0` も `.length`）。プロンプト自体が収まらなければ `promptTooLong` を投げる。
    /// ストリームの購読を終了（またはそのタスクをキャンセル）すると生成を中断する。
    /// `shutdown()` で中断された場合は `CancellationError` を投げる。
    public nonisolated func completeEvents(prompt: String, maxTokens: Int, stop: [String]) -> AsyncThrowingStream<CompletionEvent, Error> {
        AsyncThrowingStream { continuation in
            let registry = self.registry
            let task = registry.start { id in
                Task.detached(priority: .userInitiated) { [self] in
                    defer { registry.remove(id) }
                    let token = CancelToken()
                    do {
                        // キャンセルは actor の外（任意のスレッド）でトークンに立て、実行中の llama_decode を止めさせる
                        try await withTaskCancellationHandler {
                            try await self.run(prompt: prompt, maxTokens: maxTokens, stop: stop, cancel: token) { event in
                                continuation.yield(event)
                            }
                        } onCancel: {
                            token.cancel()
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            guard let task else {
                // shutdown 済み
                continuation.finish(throwing: CancellationError())
                return
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `completeEvents` のテキスト差分だけを流す版（終了理由が不要な場合）。
    /// `prompt + maxTokens` がコンテキストを超える場合は maxTokens を切り詰め、
    /// プロンプト自体が収まらなければ `promptTooLong` を投げる。
    public nonisolated func complete(prompt: String, maxTokens: Int, stop: [String]) -> AsyncThrowingStream<String, Error> {
        let events = completeEvents(prompt: prompt, maxTokens: maxTokens, stop: stop)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        if case .text(let s) = event { continuation.yield(s) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(prompt: String, maxTokens: Int, stop: [String], cancel: CancelToken,
                     emit: @Sendable (CompletionEvent) -> Void) throws {
        guard !released else { throw CancellationError() }
        try Task.checkCancellation()
        let layout = try self.layout(for: prompt)
        var tokens = layout.tokens
        guard !tokens.isEmpty else { throw LlamaEngineError.tokenizeFailed }
        let nCtx = Int(llama_n_ctx(ctx))
        guard tokens.count + 1 < nCtx else {
            throw LlamaEngineError.promptTooLong(promptTokens: tokens.count, contextLength: nCtx)
        }
        counters.requests += 1
        counters.promptTokens += tokens.count
        if layout.fellBack { noteLayoutFallback(promptTokens: tokens.count) }
        let budget = min(maxTokens, nCtx - tokens.count - 1)
        // 予算 0 を空の「成功」にしない（打ち切り扱い）
        guard budget > 0 else { emit(.finished(.length)); return }

        // 前回のリクエストの KV のうち再利用できる先頭のブロックだけを残す（再利用しない設定なら全て破棄）
        let reused = prepareKV(for: layout)
        counters.reusedTokens += reused
        llama_sampler_reset(sampler)
        // decode に失敗・中断した場合、KV の中身は kvTokens と一致する保証がない（llama.cpp は失敗した ubatch の分だけを消す）。
        // そのときはこの位置まで KV を戻す（戻せなければ全消去）。decode の合間でのキャンセルなら、KV は kvTokens と一致している
        var rollback: Int?
        defer { if let r = rollback { truncateKV(to: r) } }
        /// llama_decode の戻り値を確かめる。2 はキャンセル（abort コールバック）による中断
        func check(_ rc: Int32) throws {
            guard rc != 0 else { return }
            if rc == 2 && cancel.isCancelled { throw CancellationError() }
            throw LlamaEngineError.decodeFailed(rc)
        }

        let nBatch = Int(llama_n_batch(ctx))
        // プロンプトの decode 中だけ、キャンセルで llama_decode を途中で止めさせる（止めたら、最後に decode を終えた
        // ブロックの終わりまで KV を戻す）。生成は 1 トークンずつで短いので、従来どおりトークンの合間で止める
        // （KV は kvTokens と一致したまま残り、プロンプトのブロックは次のリクエストで再利用できる）
        abortState.begin(cancel)
        defer { abortState.end() }
        // ブロックごとに、その先頭から n_batch ずつ投入する（最後のブロックの末尾の logits を使う）
        var blockStart = reused
        for blockEnd in layout.blockEnds where blockEnd > reused {
            var decoded = blockStart
            while decoded < blockEnd {
                try Task.checkCancellation()
                let end = min(decoded + nBatch, blockEnd)
                rollback = blockStart
                let rc: Int32 = tokens.withUnsafeMutableBufferPointer { p in
                    let batch = llama_batch_get_one(p.baseAddress! + decoded, Int32(end - decoded))
                    return llama_decode(ctx, batch)
                }
                try check(rc)
                kvTokens.append(contentsOf: tokens[decoded..<end])
                rollback = nil
                counters.promptTokensDecoded += end - decoded
                decoded = end
            }
            kvBlockEnds.append(blockEnd)
            blockStart = blockEnd
        }

        abortState.end()

        var decoder = StopSequenceDecoder(stop: stop)
        var generated = 0
        var reason = FinishReason.length

        while generated < budget {
            try Task.checkCancellation()
            let token = llama_sampler_sample(sampler, ctx, -1)
            if llama_vocab_is_eog(vocab, token) { reason = .stop; break }
            generated += 1
            counters.generatedTokens += 1
            let text = decoder.feed(piece(token))
            if !text.isEmpty { emit(.text(text)) }
            if decoder.isStopped { emit(.finished(.stop)); return }
            if generated >= budget { break }   // 予算切れ（reason は .length のまま）

            var t = token
            rollback = kvTokens.count
            let rc: Int32 = withUnsafeMutablePointer(to: &t) { p in
                llama_decode(ctx, llama_batch_get_one(p, 1))
            }
            try check(rc)
            kvTokens.append(token)
            rollback = nil
        }
        let rest = decoder.flush()
        if !rest.isEmpty { emit(.text(rest)) }
        emit(.finished(reason))
    }
}
#endif
