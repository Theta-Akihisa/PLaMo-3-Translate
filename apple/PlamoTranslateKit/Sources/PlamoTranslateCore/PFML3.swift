import Foundation

public enum PFML3Error: LocalizedError, Equatable, Sendable {
    case emptyText(field: String)
    case reservedToken(field: String)
    case invalidLanguage(field: String, value: String)
    case formRequiresJapanese

    public var errorDescription: String? {
        switch self {
        case .emptyText(let f): return "\(f)が空です。"
        case .reservedToken(let f): return "\(f)に予約済みトークン（<|plamo:…）を含めることはできません。"
        case .invalidLanguage(let f, let v): return "\(f)の言語コード「\(v)」が不正です（例: en, ja, zh-hans, ja-easy）。"
        case .formRequiresJapanese: return "文体（form）は翻訳先が日本語（ja）のときのみ指定できます。"
        }
    }
}

/// PFML3 プロンプトの組み立て（公式チャットテンプレートと同一出力）。
/// 先頭の `<|plamo:bos|>` は含めない（トークナイズ時に BOS を付加する）。
public enum PFML3 {
    public static let stopStrings = ["<|plamo:tag|>", "<|plamo:bos|>"]

    private static let reserved = "<|plamo:"

    /// 空判定は ASCII 空白（space, tab, CR, LF）のみ（公式テンプレートに合わせる）。
    private static func isBlank(_ s: String) -> Bool {
        for u in s.unicodeScalars where !(u == " " || u == "\t" || u == "\r" || u == "\n") { return false }
        return true
    }

    private static func checkText(_ s: String, _ name: String) throws {
        if isBlank(s) { throw PFML3Error.emptyText(field: name) }
        if s.contains(reserved) { throw PFML3Error.reservedToken(field: name) }
    }

    /// 言語コードを PFML3 での表記に正規化する。やさしい日本語の旧表記 `ja(easy)` は `ja-easy` にする
    /// （公式チャットテンプレート 2026-11-07 版と同じ扱い）。
    public static func normalizeLang(_ v: String) -> String { v == "ja(easy)" ? "ja-easy" : v }

    /// 小文字 2-3 文字、任意で `-` + 4 文字（スクリプトまたは `easy`）。旧表記 `ja(easy)` も受け付ける。
    public static func isValidLangCode(_ v: String) -> Bool {
        if v == "ja(easy)" { return true }
        let parts = v.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count <= 2, let head = parts.first else { return false }
        func lower(_ s: Substring) -> Bool {
            !s.isEmpty && s.utf8.allSatisfy { $0 >= 97 && $0 <= 122 }
        }
        guard lower(head), head.count == 2 || head.count == 3 else { return false }
        if parts.count == 2 { return lower(parts[1]) && parts[1].count == 4 }
        return true
    }

    private static func checkLang(_ v: String, _ name: String) throws {
        try checkText(v, name)
        if !isValidLangCode(v) { throw PFML3Error.invalidLanguage(field: name, value: v) }
    }

    /// すべてのプロンプトの先頭
    private static let datasetHeader = "<|plamo:tag|>dataset<|plamo:msg|>translation"
    private static let contextTag = "<|plamo:tag|>context"
    /// 文脈がある（`context` が空白だけでない）プロンプトの先頭。`buildPrompt` の出力は、文脈があるときだけこれで始まる。
    /// 推論側（`LlamaEngine` の `segments`）は、これで始まるプロンプトの最初の区間を「ヘッダ＋文脈」として扱う
    public static let contextPrefix = datasetHeader + contextTag

    public static func buildPrompt(_ r: TranslationRequest) throws -> String {
        try checkText(r.text, "原文")
        try checkLang(r.targetLang, "翻訳先言語")
        if let s = r.sourceLang { try checkLang(s, "翻訳元言語") }
        let targetLang = normalizeLang(r.targetLang)
        let sourceLang = r.sourceLang.map(normalizeLang)
        if r.form != nil && targetLang != "ja" { throw PFML3Error.formRequiresJapanese }

        var out = datasetHeader

        if let c = r.context, !isBlank(c) {
            try checkText(c, "文脈")
            out += contextTag + "<|plamo:msg|>" + c
        }

        let srcKey = sourceLang.map { "<|plamo:key|>lang<|plamo:val|>" + $0 } ?? ""
        for h in r.history {
            try checkText(h.source, "履歴の原文")
            try checkText(h.translation, "履歴の訳文")
            out += "<|plamo:tag|>input" + srcKey + "<|plamo:msg|>" + h.source
            out += "<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>" + targetLang + "<|plamo:msg|>" + h.translation
        }

        if !r.glossary.isEmpty {
            out += "<|plamo:tag|>glossary"
            for g in r.glossary {
                try checkText(g.source, "用語集の原語")
                try checkText(g.target, "用語集の訳語")
                out += "<|plamo:index|>" + g.source + "<|plamo:item|>" + g.target
            }
        }

        out += "<|plamo:tag|>input" + srcKey + "<|plamo:msg|>" + r.text
        out += "<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>" + targetLang
        if let f = r.form { out += "<|plamo:key|>form<|plamo:val|>" + f.rawValue }
        out += "<|plamo:msg|>"
        return out
    }

    private static let tagToken = "<|plamo:tag|>"

    /// プロンプトを、推論側が KV キャッシュの再利用単位（decode の区切り）として使う区間に分ける。
    /// 連結すると元のプロンプトに戻る（`segments(ofPrompt: p).joined() == p`）。
    ///
    /// 区切りは常に `<|plamo:tag|>` の直前（利用者のテキストは `<|plamo:` を含められず、タグ・key・val・msg は
    /// それぞれ 1 つの特殊トークンなので、区間ごとにトークン化しても全体のトークン化と同じ列になる。
    /// テキストの途中で切るとトークンが文の境目をまたぐので、テキストの中では切らない）。まとめ方:
    /// - 文脈があるとき: 「dataset ＋ context」で 1 区間（文脈が無ければ dataset は次の区間に含める）
    /// - history の 1 組（input ＋ output）ごとに 1 区間
    /// - 最後: 「glossary（あれば）＋ input ＋ 出力ヘッダ」で 1 区間
    ///
    /// 実装は「`context` か `output` のタグで始まる部分の後ろで区間を閉じる」で、上のまとめ方になる。
    /// PFML3 の形でない文字列でも、連結すると元に戻ることだけは保証する（タグが無ければ 1 区間）。
    public static func segments(ofPrompt prompt: String) -> [String] {
        // UTF-8 のバイト列で探す（区切りは ASCII の `<` の直前なので、常に文字の境目になる。
        // Character 単位だと、直前の文字と書記素クラスタを作る場合に一致しないことがある）
        let bytes = Array(prompt.utf8)
        let tag = Array(tagToken.utf8)
        let msg = Array(reserved.utf8)
        func matches(_ pattern: [UInt8], at i: Int) -> Bool {
            i + pattern.count <= bytes.count && bytes[i..<(i + pattern.count)].elementsEqual(pattern)
        }
        // タグの位置（バイトオフセット）
        var tagStarts: [Int] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == tag[0] && matches(tag, at: i) {
                tagStarts.append(i)
                i += tag.count
            } else {
                i += 1
            }
        }
        // 断片 [境目, 次の境目) ごとに、`context` / `output` のタグなら直後で区間を閉じる
        var cuts: [Int] = []
        let bounds = tagStarts + [bytes.count]
        for (k, s) in tagStarts.enumerated() {
            let nameStart = s + tag.count
            var nameEnd = nameStart
            while nameEnd < bounds[k + 1] && !matches(msg, at: nameEnd) { nameEnd += 1 }
            let name = bytes[nameStart..<nameEnd]
            if name.elementsEqual("context".utf8) || name.elementsEqual("output".utf8) {
                cuts.append(bounds[k + 1])
            }
        }
        // 最後の区間の後ろに残る部分（PFML3 の形でない場合）は最後の区間に含める
        if let last = cuts.last, last < bytes.count { cuts[cuts.count - 1] = bytes.count }
        if cuts.last != bytes.count { cuts.append(bytes.count) }
        var segments: [String] = []
        var from = 0
        for c in cuts where c > from {
            segments.append(String(decoding: bytes[from..<c], as: UTF8.self))
            from = c
        }
        return segments.isEmpty ? [prompt] : segments
    }

    /// 生成結果から停止文字列以降を取り除き、前後の空白を trim する。
    public static func cleanOutput(_ s: String) -> String {
        var end = s.endIndex
        for stop in stopStrings {
            if let r = s.range(of: stop), r.lowerBound < end { end = r.lowerBound }
        }
        return String(s[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
