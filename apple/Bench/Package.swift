// swift-tools-version:5.9
// 開発用（アプリには含めない）: 翻訳エンジンの速度計測 `plamo-bench` と、実モデルを使う KV 再利用の結合テスト。
// 計測方針は docs/benchmarks/README.md、結果は docs/benchmarks/engine.md。
// Linux では llama.cpp のヘッダ（module.modulemap 付き）とライブラリを -I / -L で渡してビルドする（engine.md 参照）。
import PackageDescription

let package = Package(
    name: "PlamoBench",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [
        .package(path: "../PlamoTranslateKit"),
    ],
    targets: [
        .executableTarget(
            name: "plamo-bench",
            dependencies: [
                .product(name: "PlamoTranslateKit", package: "PlamoTranslateKit"),
                .product(name: "PlamoTranslateCore", package: "PlamoTranslateKit"),
            ]
        ),
        // 環境変数 PLAMO_MODEL（GGUF のパス）が無ければすべてスキップする
        .testTarget(
            name: "EngineKVTests",
            dependencies: [
                .product(name: "PlamoTranslateKit", package: "PlamoTranslateKit"),
                .product(name: "PlamoTranslateCore", package: "PlamoTranslateKit"),
            ]
        ),
    ]
)
