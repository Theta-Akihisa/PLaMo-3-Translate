import Foundation
import PDFKit
import Vision
import UniformTypeIdentifiers
import PlamoTranslateCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 翻訳用にファイルからテキストを取り出す（.txt / .md / .rtf / .pdf）。
///
/// PDF はページの文字情報を PDFKit で取り出し、行ごとに改行されたテキストを段落に組み直す。
/// 文字情報の無いページ（スキャン PDF）は Vision の文字認識（日本語・英語）で読み取る。
enum FileTextLoader {
    struct Result: Sendable {
        var text: String
        var fileName: String
        /// PDF のページ数（PDF 以外は nil）
        var pageCount: Int?
        /// 文字認識（OCR）で読み取ったページ数
        var ocrPageCount: Int = 0

        var summary: String {
            guard let pages = pageCount else { return "「\(fileName)」を読み込みました" }
            var s = "「\(fileName)」（\(pages) ページ）を読み込みました"
            if ocrPageCount > 0 { s += "。うち \(ocrPageCount) ページは文字認識で読み取りました" }
            return s
        }
    }

    enum LoadError: LocalizedError {
        case unsupported(String)
        case unreadable
        case encrypted
        case empty

        var errorDescription: String? {
            switch self {
            case .unsupported(let ext): return "「.\(ext)」形式には対応していません。テキスト（.txt / .md）、リッチテキスト（.rtf）、PDF を読み込めます。"
            case .unreadable: return "ファイルを読み込めませんでした。"
            case .encrypted: return "パスワードで保護された PDF は読み込めません。"
            case .empty: return "ファイルから文字を取り出せませんでした。"
            }
        }
    }

    /// ファイル選択・ドラッグ＆ドロップで受け付ける形式
    static let supportedTypes: [UTType] = [.pdf, .plainText, .utf8PlainText, .rtf, UTType(filenameExtension: "md") ?? .plainText]

    static let textExtensions: Set<String> = ["txt", "text", "md", "markdown"]

    static func isSupported(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "pdf" || ext == "rtf" || textExtensions.contains(ext)
    }

    /// バックグラウンドで読み込む。`progress` は PDF のページ処理の進み具合（0...1）。
    /// 呼び出し元の Task をキャンセルすると、バックグラウンドの処理もページ単位で止まる。
    static func load(url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Result {
        let work = Task.detached(priority: .userInitiated) { () throws -> Result in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.lowercased()
            let name = url.lastPathComponent
            switch ext {
            case "pdf":
                return try loadPDF(url: url, fileName: name, progress: progress)
            case "rtf":
                let attr = try NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                                  documentAttributes: nil)
                return try nonEmpty(Result(text: normalizeLineEndings(attr.string), fileName: name))
            default:
                guard textExtensions.contains(ext) || ext.isEmpty else { throw LoadError.unsupported(ext) }
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS)
                        ?? String(data: data, encoding: .japaneseEUC) else { throw LoadError.unreadable }
                return try nonEmpty(Result(text: normalizeLineEndings(text), fileName: name))
            }
        }
        // Task.detached は呼び出し元のキャンセルを引き継がないので、明示的に伝える
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// 改行を \n にそろえる（Windows の \r\n・古い Mac の \r・RTF の行区切り U+2028 / 段落区切り U+2029）。
    /// 段落の区切り（空行）の判定・スクロール連動の段落の対応づけを、どの改行でも同じにするため
    static func normalizeLineEndings(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            .replacingOccurrences(of: "\r", with: "\n", options: .literal)
            .replacingOccurrences(of: "\u{2028}", with: "\n", options: .literal)
            .replacingOccurrences(of: "\u{2029}", with: "\n", options: .literal)
    }

    private static func nonEmpty(_ r: Result) throws -> Result {
        guard !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LoadError.empty }
        return r
    }

    // MARK: - PDF

    private static func loadPDF(url: URL, fileName: String, progress: (@Sendable (Double) -> Void)?) throws -> Result {
        guard let doc = PDFDocument(url: url) else { throw LoadError.unreadable }
        if doc.isLocked { throw LoadError.encrypted }
        // ページごとの生テキスト。段落はページをまたぐことがあるので、全ページを読んでからまとめて組み直す
        var pages: [String] = []
        var ocrPages = 0
        for i in 0..<doc.pageCount {
            try Task.checkCancellation()
            guard let page = doc.page(at: i) else { continue }
            var raw = page.string ?? ""
            // 文字情報がほとんど無いページはスキャン画像とみなして文字認識する
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).count < 20, let ocr = recognizeText(on: page), !ocr.isEmpty {
                raw = ocr
                ocrPages += 1
            }
            try Task.checkCancellation()   // 文字認識は 1 ページに数秒かかることがある
            pages.append(raw)
            progress?(Double(i + 1) / Double(max(doc.pageCount, 1)))
        }
        // 段落の組み直しは PlamoTranslateCore の PDFTextReflow（Linux でテスト・計測している）
        let text = PDFTextReflow.paragraphs(fromPages: pages)
        return try nonEmpty(Result(text: text, fileName: fileName,
                                   pageCount: doc.pageCount, ocrPageCount: ocrPages))
    }

    /// 文字認識用に描画するページ画像の長辺の上限（px）
    static let maxOCRLongSide: CGFloat = 4000

    /// Vision でページ画像を文字認識し、上から順に行を並べたテキストを返す
    private static func recognizeText(on page: PDFPage) -> String? {
        var bounds = page.bounds(for: .mediaBox)
        if page.rotation % 180 != 0 { bounds.size = CGSize(width: bounds.height, height: bounds.width) }
        // 長辺がおよそ 2000px 以上になる解像度で描画（小さい文字も認識できるように）。
        // ただし巨大なページでメモリを使い過ぎないよう、長辺は 4000px までにする
        let longSide = max(bounds.width, bounds.height, 1)
        let scale = min(max(2.0, 2000 / longSide), maxOCRLongSide / longSide)
        // thumbnail は画面の倍率（Retina では 2〜3 倍）のビットマップを作るので、その分だけ小さく頼む
        let pixelScale = thumbnailPixelScale(page)
        let size = CGSize(width: bounds.width * scale / pixelScale, height: bounds.height * scale / pixelScale)
        guard let cg = cgImage(page.thumbnail(of: size, for: .mediaBox)) else { return nil }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["ja-JP", "en-US"]
        do {
            try VNImageRequestHandler(cgImage: cg).perform([request])
        } catch {
            return nil
        }
        let lines = (request.results ?? [])
            .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }   // Vision の座標は左下原点
            .compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }

    /// page.thumbnail が実際に描くビットマップの倍率（1 ポイントあたりのピクセル数）
    private static func thumbnailPixelScale(_ page: PDFPage) -> CGFloat {
        let probeSide: CGFloat = 32
        guard let probe = cgImage(page.thumbnail(of: CGSize(width: probeSide, height: probeSide), for: .mediaBox)) else {
            return 1
        }
        // アスペクト比を保って枠に収めるので、長辺で比べる
        return max(1, CGFloat(max(probe.width, probe.height)) / probeSide)
    }

    #if canImport(UIKit)
    private static func cgImage(_ image: UIImage) -> CGImage? { image.cgImage }
    #else
    private static func cgImage(_ image: NSImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
    #endif
}
