#if canImport(llama)
import Foundation
#if canImport(Darwin)
import Darwin
#endif
import llama
import PlamoTranslateCore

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
    /// `run` を開始したリクエスト数（プロンプトのトークナイズまで進んだもの）
    public var requests = 0
    /// トークナイズしたプロンプトのトークン数の合計（BOS を含む）
    public var promptTokens = 0
    /// `llama_decode` に渡したプロンプトトークン数の合計
    public var promptTokensDecoded = 0
    /// 前回までの KV キャッシュから再利用したプロンプトトークン数の合計
    public var reusedTokens = 0
    /// サンプリングした（EOG 以外の）生成トークン数の合計
    public var generatedTokens = 0

    public init() {}
}

/// 前回までのリクエストの KV キャッシュをどう再利用するか。
public enum PromptCacheReuse: String, Sendable, CaseIterable {
    /// 再利用しない（毎回 KV を破棄してプロンプト全体を decode する）
    case off
    /// 新しいプロンプトと先頭が一致する部分（最長共通接頭辞）をすべて再利用する。decode 量は最小だが、
    /// バッチの分け方（と生成時の 1 トークンずつの decode）が全体 decode と変わるため、浮動小数点の丸めが変わり、
    /// greedy でも出力が全体 decode と食い違うことがある
    case prefix
    /// 一致する部分のうち、全体 decode と同じ分け方（`n_ubatch` 単位の完全なブロック）で
    /// プロンプトとして計算済みのものだけを再利用する。続きもブロック境界から decode するので、
    /// 出力は全体 decode と同じになる（同じ端末・同じ設定なら）
    case aligned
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
    /// KV キャッシュ（シーケンス 0、位置 0 から連続）に入っているトークン。
    /// `llama_decode` が成功したものだけを入れる（EOG・停止文字列で終わったときの最後のトークンは
    /// サンプリングしただけで decode していないので含まない）。
    private var kvTokens: [llama_token] = []
    /// `kvTokens` の先頭のうち、全体 decode と同じ分け方（位置 0 からの `microBatch` 単位の完全なブロック）で
    /// プロンプトとして計算したトークン数（`microBatch` の倍数。生成トークンは含まない）
    private var alignedTokens = 0

    /// static let は遅延・スレッドセーフに 1 回だけ評価される。
    private static let backendInitialized: Void = { llama_backend_init() }()

    private static func ensureBackend() { _ = backendInitialized }

    /// `n_ubatch` の既定値（llama.cpp の既定と同じ 512）。`aligned` はこの単位でしか KV を再利用できないので、
    /// 小さくすると再利用は増えるが（128 で、末尾を編集した段落の再送の TTFT が約 1/4）、プロンプトの decode が遅くなり、
    /// 再利用の無いリクエスト（文書途中の編集など）が遅くなる。計測は docs/benchmarks/engine.md。
    public static let defaultMicroBatch = 512

    /// KV キャッシュの再利用方式の既定値。`aligned` は出力を変えない（n_ubatch 512 で 600〜1500 トークンの
    /// プロンプトでも全体 decode と完全一致することを確認済み。docs/benchmarks/engine.md）。
    public static let defaultPromptCache: PromptCacheReuse = .aligned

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
    public init(modelURL: URL, contextLength: Int = 8192, gpuLayers: Int32 = 99, threads: Int? = nil,
                promptCache: PromptCacheReuse = LlamaEngine.defaultPromptCache,
                microBatch: Int = LlamaEngine.defaultMicroBatch) throws {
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
        llama_sampler_free(sampler)
        llama_free(ctx)
        llama_model_free(model)
    }

    // MARK: - Tokenize / detokenize

    private func tokenize(_ text: String) throws -> [llama_token] {
        let utf8Count = text.utf8.count
        guard utf8Count < Int(Int32.max) - 16 else { throw LlamaEngineError.tokenizeFailed }
        var cap = utf8Count + 16
        var buf = [llama_token](repeating: 0, count: cap)
        var n = llama_tokenize(vocab, text, Int32(utf8Count), &buf, Int32(cap), true, true)
        if n < 0 && n != Int32.min {   // INT32_MIN はオーバーフロー
            cap = Int(-n)
            buf = [llama_token](repeating: 0, count: cap)
            n = llama_tokenize(vocab, text, Int32(utf8Count), &buf, Int32(cap), true, true)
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
        alignedTokens = 0
    }

    /// `tokens` を decode する前の KV を用意し、再利用できる先頭のトークン数を返す（0 なら KV は空）。
    /// 最長共通接頭辞（LCP。`aligned` ならその中の計算済みブロック境界まで）より後ろを `llama_memory_seq_rm` で削る。
    /// 最後のトークンは logits を得るために必ず decode し直す。削れない・先頭が欠けている（SWA の窓外を捨てた
    /// キャッシュなど）場合は全消去する。KV のシフト（`seq_add`）は行わない。
    private func prepareKV(for tokens: [llama_token]) -> Int {
        guard promptCache != .off, !kvTokens.isEmpty, !tokens.isEmpty else { clearKV(); return 0 }
        let n = min(kvTokens.count, tokens.count - 1)
        var lcp = 0
        while lcp < n && kvTokens[lcp] == tokens[lcp] { lcp += 1 }
        if promptCache == .aligned {
            lcp = min(lcp, alignedTokens) / microBatch * microBatch
        }
        guard lcp > 0 else { clearKV(); return 0 }
        let mem = llama_get_memory(ctx)
        if lcp < kvTokens.count {
            guard llama_memory_seq_rm(mem, 0, llama_pos(lcp), -1) else { clearKV(); return 0 }
            kvTokens.removeSubrange(lcp...)
            alignedTokens = min(alignedTokens, lcp)
        }
        guard llama_memory_seq_pos_min(mem, 0) == 0,
              llama_memory_seq_pos_max(mem, 0) == llama_pos(lcp - 1) else { clearKV(); return 0 }
        return lcp
    }

    /// テキストのトークン数（推論時と同じく BOS を含む）。プロンプトがコンテキストに収まるかの判定に使う。
    public func tokenCount(of text: String) throws -> Int {
        guard !released else { throw CancellationError() }
        return try tokenize(text).count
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
        var tokens = try tokenize(prompt)
        counters.requests += 1
        counters.promptTokens += tokens.count
        let nCtx = Int(llama_n_ctx(ctx))
        guard tokens.count + 1 < nCtx else {
            throw LlamaEngineError.promptTooLong(promptTokens: tokens.count, contextLength: nCtx)
        }
        let budget = min(maxTokens, nCtx - tokens.count - 1)
        // 予算 0 を空の「成功」にしない（打ち切り扱い）
        guard budget > 0 else { emit(.finished(.length)); return }

        // 前回のリクエストの KV のうち一致する先頭だけを残す（再利用しない設定なら全て破棄）
        let reused = prepareKV(for: tokens)
        counters.reusedTokens += reused
        llama_sampler_reset(sampler)
        // decode に失敗・中断した場合、KV の中身は kvTokens と一致する保証がないので破棄する
        // （decode の合間でのキャンセルなら、そのときの KV は kvTokens と一致している）
        var kvConsistent = true
        defer { if !kvConsistent { clearKV() } }
        /// llama_decode の戻り値を確かめる。2 はキャンセル（abort コールバック）による中断
        func check(_ rc: Int32) throws {
            guard rc != 0 else { return }
            if rc == 2 && cancel.isCancelled { throw CancellationError() }
            throw LlamaEngineError.decodeFailed(rc)
        }

        let nBatch = Int(llama_n_batch(ctx))
        var decoded = reused
        // プロンプトの decode 中だけ、キャンセルで llama_decode を途中で止めさせる（止めたら KV は全消去）。
        // 生成は 1 トークンずつで短いので、従来どおりトークンの合間で止める（KV は kvTokens と一致したまま残り、再利用できる）
        abortState.begin(cancel)
        defer { abortState.end() }
        // プロンプトを n_batch ごとに分割して投入（最後のチャンクの末尾 logits を使う）
        while decoded < tokens.count {
            try Task.checkCancellation()
            let end = min(decoded + nBatch, tokens.count)
            kvConsistent = false
            let rc: Int32 = tokens.withUnsafeMutableBufferPointer { p in
                let batch = llama_batch_get_one(p.baseAddress! + decoded, Int32(end - decoded))
                return llama_decode(ctx, batch)
            }
            try check(rc)
            kvTokens.append(contentsOf: tokens[decoded..<end])
            kvConsistent = true
            // n_batch は n_ubatch の倍数なので、位置 0（またはブロック境界）から続けて decode した
            // 完全なブロックは全体 decode と同じ分け方で計算されている
            if alignedTokens == decoded && decoded % microBatch == 0 {
                alignedTokens = end / microBatch * microBatch
            }
            counters.promptTokensDecoded += end - decoded
            decoded = end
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
            kvConsistent = false
            let rc: Int32 = withUnsafeMutablePointer(to: &t) { p in
                llama_decode(ctx, llama_batch_get_one(p, 1))
            }
            try check(rc)
            kvTokens.append(token)
            kvConsistent = true
        }
        let rest = decoder.flush()
        if !rest.isEmpty { emit(.text(rest)) }
        emit(.finished(reason))
    }
}
#endif
