import Foundation

/// 文書翻訳で、直前の段落の（原文, 訳文）を history として渡すときの窓。
///
/// 追記のみで `capacity` 件まで伸ばし、超えたら直近 `keep` 件まで一度に縮める（ヒステリシス）。
/// 伸びている間は前の段落のプロンプトが次のプロンプトの先頭にそのまま残るので、推論側
/// （`LlamaEngine` の KV キャッシュ再利用）は増えた分だけを decode すればよい。
/// 毎回いちばん古い 1 件を落とす引き窓（`keep == capacity`）だと、ヘッダの直後でプロンプトが食い違い、再利用できない。
///
/// - `sliding(limit:)`: 従来の「直前 `limit` 件」（`keep == capacity == limit`）。
/// - `document(limit:)`: `Translator.translateDocument` の既定。1 件から `limit` 件まで伸ばし、超えたら直近 1 件に縮める
///   （history は最大 `limit` 件のまま。件数を増やすと生成が遅くなり、文書途中の編集も遅くなるため、上限は変えない）。
///
/// `maxCharacters` を指定すると、合計の文字数（UTF-16、原文＋訳文）がそれを超えた時点でも縮める
/// （コンテキストに収まるかの最終判定は `PromptBudget.fitHistory`）。
public struct HistoryWindow: Sendable, Equatable {
    /// 縮めたあとに残す件数（`capacity` 以下）
    public let keep: Int
    /// 伸ばす上限の件数。0 以下なら history を使わない
    public let capacity: Int
    /// 合計文字数（UTF-16）の上限。nil なら件数だけで縮める
    public let maxCharacters: Int?
    /// 現在の history（古い順）。次の段落のリクエストにそのまま渡す
    public private(set) var pairs: [HistoryPair] = []
    /// `pairs` の原文＋訳文の合計（UTF-16）
    public private(set) var characters = 0

    /// - Parameters:
    ///   - keep: 縮めたあとに残す件数（0 以上 `capacity` 以下に丸める）。
    ///   - capacity: 伸ばす上限の件数。
    ///   - maxCharacters: 合計文字数の上限（nil で無効）。
    public init(keep: Int, capacity: Int, maxCharacters: Int? = nil) {
        self.capacity = max(capacity, 0)
        self.keep = min(max(keep, 0), self.capacity)
        self.maxCharacters = maxCharacters
    }

    /// 従来の引き窓（常に直前 `limit` 件）。
    public static func sliding(limit: Int) -> HistoryWindow {
        HistoryWindow(keep: limit, capacity: limit)
    }

    /// 文書翻訳の既定: 1 件から `limit` 件まで追記で伸ばし、超えたら直近 1 件に縮める。
    public static func document(limit: Int) -> HistoryWindow {
        HistoryWindow(keep: 1, capacity: limit)
    }

    /// 伸び縮みする窓か（引き窓なら false）。
    public var isHysteretic: Bool { capacity > keep }

    /// 段落の（原文, 訳文）を末尾に加える。上限を超えたら直近 `keep` 件まで一度に縮める。
    public mutating func append(_ pair: HistoryPair) {
        guard capacity > 0 else { return }
        pairs.append(pair)
        characters += Self.size(pair)
        let overCount = pairs.count > capacity
        let overSize = maxCharacters.map { characters > $0 } ?? false
        if (overCount || overSize) && pairs.count > keep {
            trim(to: keep)
        }
    }

    /// 直近 `count` 件だけを残す（`count` 以下ならそのまま）。
    public mutating func trim(to count: Int) {
        let n = max(count, 0)
        guard pairs.count > n else { return }
        pairs.removeFirst(pairs.count - n)
        characters = pairs.reduce(0) { $0 + Self.size($1) }
    }

    /// すべて消す。
    public mutating func removeAll() {
        pairs.removeAll()
        characters = 0
    }

    private static func size(_ p: HistoryPair) -> Int { p.source.utf16.count + p.translation.utf16.count }
}
