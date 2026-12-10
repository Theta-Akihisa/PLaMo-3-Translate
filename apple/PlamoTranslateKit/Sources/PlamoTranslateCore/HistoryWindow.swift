import Foundation

/// 文書翻訳で、直前の段落の（原文, 訳文）を history として渡すときの窓。
///
/// 追記のみで `capacity` 件まで伸ばし、超えたら直近 `limit` 件まで一度に縮める（ヒステリシス）。
/// 伸びている間は前の段落のプロンプトが次のプロンプトの先頭にそのまま残るので、推論側
/// （`LlamaEngine` の KV キャッシュ再利用）は増えた分だけを decode すればよい。
/// 毎回いちばん古い 1 件を落とす引き窓だと、ヘッダの直後でプロンプトが食い違い、再利用できない。
///
/// `capacity == limit`（`sliding(limit:)`）なら従来の「直前 `limit` 件」の引き窓と同じ。
/// `maxCharacters` を指定すると、合計の文字数（UTF-16、原文＋訳文）がそれを超えた時点でも縮める
/// （長い段落が続くときに history が大きくなりすぎないようにする目安。コンテキストに収まるかの最終判定は
/// `PromptBudget.fitHistory`）。
public struct HistoryWindow: Sendable, Equatable {
    /// 縮めたあとに残す件数（設定の「参照する件数」）。0 以下なら history を使わない
    public let limit: Int
    /// 伸ばす上限の件数（`limit` 以上）
    public let capacity: Int
    /// 合計文字数（UTF-16）の上限。nil なら件数だけで縮める
    public let maxCharacters: Int?
    /// 現在の history（古い順）。次の段落のリクエストにそのまま渡す
    public private(set) var pairs: [HistoryPair] = []
    /// `pairs` の原文＋訳文の合計（UTF-16）
    public private(set) var characters = 0

    /// 既定の伸ばす上限（`limit` の 3 倍）。
    public static func defaultCapacity(limit: Int) -> Int { max(limit, 0) * 3 }
    /// 既定の合計文字数の上限（UTF-16。英語なら約 1,500 トークン、日本語ならそれ以上に相当）。
    public static let defaultMaxCharacters = 6_000

    /// - Parameters:
    ///   - limit: 縮めたあとに残す件数。
    ///   - capacity: 伸ばす上限の件数（既定は `limit` の 3 倍。`limit` 未満を渡すと `limit`）。
    ///   - maxCharacters: 合計文字数の上限（既定 `defaultMaxCharacters`。nil で無効）。
    public init(limit: Int, capacity: Int? = nil, maxCharacters: Int? = HistoryWindow.defaultMaxCharacters) {
        self.limit = max(limit, 0)
        self.capacity = max(capacity ?? Self.defaultCapacity(limit: limit), self.limit)
        self.maxCharacters = maxCharacters
    }

    /// 従来の引き窓（常に直前 `limit` 件。A/B 比較用の「ヒステリシスなし」）。
    public static func sliding(limit: Int) -> HistoryWindow {
        HistoryWindow(limit: limit, capacity: limit, maxCharacters: nil)
    }

    /// 窓が伸び続けているか（縮める設定でない引き窓なら false）。
    public var isHysteretic: Bool { capacity > limit }

    /// 段落の（原文, 訳文）を末尾に加える。上限を超えたら直近 `limit` 件まで一度に縮める。
    public mutating func append(_ pair: HistoryPair) {
        guard limit > 0 else { return }
        pairs.append(pair)
        characters += Self.size(pair)
        let overCount = pairs.count > capacity
        let overSize = maxCharacters.map { characters > $0 } ?? false
        if (overCount || overSize) && pairs.count > limit {
            trim(to: limit)
        }
    }

    /// 直近 `count` 件だけを残す（`count` 以下ならそのまま）。
    public mutating func trim(to count: Int) {
        let keep = max(count, 0)
        guard pairs.count > keep else { return }
        pairs.removeFirst(pairs.count - keep)
        characters = pairs.reduce(0) { $0 + Self.size($1) }
    }

    /// すべて消す。
    public mutating func removeAll() {
        pairs.removeAll()
        characters = 0
    }

    private static func size(_ p: HistoryPair) -> Int { p.source.utf16.count + p.translation.utf16.count }
}
