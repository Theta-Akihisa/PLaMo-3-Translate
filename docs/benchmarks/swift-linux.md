# トラック 2: Swift のビルドとテスト（Linux）— 結果

目標と止め方は [README.md](README.md) のトラック 2 を参照。このファイルは基準値・各回の変更・最終値の記録。

## 環境

- Linux コンテナ x86_64、4 コア（他トラックと共有。ビルド・テストはすべて `flock` で直列化）
- Swift 6.2（swift-6.2-RELEASE）、Linux 用ツールチェーン（swift-corelibs-foundation / XCTest）
- llama.cpp b12176 をソースからビルドしたもの（`include/module.modulemap`＋`lib/libllama.so` など）
- 基準コミット: `365e351`（ブランチ `claude/dreamy-allen-6w7rgl`）

## 基準値（変更前）

| 項目 | 値 |
| --- | --- |
| Core `swift build`（`apple/PlamoTranslateKit`） | エラー 0、警告 0（`-strict-concurrency=complete` でも 0） |
| Core `swift test` | 55/55 成功、スキップ 0 |
| アプリの計算部分のテスト（`LiveTranslationTests`・`ScrollSyncTests`） | Linux でビルドする手段が無い（Xcode の macOS テストターゲットのみ） |
| Apple 専用ファイルの構文チェック | 未実施 |
| エンジン込みの Kit（`PlamoTranslateKit` ターゲット＋llama.cpp） | 未実施 |

## 各回

### 1 回目: 開発用パッケージ `apple/LinuxTests` を作り、そのままビルド

- `apple/LinuxTests/Package.swift`（swift-tools-version 5.9、言語モード 5 = アプリの `SWIFT_VERSION 5.0` と同じ）。
  `Sources/PlamoTranslateApp/` と `Tests/PlamoTranslateAppTests/` の .swift は `App/` の実ファイルへのシンボリックリンク（コピーしない）。
  ターゲット名＝モジュール名を `PlamoTranslateApp` にして、テストの `@testable import PlamoTranslateApp` を変更せずにコンパイルする。
  `PlamoTranslateCore` は `../PlamoTranslateKit` へのパス依存。
- `ScrollSyncMath.swift`・`ScrollSyncTests.swift` の `import CoreGraphics` は Linux に無い。`CGFloat` などは swift-corelibs-foundation にあるので、
  Foundation を `@_exported import` するだけの代替モジュール `CoreGraphics` を **Linux のときだけ** マニフェストで定義した
  （macOS でこのパッケージを開いても本物の CoreGraphics を隠さない）。実ファイルは変更しない。
- 最初は `App/Shared/API/*.swift` と `App/Tests/APIRouterTests.swift` も入れた。
- 結果: `LiveTranslation.swift`・`ScrollSyncMath.swift` はエラー 0 でコンパイル。**`APIRouter.swift:153` がエラー 2 件**:
  `CFGetTypeID(n) == CFBooleanGetTypeID()`（JSON の true/false を数値から除く判定）が Linux の Foundation に無い（CoreFoundation の Darwin 専用 API）。
- 対応: API 一式は Apple 専用の依存があるので **LinuxTests から外した**（範囲外のファイルなので修正はしない。下の「残り」を参照）。

### 2 回目: API を外して再ビルド

- 結果: ヘルパーはエラー 0。**`ScrollSyncTests.swift:43-44` がエラー 2 件**: `FileTextLoader.normalizeLineEndings` が見つからない。
  `FileTextLoader.swift` は PDFKit / Vision / UniformTypeIdentifiers / UIKit・AppKit を使うので Linux ではコンパイルできない
  （トラック 3 が `PDFTextReflow` を Core へ移している最中のファイルでもあるので触らない）。
- テストは消さない・弱めない。

### 3 回目: `normalizeLineEndings` だけを同じ本文で置き、ずれを検査するテストを追加

- `Sources/PlamoTranslateApp/Stubs/FileTextLoaderStub.swift`: `enum FileTextLoader { static func normalizeLineEndings }` を実ファイルと **同じ本文** で置く（5 行）。
- `Tests/PlamoTranslateAppTests/StubSyncTests.swift`（LinuxTests 専用）: `App/Shared/FileTextLoader.swift` と代替ファイルから
  `static func normalizeLineEndings(_ s: String) -> String {` 〜 同じ字下げの `}` までを取り出し、行ごとに一致することを確かめる。
  実ファイル側が変わる（または関数が移動する）と、このテストが失敗して知らせる。
- 結果: **ビルド エラー 0・警告 0、テスト 36/36 成功**（`LiveTranslationTests` 14 件＋`ScrollSyncTests` 21 件＋ずれの検査 1 件）。
  `-strict-concurrency=complete` でも警告 0。
- `swiftc -parse` の一括チェック: `apple/App/**`（Views・iOS・macOS・API・Tests を含む）と `Sources/PlamoTranslateKit/**` の **33/33 ファイルが構文エラー 0**。修正なし。
- `apple/scripts/linux-check.sh` を追加（Core → LinuxTests → parse → エンジン込みの Kit。1 行の集計、失敗で 0 以外）。

### 4 回目: 確認（新しい計測）

- `linux-check.sh` を 3 回（うち 1 回はコミット後のクリーンなツリー、すべてクリーンビルド）実行し、毎回
  `linux-check PASS | core errors=0 warnings=0 tests 55/55 (skipped 0) | app-helpers errors=0 warnings=0 tests 36/36 (skipped 0) | parse 33/33 | kit-engine SKIP(…)`。
- `PLAMO_LLAMA_PREFIX` を指定すると **kit-engine は FAIL（エラー 1 件）**: `ModelStore.swift:3` の `import CryptoKit` が Linux に無い。
  これはトラック 1 の担当（`ModelStore.swift` のガード）なので触らない。代わりに次を確認した:
  - `swiftc -typecheck` で `LlamaEngine.swift` 単体を llama.cpp のヘッダと Core のモジュールに対して型検査 → **エラー 0**。
  - 作業用のコピー（コミットしない）で `ModelStore.swift` を `#if canImport(llama) && canImport(CryptoKit)`、`Translator.swift` を
    `#if canImport(llama) && canImport(Combine)`（`ObservableObject` / `@Published` を使うため）にすると、
    スクリプトと同じフラグで `PlamoTranslateKit` ターゲットのビルドが **成功**。トラック 1 のガードが入れば kit-engine も PASS になる見込み。
- 目標とガードを 2 回続けて満たしたので、止め方の規則に従い終了。

## 最終値と目標

| 項目 | 目標 | 最終値 |
| --- | --- | --- |
| Core ビルド | エラー 0 | エラー 0、警告 0（strict-concurrency=complete でも 0） |
| Core テスト | 100% 成功、55 件以上 | 55/55、スキップ 0（このトラックでは Core を変更していない） |
| LinuxTests ビルド | エラー 0 | エラー 0、警告 0（strict-concurrency=complete でも 0） |
| `LiveTranslationTests`・`ScrollSyncTests` | 開発用パッケージで 100% 成功 | 35/35（＋ずれの検査 1 件 = 36/36）、スキップ 0 |
| Apple 専用ファイルの `swiftc -parse` | エラー 0 | 33/33 ファイルでエラー 0 |
| `LlamaEngine.swift` が Linux でビルド | ビルドできる | 統合後（`241f6e8`）は `PlamoTranslateKit` ターゲットがエラー 0・警告 0 でビルド（下の「統合後の最終確認」） |
| 手を入れた Apple 専用ファイル | parse が通る、変更は `#if` か検証済み API に限る | このトラックでは App / Kit のファイルを 1 つも変更していない |

テスト件数の内訳（LinuxTests）: `TranslationRoutingTests` 4、`TranslationMemoTests` 4、`StickySourceLanguageTests` 1、`LiveOutputPolicyTests` 3、`TailSpliceTests` 2、
`TextUnitsTests` 4、`AlignmentAdjustTests` 3、`AlignmentUnitsTests` 6、`ScrollMappingTests` 4、`TextTailEditTests` 4、`StubSyncTests` 1。

## 統合後の最終確認（トラック 1・3 を取り込んだ `241f6e8`）

`PLAMO_LLAMA_PREFIX`・`PLAMO_MODEL` を指定して `linux-check.sh` を実行:

`linux-check PASS | core errors=0 warnings=0 tests 114/114 (skipped 0) | app-helpers errors=0 warnings=0 tests 36/36 (skipped 0) | parse 33/33 | kit-engine OK(warnings=0)`

- Core 114 件 = 既存 55＋`PDFTextReflowTests` 45（目標 25 以上）＋`HistoryWindowTests` 14（目標 8 以上）。
- エンジンの KV 再利用テスト（`apple/Bench` の `EngineKVTests`、実モデル 0.8B Q4_K_M）: 10/10 成功（目標 5 件以上）。
- トラック 1 の `#if canImport(llama) && canImport(Combine)`（Translator）・`&& canImport(CryptoKit)`（ModelStore）で kit-engine が通るようになった。
- `FileTextLoader.normalizeLineEndings` はトラック 3 でも変更なし（ずれの検査も成功）。

トラック 2 の目標はすべて達成。

## Apple 専用で、Linux では確かめていないもの

- **型検査していない**（構文チェックのみ）: SwiftUI の画面（`App/Shared/Views/*`、`App/iOS/*`、`App/macOS/*`）、`KitBridge.swift`、`SyncedTextView.swift`、
  `TextScale.swift`、`Support.swift`、`LanguageDetector.swift`（NaturalLanguage）、`FileTextLoader.swift`（PDFKit / Vision）、
  `Translator.swift`（Combine）、`ModelStore.swift`（CryptoKit）。
- **`App/Shared/API/*` と `APIRouterTests.swift`（21 件）**: `APIRouter.swift` の `CFGetTypeID` / `CFBooleanGetTypeID` が Darwin 専用のため外した。
  `APIBackend.swift`・`HTTPMessage.swift` は Foundation のみ。Linux でも動かすなら、その 1 行（JSON の true/false を整数として受け付けない判定）を
  `#if canImport(Darwin)` で分け、Linux 側に「NSNumber が Bool 由来か」の別の判定を用意する必要がある。
  swift-corelibs-foundation の `JSONSerialization` が true/false をどう返すかは Darwin と異なりうるので、その判定と `APIRouterTests` を
  Linux で通すには別途の検証が要る（アプリの挙動に関わるファイルなので、このトラックでは変更しない）。
- `FileTextLoader.normalizeLineEndings` は Linux では代替ファイルの本文で検証している（本文の一致はテストで保証）。本物を Linux でコンパイルするには、
  この関数を Apple 専用の import を持たないファイル（例: Core や `ScrollSyncMath.swift` の `TextUnits`）へ移すのがよい（トラック 3 の作業と合わせて検討）。
- Xcode でのアプリのビルド・`PlamoTranslate-macOSTests` の実行は未確認（Linux では不可能）。`apple/LinuxTests` は `project.yml` の
  `sources`（`App/Shared`・`App/iOS`・`App/macOS`・`App/Tests`）の外にあるので、XcodeGen の生成物には入らない。
