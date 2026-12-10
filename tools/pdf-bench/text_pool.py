"""Original text used to build the synthetic PDF corpus (written for this benchmark).

The sentences deliberately contain the tokens that trip up line-based paragraph
reflow when they land at the start or end of a wrapped line: years ("2019."),
percentages ("10 percent"), inline enumerations ("(1)"), citations ("[2]"),
spaced dashes (" - "), hyphenated compounds ("well-known"), numbers, quotes.

The pools are split in two halves (even / odd index) so that the dev and the
held-out test documents use different sentences.
"""

EN_SENTENCES = [
    "The translation engine runs entirely on the device, so no text leaves the computer.",
    "Each paragraph is sent to the model together with the previous paragraph as context.",
    "The first prototype was built over a long weekend in 2019.",
    "About 10 percent of the requests in the trace were longer than two thousand tokens.",
    "We measured three things: (1) the time to the first token, (2) the total time, and (3) the peak memory.",
    "This behaviour is well-known to anyone who has copied text out of a PDF viewer.",
    "As noted in an earlier report [2], line breaks inside a sentence confuse the model.",
    "The cache - which holds the key and value tensors - is reused between requests.",
    "Short documents finish in well under a second on a recent laptop.",
    "The team released the first public build in March 2024.",
    "A state-of-the-art model is not useful if it cannot run on the hardware people own.",
    "12 of the 40 benchmark runs were repeated because the machine was busy.",
    "Long-term support for older operating systems was dropped in the second release.",
    "The scheduler gives priority to the paragraph that is currently visible on the screen.",
    "Glossary entries are matched case-insensitively before the prompt is built.",
    "If the input is empty, the translator returns immediately without loading the model.",
    "Users can drag a file onto the window or open it from the menu.",
    "The low-latency mode trades a little quality for a much faster first response.",
    "Every result in this section is the median of five runs on the same machine.",
    "The open-source runtime was pinned to a single release to keep the numbers comparable.",
    "Errors are reported in the language of the user interface, not in the language of the document.",
    "In practice, most paragraphs in technical documents are between 40 and 120 words long.",
    "The prompt format is documented in the shared folder of the repository.",
    "A follow-up study looked at documents with many tables and figures.",
    "Scanned pages are recognised with the system OCR engine before they are translated.",
    "The output is streamed token by token, so the user sees the beginning of the translation early.",
    "Memory use grows with the context length, roughly 1.5 GB for the default setting.",
    "Sentences that end a page are a common source of broken paragraphs.",
    "The evaluation set was frozen in 2023.",
    "Running headers and page numbers should never be translated as if they were body text.",
    "A real-time preview updates the translation while the user is still typing.",
    "The quality of the result depends far more on the input text than on the decoding settings.",
    "We repeated the experiment with a smaller model and saw the same pattern.",
    "Two thirds of the failures were caused by a single heading that was merged into a paragraph.",
    "The figures in this note were drawn from the logs of the nightly build.",
    "Only 3 of the 25 documents used a two-column layout.",
    "The tokenizer splits rare words into several pieces, which makes them more expensive.",
    "As described in [4], the context window is shared between the prompt and the output.",
    "Self-hosted deployments can change the default limits in the settings file.",
    "The second version reduced the time to the first token by almost half.",
    "Line breaks that fall inside a word are marked with a hyphen at the end of the line.",
    "An empty line between paragraphs is the most reliable signal, but PDF text rarely has one.",
    "The worst case was a contract with numbered clauses on every line.",
    "Most readers never notice the difference between a soft and a hard hyphen.",
    "The interface keeps the original and the translation side by side.",
    "This approach - simple as it is - removed most of the visible errors.",
    "Some PDF files contain no text at all, only images of the pages.",
    "A high-quality translation of a broken paragraph is still a broken paragraph.",
    "The import step normalises all line endings before anything else happens.",
    "Each test document was checked by hand after it was generated.",
    "The numbers below were collected between January and June 2022.",
    "Translation of a twenty-page report takes a few minutes on a laptop without a GPU.",
    "When the model is unloaded, the memory is returned to the system immediately.",
    "The user can cancel a long translation at any time.",
    "Batch processing is useful for archives, but interactive use is far more common.",
    "The reviewers asked for a clearer description of the method in section 3.",
    "Figures and tables are kept in their original position in the output.",
    "A paragraph that spans two pages must be joined before it is translated.",
    "The first line of a list item often starts with a bullet or a number.",
    "In the second experiment, the error rate fell from 8 percent to 2 percent.",
    "Abbreviations such as e.g. and i.e. are not treated as the end of a sentence.",
    "The same rules apply to footnotes, captions and other short blocks of text.",
    "Older documents often use two spaces after a full stop.",
    "The model was trained on a mixture of Japanese and English text.",
    "One of the reviewers pointed out that page numbers were translated as years.",
    "The installer is about 40 MB, and the model is downloaded on first use.",
    "Some layouts put the page number at the top of the page instead of the bottom.",
    "A well-designed default saves more time than any number of options.",
    "The cost of a wrong split is a sentence that is translated in two halves.",
    "We did not observe any difference between the two machines.",
    "The appendix lists every document in the corpus with its layout and length.",
    "Short lines at the end of a paragraph are easy to detect in justified text.",
    "Ragged-right text makes the length of a line a much weaker signal.",
    "The library was rewritten in 2021 to support streaming output.",
    "Readers expect the translation of a heading to look like a heading.",
    "The final release candidate passed all 55 unit tests on the first try.",
    "Data were collected from 1,200 sessions over a period of six weeks.",
    "Cross-page paragraphs were joined correctly in every case we checked.",
    "In short, the simplest rule that works is usually the best one.",
    "The build server compiles the application for both desktop and mobile targets.",
]

EN_HEADINGS = [
    "Introduction", "Background", "Method", "Results", "Discussion", "Related Work",
    "Limitations", "Conclusion", "Setup", "Evaluation", "Design", "Future Work",
    "Data Collection", "Error Analysis", "Implementation Notes", "Overview",
]

EN_LIST_ITEMS = [
    "Remove running headers and footers before joining lines",
    "Keep the hyphen in compound words such as long-term and real-time",
    "Treat a line that starts with a bullet as the start of a new item",
    "Join a paragraph that continues on the next page",
    "Report the number of pages that were recognised with OCR",
    "Do not drop numbers such as 2024 that belong to the text",
    "Split the document into paragraphs before it is translated",
    "Show the progress of long imports to the user",
    "Cache the translation of paragraphs that did not change",
    "Use the previous paragraph as context for the next one",
    "Never send the document to a remote server",
    "Measure every change against the same corpus",
]

EN_LONG_ITEMS = [
    "Lines that end with a hyphen are joined without a space when the hyphen was only inserted to break a long word across two lines.",
    "Headings are short, rarely end with a full stop, and are often numbered, which makes them easy to recognise in most documents.",
    "A list item that wraps onto a second line must stay one paragraph, otherwise its second half is translated without any context.",
    "Footnotes at the bottom of a page interrupt the paragraph that continues on the next page and must be moved out of the way.",
]

EN_REFERENCES = [
    "A. Tanaka and B. Lee. Streaming inference on consumer hardware. Workshop on Efficient Systems, 2022.",
    "C. Moreau. A practical guide to PDF text extraction. Technical report, 2020.",
    "D. Okafor, E. Silva and F. Novak. Measuring segmentation errors in document translation. 2023.",
    "G. Yamamoto. Context windows and their discontents. Journal of Applied Language Tools, 2021.",
    "H. Berg. Line breaking for proportional fonts revisited. 2019.",
    "I. Kowalski and J. Park. On-device translation without a network connection. 2024.",
]

EN_CAPTIONS = [
    "Figure {n}: Time to the first token for each document in the corpus.",
    "Figure {n}. Memory use during a long translation, sampled once per second.",
    "Table {n}: Results on the development set (median of five runs).",
    "Fig. {n} Layout of the import pipeline from file to translated paragraphs.",
    "Table {n}. Number of paragraphs per document and per layout.",
]

EN_FOOTNOTES = [
    "The machine was otherwise idle during all measurements.",
    "This number excludes the time needed to download the model.",
    "We use the word paragraph for any block of text separated by vertical space.",
    "The same documents are used in all experiments in this note.",
    "Earlier builds used a different tokenizer and are not comparable.",
    "All times are wall-clock times measured on the same laptop.",
]

EN_TITLES = [
    "Paragraph Recovery for On-Device Translation",
    "Notes on Importing PDF Documents",
    "A Small Study of Line Breaks",
    "Measuring Document Translation Latency",
    "Design Notes for the Import Pipeline",
    "Annual Engineering Review",
    "Field Report on Scanned Documents",
    "Lessons from the Second Release",
]

JA_SENTENCES = [
    "翻訳はすべて端末の中で行われ、文書が外部に送信されることはありません。",
    "段落ごとに翻訳し、直前の段落を文脈としてモデルに渡します。",
    "最初の試作版は2019年の秋に作られました。",
    "PDF から取り出した文章は、行ごとに改行されているのが普通です。",
    "段落の切れ目を誤ると、一つの文が二つに分かれたまま翻訳されてしまいます。",
    "見出しやページ番号を本文と同じように翻訳すると、読みにくい訳文になります。",
    "この方式は単純ですが、目に見える誤りの大半を取り除くことができました。",
    "計測にはノートパソコンを使い、ほかのアプリはすべて終了させました。",
    "全体の約10パーセントの段落がページをまたいでいました。",
    "ページの下にある脚注は、次のページに続く段落の途中に割り込みます。",
    "用語集に登録した語は、プロンプトを組み立てる前に照合されます。",
    "長い文書でも、最初の段落の訳はすぐに表示されます。",
    "モデルの読み込みには数秒かかりますが、二回目以降は待ち時間がほとんどありません。",
    "日本語の段落は、行頭を一文字分下げて書き始めることが多くあります。",
    "句点で終わる短い行は、段落の最後の行である可能性が高いと言えます。",
    "ただし、行の長さだけで判断すると、文の途中で段落を切ってしまうことがあります。",
    "スキャンした PDF は、文字認識を使って読み取ります。",
    "表や図の説明文は、本文とは別の段落として扱います。",
    "利用者は、原文と訳文を左右に並べて確認できます。",
    "翻訳の途中でいつでも取り消すことができます。",
    "メモリの使用量は、文脈の長さにほぼ比例して増えます。",
    "2023年に評価用の文書を固定し、それ以降は同じ文書で比べています。",
    "箇条書きの各項目は、一つの段落として翻訳されます。",
    "見出しには番号が付いているものと、付いていないものがあります。",
    "同じ文書を二回翻訳すると、二回目は保存しておいた訳文が使われます。",
    "この節で示す数値は、五回の計測の中央値です。",
    "古い文書では、全角の空白で字下げをしていることがよくあります。",
    "英語の単語が行末に来た場合は、次の行との間に空白を入れる必要があります。",
    "行の途中で改行された文は、つなげてから翻訳しなければなりません。",
    "柱やページ番号は、どのページにも同じ位置に現れます。",
    "大きな文書では、読み込みの進み具合を画面に表示します。",
    "評価には、開発用とは別の確認用の文書を使いました。",
    "誤った連結は、誤った分割よりも見つけにくい誤りです。",
    "取り込んだ文書は、段落ごとに空行で区切って表示されます。",
    "設定画面から、翻訳先の言語や文体を選ぶことができます。",
    "多くの技術文書では、一つの段落はおよそ三文から六文で構成されています。",
    "利用者からの報告で、年号がページ番号と誤って削除される問題が見つかりました。",
    "右端がそろっていない文書では、行の長さはあまり当てになりません。",
    "このような規則は、実際の文書で一つずつ確かめる必要があります。",
    "最終版では、すべての単体テストが一度で通りました。",
    "処理の時間は、文書の長さとほぼ比例していました。",
    "図の番号と説明文は、図のすぐ下に置かれます。",
    "注記は本文より小さな文字で、ページの下部に印刷されます。",
    "誤りの多くは、ページの境目で起きていました。",
    "日本語と英語が混在した文書でも、同じ規則で段落を組み直します。",
    "次の節では、計測の方法を詳しく説明します。",
    "文書の最後には、参考文献の一覧を付けました。",
    "読み込んだ文書は、翻訳する前に編集することもできます。",
    "改行の位置は、文字の大きさや用紙の幅によって変わります。",
    "結果として、段落の切れ目の誤りは大きく減りました。",
    "ここで述べた方法は、ほかの言語の文書にも使えます。",
    "今回の改善で、ページをまたぐ段落も正しく扱えるようになりました。",
    "なお、二段組の文書は今回の評価の対象外としました。",
    "一方で、箇条書きの途中で改行された行を新しい項目と見なす誤りが残りました。",
    "この問題は、2024年のリリースで修正されました。",
    "それぞれの文書は、生成した後に目で見て確認しました。",
    "「段落」という言葉は、空白で区切られた文章のまとまりを指します。",
    "文字認識の結果には、行の順序が入れ替わるなどの誤りが含まれることがあります。",
    "このため、文書の種類ごとに結果を分けて報告します。",
    "最後に、今後の課題をまとめます。",
]

JA_MIXED_SENTENCES = [
    "PLaMo 3 Translate は llama.cpp を使って Apple Silicon の Mac 上で動作します。",
    "GGUF 形式のモデルファイルは、初回の起動時に Hugging Face からダウンロードされます。",
    "Swift Package Manager でビルドする場合は、PlamoTranslateKit を依存関係に追加します。",
    "最大コンテキスト長は 8192 トークンで、通常の文書であれば十分な長さです。",
    "PDFKit の page.string は、行ごとに改行されたテキストを返します。",
    "Metal を使うと、CPU だけで実行する場合に比べて数倍速く翻訳できます。",
    "KV cache を再利用することで、二つ目以降の段落の待ち時間を短くしています。",
    "Vision framework の文字認識は、日本語と英語の両方に対応しています。",
    "ローカル API は localhost の 52890 番ポートで待ち受けます。",
    "macOS の Services メニューからも、選択した文章を翻訳できます。",
    "テストは XCTest で書かれており、Linux 上でも swift test で実行できます。",
    "temperature は 0 に固定し、greedy decoding で出力を決めています。",
    "Release ビルドでは、ログの出力を最小限に抑えています。",
    "Quick Translate のウィンドウは、どのアプリの上にも表示されます。",
    "JSON 形式の設定ファイルを読み込むと、用語集をまとめて登録できます。",
    "Unicode の正規化は NFC に統一してから処理しています。",
    "iPhone と iPad では、共有シートから PDF を開くことができます。",
    "Q4_K_M 量子化のモデルは、およそ 0.6 GB のメモリで動作します。",
    "App Store で配布する版では、Sandbox の制限に合わせてファイルを扱います。",
    "開発中の版は TestFlight で配布し、利用者から意見を集めました。",
]

JA_HEADINGS_NUM = ["はじめに", "背景", "方法", "結果", "考察", "関連研究", "まとめ", "評価", "設計", "今後の課題"]
JA_HEADINGS_PLAIN = ["概要", "利用方法", "計測の条件", "既知の問題", "謝辞", "付録", "おわりに", "前提"]

JA_LIST_ITEMS = [
    "ページをまたぐ段落をつなげる",
    "柱とページ番号を取り除く",
    "見出しを本文から分ける",
    "箇条書きの項目を一つずつ段落にする",
    "全角の字下げを段落の始まりとして使う",
    "英単語の前後の空白を保つ",
    "表の数値を削除しない",
    "脚注を本文の途中に割り込ませない",
    "文字認識したページも同じ規則で処理する",
    "変更のたびに同じ文書で計測する",
]

JA_LONG_ITEMS = [
    "行末で改行された箇条書きの二行目を、新しい項目として扱わないようにします。これは右端がそろった文書でよく起きる誤りです。",
    "ページ番号だけの行は削除しますが、本文中の年号や表の数値は残します。区別にはページの上端と下端の位置を使います。",
    "英語の単語が行をまたいだ場合は、間に空白を入れてつなぎます。日本語どうしの場合は空白を入れません。",
]

JA_CAPTIONS = [
    "図{n} 文書ごとの最初のトークンまでの時間",
    "表{n} 開発用データでの結果（五回の中央値）",
    "図{n}：取り込み処理の流れ",
]

JA_FOOTNOTES = [
    "計測中はほかのアプリをすべて終了させた。",
    "モデルのダウンロードにかかる時間は含まない。",
    "本稿では、空白で区切られた文章のまとまりを段落と呼ぶ。",
]

JA_TITLES = [
    "端末内翻訳のための段落の復元",
    "PDF 文書の取り込みに関する覚え書き",
    "PLaMo 翻訳アプリ 開発ガイド",
    "行の折り返しに関する小さな調査",
    "技術報告 文書翻訳の待ち時間の計測",
]


def half(pool, which):
    """Split a pool: which=0 -> even indices (dev), which=1 -> odd indices (test)."""
    return [s for i, s in enumerate(pool) if i % 2 == which]
