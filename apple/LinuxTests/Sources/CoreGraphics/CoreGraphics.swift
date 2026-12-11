// Linux 専用の代替モジュール（Package.swift の説明を参照）。
// swift-corelibs-foundation が CGFloat / CGPoint / CGSize / CGRect を提供するので、それを再エクスポートするだけ。
// Apple のプラットフォームでは Package.swift がこのターゲットを定義しない（本物の CoreGraphics を使う）。
@_exported import Foundation
