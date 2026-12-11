#if canImport(llama) && canImport(Combine)
import Foundation
import PlamoTranslateCore

public enum TranslatorError: LocalizedError {
    case noModel
    case modelNotInstalled(String)
    /// 出力がトークン上限（maxTokens またはコンテキストの残り）に達し、訳文が途中で切れた
    case outputTruncated

    public var errorDescription: String? {
        switch self {
        case .noModel: return "モデルが読み込まれていません。"
        case .modelNotInstalled(let n): return "モデル \(n) がダウンロードされていません。"
        case .outputTruncated:
            return "出力が最大トークン数に達したため、訳文が途中で打ち切られました。入力を短く分けるか、最大トークン数を増やしてください。"
        }
    }
}

public enum TranslatorState: Equatable, Sendable {
    case noModel
    case loading
    case ready(modelID: String)
    case error(String)
}

/// アプリ向けの高レベル API。エンジンへのリクエストは `LlamaEngine`（actor）で直列化される。
@MainActor
public final class Translator: ObservableObject {
    @Published public private(set) var state: TranslatorState = .noModel
    public let store: ModelStore
    public private(set) var engine: LlamaEngine?
    public private(set) var loadedModelID: String?
    /// load / unload のたびに増える。古い load は自分の世代が最新でなくなったら中止する
    private var loadGeneration = 0
    /// 最後に開始した load / unload の処理。次の load / unload はこれの完了を待ってから始める（直列化）
    private var lifecycle: Task<Void, Never>?
    /// 読み込み済みモデルの量子化（段落キャッシュのキーに使う）
    private var loadedQuant: String?
    /// `translateDocument` の段落単位の訳文キャッシュ。キーにモデル ID・量子化を含む。
    /// 別のモデル・量子化の読み込みが完了したら空にする（`unload` では消さない: 同じモデルを読み直せば再利用できる）
    private var paragraphCache = ParagraphTranslationCache()
    /// `paragraphCache` の中身を作ったモデル
    private var paragraphCacheModelID: String?
    private var paragraphCacheQuant: String?

    public init(store: ModelStore) { self.store = store }
    public convenience init() { self.init(store: ModelStore()) }

    // MARK: - Load

    /// モデルを読み込む。
    ///
    /// - ファイルが無ければ、現在のエンジンはそのままで `modelNotInstalled` を投げる。
    /// - load / unload は直列化され、後から呼ばれたものが優先される。追い越された load は
    ///   `CancellationError` を投げる（呼び出し元タスクのキャンセルでも同様）。
    /// - 新しいエンジンを作る前に、旧エンジンの生成を中止して停止を待ち、メモリを解放する
    ///   （2 つのモデルが同時にメモリに載ることはない）。
    /// - `promptCache` / `microBatch` / `segmentBlock` / `segmentLayout` はそのまま `LlamaEngine` に渡す（既定値もエンジンと同じ）。
    public func load(model: ModelSpec, quant: String? = nil, contextLength: Int = 8192,
                     promptCache: PromptCacheReuse = LlamaEngine.defaultPromptCache,
                     microBatch: Int = LlamaEngine.defaultMicroBatch,
                     segmentBlock: Int = LlamaEngine.defaultSegmentBlock,
                     segmentLayout: SegmentLayout = LlamaEngine.defaultSegmentLayout) async throws {
        let file = model.file(quant: quant)
        guard store.isInstalled(file) else {
            throw TranslatorError.modelNotInstalled("\(model.label) \(file.quant)")
        }
        loadGeneration += 1
        let generation = loadGeneration
        state = .loading
        let previous = lifecycle
        let url = store.localURL(for: file)
        let modelID = model.id
        let resolvedQuant = file.quant
        let work: Task<Void, Error> = Task { @MainActor in
            _ = await previous?.value
            try await self.performLoad(generation: generation, modelID: modelID, quant: resolvedQuant,
                                       url: url, contextLength: contextLength,
                                       promptCache: promptCache, microBatch: microBatch, segmentBlock: segmentBlock,
                                       segmentLayout: segmentLayout)
        }
        lifecycle = Task { _ = await work.result }
        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func isCurrentLoad(_ generation: Int) -> Bool {
        generation == loadGeneration && !Task.isCancelled
    }

    private func performLoad(generation: Int, modelID: String, quant: String, url: URL, contextLength: Int,
                             promptCache: PromptCacheReuse, microBatch: Int, segmentBlock: Int,
                             segmentLayout: SegmentLayout) async throws {
        do {
            guard isCurrentLoad(generation) else { throw CancellationError() }
            // 旧エンジンの生成を止め、停止を待ってから解放する
            if let old = engine {
                engine = nil
                loadedModelID = nil
                loadedQuant = nil
                await old.shutdown()
            }
            guard isCurrentLoad(generation) else { throw CancellationError() }
            let e = try await Task.detached(priority: .userInitiated) {
                try LlamaEngine(modelURL: url, contextLength: contextLength,
                                promptCache: promptCache, microBatch: microBatch, segmentBlock: segmentBlock,
                                segmentLayout: segmentLayout)
            }.value
            // 読み込み中に別の load / unload が始まっていたら（またはキャンセルされたら）、この結果は捨てる
            guard isCurrentLoad(generation) else {
                await e.shutdown()
                throw CancellationError()
            }
            engine = e
            loadedModelID = modelID
            loadedQuant = quant
            // 別のモデル・量子化の訳文は二度とヒットしないので捨てる（キーにも含まれるので正しさには影響しない）
            if paragraphCacheModelID != modelID || paragraphCacheQuant != quant {
                paragraphCache.removeAll()
                paragraphCacheModelID = modelID
                paragraphCacheQuant = quant
            }
            state = .ready(modelID: modelID)
        } catch {
            // 追い越された場合、state は新しい load / unload が管理する
            if generation == loadGeneration {
                if error is CancellationError {
                    // キャンセルされた load: 旧エンジンが残っていればその状態に戻す
                    if let id = loadedModelID { state = .ready(modelID: id) } else { state = .noModel }
                } else {
                    state = .error(error.localizedDescription)
                }
            }
            throw error
        }
    }

    /// エンジンを解放する。読み込み中の load は中止され（`CancellationError`）、
    /// 実行中の生成は中断される。メモリの解放はバックグラウンドで完了し、次の load はその完了を待つ。
    public func unload() {
        loadGeneration += 1
        let old = engine
        engine = nil
        loadedModelID = nil
        loadedQuant = nil
        state = .noModel
        let previous = lifecycle
        lifecycle = Task {
            _ = await previous?.value
            await old?.shutdown()
        }
    }

    /// `unload()` してから、読み込み中の load の中止とモデルの解放が終わるまで待つ。アプリの終了前に呼ぶ。
    /// Metal では、モデルを解放しないままプロセスが終了すると llama.cpp の終了処理（`ggml_metal_device_free` の
    /// `GGML_ASSERT([rsets->data count] == 0)`）で abort する。
    public func shutdown() async {
        unload()
        await lifecycle?.value
    }

    // MARK: - Translate

    /// 1 リクエスト（1 セグメント）を翻訳し、テキスト差分をストリームする。
    /// 先頭の空白は取り除く。末尾の空白・停止文字列は差分には含まれない（停止文字列は保留して捨てる）。
    /// `request.history` はコンテキストに収まるよう古いものから削る（`historyTrimTarget` があれば、
    /// まずその件数まで一度に縮める。`PromptBudget.fitHistory(trimTo:)`）。
    /// 出力がトークン上限で切れた場合は、全差分を流したあと `TranslatorError.outputTruncated` を投げて終わる。
    public func translate(_ request: TranslationRequest, maxTokens: Int = 2048,
                          historyTrimTarget: Int? = nil) -> AsyncThrowingStream<String, Error> {
        guard let engine else {
            return AsyncThrowingStream { $0.finish(throwing: TranslatorError.noModel) }
        }
        do { _ = try PFML3.buildPrompt(request) }
        catch { return AsyncThrowingStream { $0.finish(throwing: error) } }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var started = false
                var reason: FinishReason?
                do {
                    let fitted = try await Self.fitHistory(request, engine: engine, maxTokens: maxTokens,
                                                           trimTo: historyTrimTarget)
                    let prompt = try PFML3.buildPrompt(fitted)
                    for try await event in engine.completeEvents(prompt: prompt, maxTokens: maxTokens, stop: PFML3.stopStrings) {
                        switch event {
                        case .text(let delta):
                            var d = Substring(delta)
                            if !started {
                                d = d.drop(while: { $0.isWhitespace })
                                if d.isEmpty { continue }
                                started = true
                            }
                            continuation.yield(String(d))
                        case .finished(let r):
                            reason = r
                        }
                    }
                    if reason == .length {
                        continuation.finish(throwing: TranslatorError.outputTruncated)
                    } else {
                        continuation.finish()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// history があれば、プロンプト + 生成用の予約がコンテキストに収まるまで古い順に削る。
    private nonisolated static func fitHistory(_ request: TranslationRequest, engine: LlamaEngine,
                                               maxTokens: Int, trimTo: Int?) async throws -> TranslationRequest {
        guard !request.history.isEmpty else { return request }
        return try await PromptBudget.fitHistory(request, contextLength: engine.contextLength, maxTokens: maxTokens,
                                                 trimTo: trimTo) {
            try await engine.tokenCount(of: $0)
        }
    }

    /// 全文を翻訳して返す（ストリームを読み切る）。出力が切れた場合は `TranslatorError.outputTruncated`。
    public func translateOnce(_ request: TranslationRequest, maxTokens: Int = 2048) async throws -> String {
        var out = ""
        for try await d in translate(request, maxTokens: maxTokens) { out += d }
        return PFML3.cleanOutput(out)
    }

    /// 文書を空行区切りの段落に分けて順に翻訳する。
    /// `useHistory` が有効なら直前の（原文, 訳文）を最大 `historyLimit` 件、history として渡す。
    /// history は `HistoryWindow.document`: 1 件から追記のみで `historyLimit` 件まで伸ばし、超えたら直近 1 件に
    /// 一度に縮める（伸びている間はプロンプトの先頭が前の段落と一致するので、エンジンが KV キャッシュを再利用できる）。
    /// コンテキストに収まらない場合は、まず 1 件まで縮め、それでも収まらなければ history なしにする。
    /// 各要素は「現時点で組み立て済みの全訳文」（区切りは原文のまま保持）。
    /// 出力が上限で切れた段落は途中までの訳を残して次の段落へ進み、`truncatedParagraphs` で報告する
    /// （その段落は history に加えない）。
    /// 各要素の `alignment` は、`text`（原文）とその要素の `text`（訳文）の段落対応（UTF-16 単位）。
    /// 空白のみの段落は翻訳せずそのまま出力し、段落数・対応には含めない。
    ///
    /// 段落キャッシュ: 原文・設定（言語・文体・文脈・用語集）・読み込み済みモデル／量子化が同じ段落を
    /// 以前に翻訳していれば、モデルを呼ばずにその訳文を使い、`reusedParagraphs` で件数を報告する
    /// （history はキーに含めないので、前後の段落が変わっても再利用する）。
    /// 連続するキャッシュ済み段落は、次にモデルを呼ぶ前（または最後）にまとめて流す。
    /// モデルで翻訳した段落は、打ち切り・空・キャンセル・エラーでなければキャッシュに保存する。
    /// `clearTranslationCache()` で消去できる。
    public func translateDocument(text: String, settings: TranslationSettings) -> AsyncThrowingStream<DocumentProgress, Error> {
        let assembler = DocumentAssembler(source: text)
        let total = assembler.totalParagraphs
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self else { continuation.finish(); return }
                var doc = assembler
                var done = 0
                var truncatedCount = 0
                var reusedCount = 0
                /// キャッシュから完了させた段落をまだ流していない
                var hasUnsentReused = false
                var history = HistoryWindow.document(limit: settings.historyLimit)
                func progress(_ snapshot: DocumentAssembler.Snapshot, finished: Bool = false) -> DocumentProgress {
                    DocumentProgress(text: snapshot.text, totalParagraphs: total, completedParagraphs: done,
                                     isFinished: finished, truncatedParagraphs: truncatedCount,
                                     alignment: snapshot.alignment, reusedParagraphs: reusedCount)
                }
                do {
                    while let src = doc.beginNextParagraph() {
                        try Task.checkCancellation()
                        let hist = settings.useHistory ? history.pairs : []
                        let req = settings.makeRequest(text: src, history: hist)
                        // キーは実際に使うエンジンのモデルで作る（未読み込みならキャッシュを使わず translate がエラーにする）
                        let usedEngine = self.engine
                        var cacheKey: ParagraphTranslationCache.Key?
                        if usedEngine != nil, let modelID = self.loadedModelID, let quant = self.loadedQuant {
                            cacheKey = ParagraphTranslationCache.key(for: req, modelID: modelID, quant: quant)
                        }
                        if let cacheKey, let cached = self.paragraphCache.lookup(cacheKey) {
                            // fresh な段落と同じく complete で組み立てる（対応も同じ形になる）
                            doc.complete(output: cached)
                            done += 1
                            reusedCount += 1
                            history.append(HistoryPair(source: src, translation: cached))
                            hasUnsentReused = true
                            continue
                        }
                        if hasUnsentReused {
                            // ここまでのキャッシュ済み段落を、モデルの最初の出力を待たずに表示させる
                            continuation.yield(progress(doc.snapshot()))
                            hasUnsentReused = false
                        }
                        var part = ""
                        var truncated = false
                        do {
                            for try await d in self.translate(req, maxTokens: settings.maxTokens,
                                                              historyTrimTarget: history.keep) {
                                part += d
                                continuation.yield(progress(doc.snapshot(partial: part)))
                            }
                        } catch TranslatorError.outputTruncated {
                            truncated = true
                        }
                        // 対応の訳文側は整形後の文字列で数える（text に入るのはこの文字列）
                        let cleaned = PFML3.cleanOutput(part)
                        doc.complete(output: cleaned)
                        done += 1
                        if truncated {
                            truncatedCount += 1
                        } else if !cleaned.isEmpty {
                            history.append(HistoryPair(source: src, translation: cleaned))
                            // 購読終了でストリームが途中で終わった場合（キャンセル）や、生成中にモデルが
                            // 入れ替わった場合は保存しない
                            if let cacheKey, !Task.isCancelled, self.engine === usedEngine {
                                self.paragraphCache.store(cleaned, for: cacheKey)
                            }
                        }
                        continuation.yield(progress(doc.snapshot()))
                    }
                    // beginNextParagraph が nil を返した時点で末尾の区切りまで text に入っている
                    continuation.yield(progress(doc.snapshot(), finished: true))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Paragraph cache

    /// `translateDocument` の段落キャッシュをすべて削除する。
    public func clearTranslationCache() {
        paragraphCache.removeAll()
    }

    // MARK: - Device RAM

    public nonisolated static var physicalMemoryGB: Double {
        Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    }

    /// 端末の RAM が `minRamGB` を満たす（報告値は実容量より小さいので 10% の余裕を見る）モデル。
    public nonisolated static func recommendedModels(from catalog: [ModelSpec] = ModelCatalog.all) -> [ModelSpec] {
        catalog.filter { physicalMemoryGB >= Double($0.minRamGB) * 0.9 }
    }

    /// 警告が必要なら日本語メッセージを返す（例: iPhone で 8B）。
    public nonisolated static func memoryWarning(for model: ModelSpec) -> String? {
        let ram = physicalMemoryGB
        if ram < Double(model.minRamGB) * 0.9 {
            return String(format: "このモデルには RAM %d GB 以上を推奨します（この端末: 約 %.1f GB）。動作が不安定になる可能性があります。",
                          model.minRamGB, ram)
        }
        #if os(iOS)
        if model.size == "8b" {
            return "8B モデルは iPhone ではメモリ負荷が非常に高く、アプリが強制終了される場合があります。0.8B / 2B を推奨します。"
        }
        #endif
        return nil
    }
}
#endif
