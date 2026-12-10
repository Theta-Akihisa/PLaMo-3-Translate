import Foundation

// App/Shared/FileTextLoader.swift は PDFKit / Vision / UniformTypeIdentifiers を使うので Linux ではコンパイルできない。
// App/Tests/ScrollSyncTests.swift が使う `FileTextLoader.normalizeLineEndings` だけを、ここに同じ本文で置く。
// 本文が実ファイルとずれていないことは Tests/PlamoTranslateAppTests/StubSyncTests.swift が毎回確かめる
// （実ファイル側を変えたら、ここも同じに直す）。
enum FileTextLoader {
    /// 改行を \n にそろえる（Windows の \r\n・古い Mac の \r・RTF の行区切り U+2028 / 段落区切り U+2029）。
    /// 段落の区切り（空行）の判定・スクロール連動の段落の対応づけを、どの改行でも同じにするため
    static func normalizeLineEndings(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            .replacingOccurrences(of: "\r", with: "\n", options: .literal)
            .replacingOccurrences(of: "\u{2028}", with: "\n", options: .literal)
            .replacingOccurrences(of: "\u{2029}", with: "\n", options: .literal)
    }
}
