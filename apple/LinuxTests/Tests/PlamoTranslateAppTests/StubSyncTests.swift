import XCTest

// Linux 用の代替（Sources/PlamoTranslateApp/Stubs）が、App/ の実ファイルと同じ本文のままかを確かめる。
// （このファイルだけは LinuxTests 専用で、App/Tests へのリンクではない）
final class StubSyncTests: XCTestCase {
    /// apple/ ディレクトリ（このファイルは apple/LinuxTests/Tests/PlamoTranslateAppTests/ にある）
    private let appleDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// `signature` を含む行から、同じ字下げの閉じ括弧の行までを返す（前後の空白は除く）
    private func functionBody(in relativePath: String, signature: String) throws -> [String] {
        let text = try String(contentsOf: appleDir.appendingPathComponent(relativePath), encoding: .utf8)
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains(signature) }) else {
            XCTFail("\(relativePath) に \(signature) が見つからない")
            return []
        }
        let indent = lines[start].prefix { $0 == " " }
        guard let end = lines[start...].firstIndex(where: { $0 == indent + "}" }) else {
            XCTFail("\(relativePath) の \(signature) の終わりが見つからない")
            return []
        }
        return lines[start...end].map { $0.trimmingCharacters(in: .whitespaces) }
    }

    func testNormalizeLineEndingsMatchesApp() throws {
        let signature = "static func normalizeLineEndings(_ s: String) -> String {"
        let real = try functionBody(in: "App/Shared/FileTextLoader.swift", signature: signature)
        let stub = try functionBody(in: "LinuxTests/Sources/PlamoTranslateApp/Stubs/FileTextLoaderStub.swift",
                                    signature: signature)
        XCTAssertFalse(real.isEmpty)
        XCTAssertEqual(stub, real, "FileTextLoaderStub.swift を App/Shared/FileTextLoader.swift と同じ本文に直すこと")
    }
}
