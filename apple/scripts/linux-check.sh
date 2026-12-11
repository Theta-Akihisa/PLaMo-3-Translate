#!/bin/bash
# Linux での開発用チェック（Xcode が無い環境で、ビルドできる部分をすべて確かめる）。
#
#   1. PlamoTranslateKit の Core（PlamoTranslateCore）: swift build + swift test
#   2. apple/LinuxTests（アプリの計算部分 LiveTranslation / ScrollSyncMath とそのテスト）: swift build + swift test
#   3. Apple 専用の Swift ファイル（apple/App/**、PlamoTranslateKit/Sources/PlamoTranslateKit/**）の構文チェック: swiftc -parse
#   4. PLAMO_LLAMA_PREFIX が llama.cpp のインストール先（include/module.modulemap と lib/ がある）を指していれば、
#      エンジン込みの PlamoTranslateKit ターゲットのビルド。無ければ SKIP
#
# 最後に 1 行の集計を出し、どれかが失敗したら 0 以外で終わる。
#
# 環境変数（すべて任意）:
#   PLAMO_LLAMA_PREFIX         llama.cpp のインストール先（例: $HOME/opt/llama）
#   LINUX_CHECK_LOCK           指定するとビルド・テストを `flock <このファイル>` で直列化する（CPU を共有するとき）
#   LINUX_CHECK_BUILD_DIR      ビルド先（既定: 毎回新しい一時ディレクトリ = クリーンビルドなので警告を数え漏らさない）。
#                              指定すると差分ビルドになり速いが、再コンパイルしなかったファイルの警告は数えない
#   LINUX_CHECK_MIN_CORE_TESTS Core のテスト数の下限（既定 55。下回ったら失敗）
#   LINUX_CHECK_WERROR=1       警告が 1 件でもあれば失敗にする
#
# swift / swiftc は PATH から使う（Swift 6.x の Linux ツールチェーン）。
set -uo pipefail

APPLE="$(cd "$(dirname "$0")/.." && pwd)"
KIT="$APPLE/PlamoTranslateKit"
LT="$APPLE/LinuxTests"
MIN_CORE_TESTS="${LINUX_CHECK_MIN_CORE_TESTS:-55}"

if ! command -v swift >/dev/null 2>&1; then
    echo "linux-check: swift が PATH にありません" >&2
    exit 2
fi

if [ -n "${LINUX_CHECK_BUILD_DIR:-}" ]; then
    BUILD_ROOT="$LINUX_CHECK_BUILD_DIR"
    mkdir -p "$BUILD_ROOT"
else
    BUILD_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/linux-check.XXXXXX")"
    # 成功したら全部消す。失敗したらログ（$BUILD_ROOT/logs）だけ残す
    cleanup() {
        if [ "${FAILED:-1}" -eq 0 ]; then rm -rf "$BUILD_ROOT"
        else find "$BUILD_ROOT" -mindepth 1 -maxdepth 1 ! -name logs -exec rm -rf {} +; fi
    }
    trap cleanup EXIT
fi
LOGS="$BUILD_ROOT/logs"
mkdir -p "$LOGS"

run() {   # ビルド・テストのコマンド（LINUX_CHECK_LOCK があれば flock で直列化）
    if [ -n "${LINUX_CHECK_LOCK:-}" ]; then flock "$LINUX_CHECK_LOCK" "$@"; else "$@"; fi
}

FAILED=0
WARNINGS=0
fail() { FAILED=1; echo "  FAIL: $*"; }
show_errors() { grep -E "error:|failed|FAIL" "$1" | sort -u | head -20 | sed 's/^/    /'; echo "    (ログ: $1)"; }

# swift build 出力の警告数・エラー数（同じ診断はファイルの複数回コンパイルで重複して出るので一意にする）
count_diag() { grep -E "^/.*: $2: " "$1" | sort -u | wc -l | tr -d ' '; }

# swift test（XCTest）の集計 "Executed N tests, with [K tests skipped and] F failures" の最後の行から N K F を出す
test_counts() {
    local line
    line="$(grep -E "Executed [0-9]+ tests?, with" "$1" | tail -1)"
    local n k f
    n="$(echo "$line" | sed -E 's/.*Executed ([0-9]+) tests?.*/\1/')"
    k="$(echo "$line" | sed -nE 's/.* ([0-9]+) tests? skipped.*/\1/p')"
    f="$(echo "$line" | sed -E 's/.* ([0-9]+) failures?.*/\1/')"
    echo "${n:-0} ${k:-0} ${f:-0}"
}

# パッケージ 1 つを build + test。結果を変数 RESULT に "名前 tests P/N" の形で残す
check_package() {
    local name="$1" dir="$2" min="$3"
    local bp="$BUILD_ROOT/$name" blog="$LOGS/$name-build.log" tlog="$LOGS/$name-test.log"
    echo "== $name: swift build --build-tests ($dir)"
    local t0=$SECONDS
    run swift build --package-path "$dir" --build-path "$bp" --build-tests >"$blog" 2>&1
    local rc=$?
    local e w
    e="$(count_diag "$blog" error)"; w="$(count_diag "$blog" warning)"
    WARNINGS=$((WARNINGS + w))
    echo "  build: rc=$rc errors=$e warnings=$w ($((SECONDS - t0))s)"
    if [ "$w" -gt 0 ]; then grep -E "^/.*: warning: " "$blog" | sort -u | head -10 | sed 's/^/    /'; fi
    if [ $rc -ne 0 ]; then
        fail "$name のビルド"; show_errors "$blog"
        RESULT="$name build FAIL(errors=$e)"
        return
    fi
    echo "== $name: swift test"
    t0=$SECONDS
    run swift test --package-path "$dir" --build-path "$bp" >"$tlog" 2>&1
    rc=$?
    read -r n k f <<<"$(test_counts "$tlog")"
    local passed=$((n - k - f))
    echo "  test: rc=$rc executed=$n passed=$passed skipped=$k failed=$f ($((SECONDS - t0))s)"
    if [ $rc -ne 0 ] || [ "$f" -ne 0 ] || [ "$n" -eq 0 ]; then
        fail "$name のテスト"; show_errors "$tlog"
    fi
    if [ "$n" -lt "$min" ]; then
        fail "$name のテスト数 $n が下限 $min を下回った"
    fi
    RESULT="$name errors=$e warnings=$w tests $passed/$n (skipped $k)"
}

# 1. Core
check_package core "$KIT" "$MIN_CORE_TESTS"; CORE_RESULT="$RESULT"

# 2. アプリの計算部分（LinuxTests）
check_package app-helpers "$LT" 1; LT_RESULT="$RESULT"

# 3. Apple 専用ファイルの構文チェック
echo "== swiftc -parse（apple/App と PlamoTranslateKit/Sources/PlamoTranslateKit）"
PARSED=0; PARSE_FAILED=0
while IFS= read -r -d '' file; do
    PARSED=$((PARSED + 1))
    if ! out="$(swiftc -parse "$file" 2>&1)" || grep -q "error:" <<<"$out"; then
        PARSE_FAILED=$((PARSE_FAILED + 1))
        fail "構文エラー: ${file#"$APPLE"/}"
        echo "$out" | grep "error:" | head -5 | sed 's/^/    /'
    fi
done < <(find "$APPLE/App" "$KIT/Sources/PlamoTranslateKit" -name '*.swift' -print0 | sort -z)
echo "  parse: $((PARSED - PARSE_FAILED))/$PARSED ok"
if [ "$PARSED" -eq 0 ]; then fail "構文チェックの対象が 0 件"; fi
PARSE_RESULT="parse $((PARSED - PARSE_FAILED))/$PARSED"

# 4. エンジン込みの Kit（llama.cpp があるときだけ）
KIT_RESULT="kit-engine SKIP(PLAMO_LLAMA_PREFIX 未設定)"
if [ -n "${PLAMO_LLAMA_PREFIX:-}" ]; then
    P="$PLAMO_LLAMA_PREFIX"
    if [ ! -f "$P/include/module.modulemap" ] || [ ! -d "$P/lib" ]; then
        KIT_RESULT="kit-engine SKIP($P に include/module.modulemap か lib が無い)"
    else
        echo "== kit-engine: swift build --target PlamoTranslateKit（llama.cpp: $P）"
        blog="$LOGS/kit-engine-build.log"
        t0=$SECONDS
        run swift build --package-path "$KIT" --build-path "$BUILD_ROOT/kit-engine" --target PlamoTranslateKit \
            -Xcc "-I$P/include" -Xswiftc "-I$P/include" \
            -Xlinker "-L$P/lib" -Xlinker -rpath -Xlinker "$P/lib" >"$blog" 2>&1
        rc=$?
        e="$(count_diag "$blog" error)"; w="$(count_diag "$blog" warning)"
        WARNINGS=$((WARNINGS + w))
        echo "  build: rc=$rc errors=$e warnings=$w ($((SECONDS - t0))s)"
        if [ $rc -ne 0 ]; then
            fail "エンジン込みの Kit のビルド"; show_errors "$blog"
            KIT_RESULT="kit-engine FAIL(errors=$e)"
        else
            KIT_RESULT="kit-engine OK(warnings=$w)"
        fi
    fi
fi

if [ "${LINUX_CHECK_WERROR:-0}" = 1 ] && [ "$WARNINGS" -gt 0 ]; then
    fail "警告 $WARNINGS 件（LINUX_CHECK_WERROR=1）"
fi

if [ $FAILED -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
echo "linux-check $STATUS | $CORE_RESULT | $LT_RESULT | $PARSE_RESULT | $KIT_RESULT"
exit $FAILED
