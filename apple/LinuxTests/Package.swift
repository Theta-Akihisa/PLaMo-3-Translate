// swift-tools-version:5.9
// 開発用（Linux での確認専用）。project.yml には含めない（XcodeGen はこのディレクトリを読まない）。
//
// アプリ（App/Shared）のうち SwiftUI / AppKit / UIKit に依存しない計算部分と、そのテスト（App/Tests）を
// Linux の `swift test` でビルド・実行する。Sources/PlamoTranslateApp と Tests/ の .swift はすべて
// App/ の実ファイルへのシンボリックリンクで、コピーではない（App 側を直せばそのままここで検証される）。
//
// - ヘルパーのモジュール名は Xcode のアプリと同じ `PlamoTranslateApp` にして、
//   テストの `@testable import PlamoTranslateApp` を変更せずにコンパイルする。
// - Linux には CoreGraphics が無い（CGFloat などは Foundation にある）ので、`import CoreGraphics` を
//   Foundation の再エクスポートで満たす小さな代替モジュール（Sources/CoreGraphics）を Linux のときだけ定義する
//   （macOS でこのパッケージを開いても本物の CoreGraphics を隠さない）。
// - Swift の言語モードはアプリ（project.yml の SWIFT_VERSION 5.0）に合わせて 5。
//
// 実行: apple/scripts/linux-check.sh（または `cd apple/LinuxTests && swift test`）
import PackageDescription

#if os(Linux)
let shimTargets: [Target] = [.target(name: "CoreGraphics", path: "Sources/CoreGraphics")]
let shimDependencies: [Target.Dependency] = ["CoreGraphics"]
#else
let shimTargets: [Target] = []
let shimDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: "PlamoTranslateLinuxTests",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "PlamoTranslateKit", path: "../PlamoTranslateKit"),
    ],
    targets: shimTargets + [
        .target(
            name: "PlamoTranslateApp",
            dependencies: [
                .product(name: "PlamoTranslateCore", package: "PlamoTranslateKit"),
            ] + shimDependencies,
            path: "Sources/PlamoTranslateApp"
        ),
        .testTarget(
            name: "PlamoTranslateAppTests",
            dependencies: [
                "PlamoTranslateApp",
                .product(name: "PlamoTranslateCore", package: "PlamoTranslateKit"),
            ] + shimDependencies,
            path: "Tests/PlamoTranslateAppTests"
        ),
    ]
)
