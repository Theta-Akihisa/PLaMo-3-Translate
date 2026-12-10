# PlamoTranslateKit

PFN の **PLaMo 3 Translate**（GGUF）を llama.cpp でオンデバイス実行するための共有 Swift パッケージです（iOS 17 / macOS 14）。
PFML3 プロンプトは Jinja を使わずアプリ側で直接組み立てます（仕様は `shared/README.md`）。

## ターゲット

| ターゲット | 内容 | 依存 |
| --- | --- | --- |
| `PlamoTranslateCore` | 純 Swift（Foundation のみ、Linux でもビルド可）。PFML3、言語・モデルカタログ、段落分割、設定型 | なし |
| `PlamoTranslateKit` | `LlamaEngine` / `ModelStore` / `Translator`（Apple プラットフォーム専用。`#if canImport(llama)`） | Core, `llama` |

`Package.swift` の products は両方公開しているので、アプリは通常 `PlamoTranslateKit` をリンクし、`import PlamoTranslateKit` と `import PlamoTranslateCore` を使います。

## API 概要

```swift
// Core
TranslationRequest(text:targetLang:sourceLang:form:context:glossary:history:)
PFML3.buildPrompt(_:) throws -> String      // PFML3Error（日本語メッセージ）
PFML3.cleanOutput(_:) -> String
PFML3.stopStrings
LanguageCatalog.all / .targets / .name(for:)
ModelCatalog.all / .defaultModel / .spec(id:)
TextSegmenter.segments(_:) -> [Segment]      // .text / .separator（区切りを保持。\n / \r\n / \r の改行を認識）
DocumentAssembler                            // 段落ごとの訳文の組み立て＋原文との対応（SegmentAlignment）
ParagraphTranslationCache                    // 段落単位の訳文キャッシュ（LRU。Translator が内部で使う）
TextSegmenter.paragraphs(_:)
TranslationSettings                          // Codable。makeRequest(text:history:)

// Kit
let store = ModelStore()                     // @MainActor, ObservableObject
try await store.download(spec.defaultFile)   // store.downloads[file.file] で進捗 (.downloading(progress:)/.verifying/.failed)
store.cancelDownload(file); try store.delete(file)   // 呼び出し元タスクのキャンセルでも中止できる
try await store.importLocalFile(url:)        // 既存 GGUF を取り込む

let translator = Translator(store: store)    // @MainActor, ObservableObject
try await translator.load(model: spec, quant: nil, contextLength: 8192)
translator.unload()
for try await delta in translator.translate(request, maxTokens: 2048) { ... }  // 差分ストリーム
try await translator.translateOnce(request)                                    // 全文
for try await p in translator.translateDocument(text: t, settings: s) { p.text; p.alignment; p.reusedParagraphs }  // 段落ごと＋履歴＋キャッシュ
translator.clearTranslationCache()           // 段落キャッシュを消去
Translator.recommendedModels() / Translator.memoryWarning(for:)

// 低レベル（ローカル API など）
let engine = translator.engine!              // LlamaEngine（actor）
for try await e in engine.completeEvents(prompt: p, maxTokens: n, stop: PFML3.stopStrings) {
    switch e {
    case .text(let delta): ...
    case .finished(let reason): ...          // FinishReason.stop / .length
    }
}
engine.complete(prompt:maxTokens:stop:)      // テキスト差分のみ（終了理由なし）
try await engine.tokenCount(of: text)        // BOS を含むトークン数
```

- エンジンへのリクエストは `LlamaEngine`（actor）で直列化されます。UI と HTTP API から同時に呼んで構いません。
- ストリームを購読するタスクをキャンセル（または break）すると生成が中断されます。
- 生成は greedy（temperature 0）。`<|plamo:tag|>` / `<|plamo:bos|>` または EOG で停止します。
- `prompt + maxTokens` がコンテキストを超える場合は `maxTokens` を自動で切り詰め、プロンプト自体が収まらない場合は `LlamaEngineError.promptTooLong`。

### 出力の打ち切り（`FinishReason.length`）

- `completeEvents` は正常終了時に最後に `.finished` をちょうど 1 回流します。EOG・停止文字列より先にトークン予算
  （`maxTokens` またはコンテキストの残り）を使い切ると `.length` です（`maxTokens <= 0` も `.length`）。
- `Translator.translate` は全差分を流したあと `TranslatorError.outputTruncated` を投げて終わります。`translateOnce` も同様です。
- `translateDocument` は打ち切られた段落の途中までの訳を残して次の段落へ進み、`DocumentProgress.truncatedParagraphs` で件数を報告します
  （その段落は history に加えません）。

### 段落の対応（`DocumentProgress.alignment`）

`translateDocument` が流す各 `DocumentProgress` は、原文の段落とその要素の `text`（訳文）の対応を
`alignment: [SegmentAlignment]` に持ちます（スクロール連動などに使う）。

```swift
public struct SegmentAlignment: Sendable, Equatable, Hashable {
    public var sourceLocation: Int   // translateDocument(text:) に渡した文字列での位置
    public var sourceLength: Int
    public var targetLocation: Int   // その DocumentProgress.text での位置
    public var targetLength: Int
    public var isComplete: Bool      // 翻訳中の段落は false（targetLength は途中結果の長さで、伸びていく）
}
```

- 位置・長さはすべて **UTF-16 コード単位**（`NSString` / `NSRange` と同じ。`String.count` ではない）。
  `NSRange(location: a.targetLocation, length: a.targetLength)` をそのまま `p.text` に使えます。
- 翻訳対象の段落（空白以外を含む `.text`）ごとに 1 要素、文書順で、原文側・訳文側とも重なりません。
  区切り・空白のみの段落は翻訳せずそのまま出力され、要素も段落数にも含まれません。
- 開始済みの段落をすべて含みます（完了済み＋翻訳中の最大 1 つ）。翻訳中の要素は途中経過の値ごとに `text` と一致します。
- 出力が空・打ち切りの段落にも要素があります（空なら `targetLength == 0`）。訳文に空行が含まれていても対応はずれません。
- 訳文側は `PFML3.cleanOutput` で整形した後の文字列（＝ `text` に入る文字列）で数えます。
- `DocumentProgress(...)` の `alignment` 引数は省略可能（既定値 `[]`）です。

組み立てと対応の計算は Core の `DocumentAssembler` が行います（`DocumentAssembler.assemble(source:outputs:partial:)` で一括計算も可能。Linux でもテスト可）。

### 段落キャッシュ（`DocumentProgress.reusedParagraphs`）

原文の途中を編集して再翻訳したとき、変わっていない段落をモデルに送らずに済むよう、`translateDocument` は
段落単位の訳文を `Translator` 内のキャッシュ（Core の `ParagraphTranslationCache`）に保存して再利用します。

- **キー**: 段落の原文（完全一致）＋ `settings.makeRequest` と同じ正規化をした翻訳先言語（`ja(easy)` → `ja-easy`）・
  翻訳元言語（自動なら nil）・文体（翻訳先が `ja` のときのみ）・文脈・用語集（順序も区別）＋ **読み込み済み**モデルの ID と量子化。
  `settings.modelID` / `quant` ではなく実際に読み込まれているモデルを使います。
- **history はキーに含めません。** 前後の段落が変わっても、原文と設定が同じ段落は以前の訳文を再利用します（意図した動作）。
  `maxTokens` / `contextLength` / `useHistory` / `historyLimit` もキーに含めません。
- ヒットした段落はモデルを呼ばずに組み立て（対応 `alignment` もモデルで訳した段落と同じ形）、`reusedParagraphs` で件数を報告します
  （`completedParagraphs` にも含む）。連続するヒット段落は、次にモデルを呼ぶ直前（または最後）の進捗値でまとめて流すので、
  キャッシュ済みの先頭部分はすぐに表示されます。history には、ヒットした段落の訳文もこれまでどおり入ります。
- 保存するのはモデルで訳し終えた段落の整形済み訳文のみです。打ち切り（`.length`）・空の出力・キャンセル・エラー、
  生成中にモデルが入れ替わった段落は保存しません。単発の `translate` / `translateOnce` はキャッシュを使いません。
- 上限は 4,000 件または原文＋訳文で約 4 MB（UTF-8）のどちらか先に達した方。超えたら最も長く使われていないものから捨てます（LRU）。
- **消去**: `clearTranslationCache()`。別のモデル・量子化の読み込みが完了したときにも自動で空にします
  （キーにモデル・量子化が入っているので正しさには影響せず、メモリを空けるためです）。`unload()` では消さないので、
  同じモデルを読み直せば再利用できます。
- キャッシュは `Translator` の MainActor 上にあり、ほかのスレッドからは触りません。

### history とコンテキスト長

`translate` / `translateDocument` は、プロンプト + 生成用の予約（原文トークン数 × 2 + 64、最低 256、上限 `maxTokens`）が
コンテキストに収まるよう、history を古いものから削ります（`PromptBudget.fitHistory`）。history を全て削っても
原文自体が収まらない場合は `LlamaEngineError.promptTooLong` です。

`translateDocument` の history は Core の `HistoryWindow.document(limit: historyLimit)` です。1 件から追記のみで
`historyLimit` 件まで伸ばし、超えたら直近 1 件に一度に縮めます（例: 3 なら 0, 1, 2, 3, 1, 2, 3, …件）。
伸びている間は前の段落のプロンプトが次のプロンプトの先頭にそのまま残るので、エンジンが KV キャッシュを再利用できます
（下記。毎回いちばん古い 1 件を落とす引き窓だと、ヘッダの直後でプロンプトが食い違います）。平均の history 件数も
3 件から 2 件に減るので、再利用が無くても decode する量が減ります。history は `historyLimit` 件を
超えません（増やすと生成が遅くなり、文書途中の編集の再翻訳も遅くなるため）。収まらないときも、まず 1 件まで一度に
縮め（`fitHistory(trimTo:)`）、それでも収まらなければ history なしにします。従来の「直前 `historyLimit` 件」は
`HistoryWindow.sliding(limit:)` です。

### KV キャッシュの再利用（`LlamaEngine`）

`LlamaEngine` は直前のリクエストの KV キャッシュを保持し、次のプロンプトと先頭が一致する部分を再利用して、
残りだけを decode します。同じ段落の末尾だけを編集して再送した場合（ライブ翻訳の打鍵中）や、`translateDocument` の
次の段落で効きます。方式は `PromptCacheReuse`（`LlamaEngine(..., promptCache:)`、既定 `.segments`）:

- `.segments`（既定）: プロンプトを構造の区切り（`PFML3.segments(ofPrompt:)`: 「ヘッダ＋文脈」「history の 1 組」
  「用語集＋入力＋出力ヘッダ」。区切りは常に `<|plamo:tag|>` の直前）で「ブロック」に分け、最後の区間はさらに
  その先頭から `segmentBlock`（既定 128）トークンごとに分けます。ブロックごとに `llama_decode` に渡すので、
  計算の分け方はプロンプトだけで決まり、再利用の有無に関係なく同じです。再利用するのは前のリクエストで decode を
  終えた、区切りもトークンも一致する先頭のブロックだけなので、**出力は同じ区切りで再利用せずに decode した場合
  （`.segmentsNoReuse`）とビット単位で同じ**です（同じ端末・同じ設定なら）。`n_ubatch` の大きさに関係なく、
  history を伸ばした段落では前の段落の区間を、段落の末尾の編集では最後の区間の変わらない先頭を再利用できます。
  最後のブロックは logits のため毎回 decode し、生成したトークン（前の段落の訳文）は 1 トークンずつ計算したもので
  分け方が違うため再利用しません。区間ごとのトークン化が全体のトークン化と一致しない場合（想定外）は、
  プロンプト全体を 1 ブロックとして扱います（`stats.layoutFallbacks`）。
- `.aligned`: プロンプト全体を位置 0 から `n_ubatch`（既定 512、`microBatch:`）単位のブロックに分けます。出力は
  全体 decode（`.off`）と同じですが、段落の規模（数百トークン）では 512 トークンのブロックに満たず、ほぼ再利用しません。
- `.prefix`: 一致する部分（生成トークンを含む）をすべて再利用します。decode 量は最小ですが、計算の分け方が変わるため
  浮動小数点の丸めが変わり、greedy でも出力が食い違うことがあります（計測では 4 割近くの段落で変わり、訳の質が
  崩れた例もあったため既定にしていません。`docs/benchmarks/engine.md`）。
- `.off`: 毎回 KV を破棄してプロンプト全体を 1 ブロックとして decode します（従来の動作。比較・テスト用）。
  `.segmentsNoReuse` は `.segments` と同じ区切りで、再利用だけをしません（比較・計測用）。
  `setPromptCacheReuse(_:)` でも切り替えられます。

一致しない部分は `llama_memory_seq_rm` で削ります（KV のシフトはしません）。削れない場合や、キャッシュの先頭が
欠けている場合は全消去します。decode に失敗・中断（キャンセル）したら、最後に decode を終えたブロックの終わりまで
KV を戻します（戻せなければ全消去）。生成中のキャンセル（トークンの合間でしか起きない）ではそのまま使い続けます。
`stats`（`EngineStats`）で、decode したプロンプトトークン数・再利用したトークン数などの累積値を、
`blockEnds(of:)` でプロンプトのブロックの区切りを読めます。計測は `docs/benchmarks/engine.md`（トラック 1b）。

### モデルの読み込み・解放

- `load` は、ファイルが無ければ現在のモデルを残したまま `TranslatorError.modelNotInstalled` を投げます。
- `load` / `unload` は直列化され、後から呼んだものが優先されます。追い越された `load` は `CancellationError` を投げます。
- 新しいモデルを読み込む前に、旧エンジンの生成（`engine.complete*` を直接使うものも含む）を中止して停止を待ち、
  メモリを解放します（`LlamaEngine.shutdown()`）。2 つのモデルが同時にメモリに載ることはありません。
  中止された生成のストリームは `CancellationError` で終わります。

## llama.cpp の固定（pin）

`Package.swift` の `binaryTarget("llama")` で、llama.cpp 公式リリースの XCFramework を **b12176** に固定しています（URL + checksum）。
slice は `macos-arm64_x86_64` と `ios-arm64` のみです。

### 更新手順

1. 新しいリリース（例 `bXXXXX`）から `llama-bXXXXX-xcframework.zip` をダウンロード
2. `swift package compute-checksum llama-bXXXXX-xcframework.zip`
3. `Package.swift` の `url` と `checksum` を更新
4. `LlamaEngine.swift` が使う C API（`llama.h`）に変更がないか確認してビルド

## 端末・実行環境の注意

- **iOS シミュレータ slice はありません。** 実機または Mac（My Mac / Designed for iPad ではなくネイティブ macOS）で実行してください。
- 実機では Metal を使います（`gpuLayers: 99`）。
- メモリ目安（コンテキスト 8192、Q4_K_M。**あくまで推定値**）: 0.8B 約 1 GB / 2B 約 2.5 GB / 8B 約 6.5 GB。
  iPhone で 8B は強制終了の恐れがあるため `Translator.memoryWarning(for:)` で警告してください。
- モデルは `Application Support/PlamoTranslate/Models` に保存され、iCloud バックアップ対象外です。ダウンロードは SHA-256 検証後に配置します。
  途中の一時ファイル（`.download-*` / `.import-*`）は失敗・中止時に削除し、`ModelStore` の初期化時にも残骸を掃除します。
  中止したダウンロードの再開データは `.partial/<sha256>.resume` に保存されます。

## 共有データの同期とテスト

`shared/*.json` はパッケージ内にコピーして使います。`shared/` を更新したら:

```sh
apple/scripts/sync-shared.sh
```

テスト（純 Swift 部分。Linux でも可）:

```sh
cd apple/PlamoTranslateKit
swift test --filter PlamoTranslateCoreTests
```

`LlamaEngine` は Linux でも、llama.cpp（b12176）のヘッダ（`module llama` の `module.modulemap` 付き）と共有ライブラリを
渡せばビルドできます（`Translator` / `ModelStore` は Combine / CryptoKit が無いので Linux では除外されます）。
実モデルを使う KV 再利用の結合テストと速度計測は開発用パッケージ `apple/Bench` にあります（`docs/benchmarks/engine.md`）。
