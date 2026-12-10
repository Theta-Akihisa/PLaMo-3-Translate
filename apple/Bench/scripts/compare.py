#!/usr/bin/env python3
"""plamo-bench の結果 JSON を集計・比較する（標準ライブラリのみ）。

  compare.py summary RESULT.json             指標（E1〜E4・ガード）の中央値とパス間のばらつき
  compare.py compare BASE.json NEW.json      基準に対する比、目標・ガードの判定、G2（chrF・長さ比・空・途中切れ）
  compare.py g1 A.json B.json                同じプロンプト列（--replay）の出力の完全一致率
  compare.py track1b BASE.json NEW.json REF.json [R1BASE.json [R2BASE.json]]
                                             トラック 1b の判定（BASE = base3、REF = 改訂前の最終値 final-c、
                                             R1BASE = R1 の基準 base3-r1。省略時は BASE。R2BASE = R2 の基準。省略時は R1BASE）:
                                             目標 R1/R2/E1/E3、改訂目標のガード、文書途中の編集（REF 比 ≤ 1.15）、各ガードと G2。
                                             R2（≤ 0.45）は R2BASE に対する比
  compare.py r2 BASE.json NEW.json [NEW2.json ...]
                                             R2（文書途中の段落の繰り返し編集）の中央値と基準に対する比、系列ごとの値

指標の定義は docs/benchmarks/README.md（トラック 1）。計測パス（warmup でないもの）の中央値を使う。
chrF は sacrebleu の既定（文字 6-gram、beta 2、空白を除く）と同じ定義のコーパス単位の値。
参照訳は apple/Bench/corpus/*.ref.txt（コーパスと同時に作成した人手訳）。
"""
import json
import os
import re
import statistics
import sys
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
CORPUS = os.path.join(HERE, "..", "corpus")

TARGETS = {  # 基準値に対する比の上限（README）
    "E1_prompt_tokens_per_doc": 0.40,
    "E2_doc_seconds": 0.60,
    "E3_ttft_median_k4": 0.35,
    "E4_edit_ttft": 0.30,
}

TARGETS_1B = {  # トラック 1b（base3 に対する比の上限。R1 は R1BASE、R2 は R2BASE に対する比）
    "R1_reedit_ttft": 0.40,
    "R2_mid_reedit_ttft": 0.45,  # 2026-12-10 ユーザーが追加
    "E1_prompt_tokens_per_doc": 0.55,
    "E3_ttft_median_k4": 0.55,
}

REVISED = {  # 改訂目標（トラック 1b ではガード）
    "E1_prompt_tokens_per_doc": 0.75,
    "E2_doc_seconds": 0.93,
    "E3_ttft_median_k4": 0.65,
}

# 1 回目の文書途中の編集の TTFT（改訂前の最終値 final-c に対する比の上限）。2026-12-10 にユーザーの判断で 1.05 → 1.15
# （区切り方 `structure` を既定にしたため。base3 に対する「悪化しない」ガード（≤ 1/0.97）もこれに置き換える）
MID_EDIT_VS_REF = 1.15


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def measured(result):
    return [p for p in result["passes"] if not p["warmup"]]


def gen_tps(requests):
    toks = sum(r["generatedTokens"] - 1 for r in requests if r["generatedTokens"] >= 2)
    secs = sum(r["genSeconds"] for r in requests if r["generatedTokens"] >= 2)
    return toks / secs if secs > 0 else None


def pass_metrics(p):
    # 初期版（繰り返しなし）の結果ファイルも読めるようにする
    for one, many in (("cold", "colds"), ("editEdited", "editEditeds"), ("editOriginal", "editOriginals")):
        if p.get(one) and not p.get(many):
            p[many] = [p[one]]
    docs = p["documents"]
    paras = [r for d in docs for r in d["paragraphs"]]
    m = {
        "E1_prompt_tokens_per_doc": statistics.mean(d["promptTokensDecoded"] for d in docs),
        "E2_doc_seconds": statistics.mean(d["seconds"] for d in docs),
        "E3_ttft_median_k4": statistics.median(r["ttft"] for r in paras if r["index"] >= 3),
        "doc_gen_tps": gen_tps(paras),
        "reused_tokens_per_doc": statistics.mean(d["reusedTokens"] for d in docs),
        "prompt_tokens_per_doc": statistics.mean(d["promptTokens"] for d in docs),
        "ttft_median_all": statistics.median(r["ttft"] for r in paras),
    }
    for d in docs:
        m[f"seconds[{d['id']}]"] = d["seconds"]
        m[f"decoded[{d['id']}]"] = d["promptTokensDecoded"]
    if p.get("editEditeds"):
        # 1 回目（直前が文書の最後の段落）と 2 回目以降（直前が編集前の段落）を含めた中央値
        m["E4_edit_ttft"] = statistics.median(r["ttft"] for r in p["editEditeds"])
        m["E4_edit_decoded"] = p["editEditeds"][0]["promptTokensDecoded"]
        m["edit_original_ttft_first"] = p["editOriginals"][0]["ttft"]
    if p.get("colds"):
        m["cold_ttft"] = statistics.median(r["ttft"] for r in p["colds"])
        m["cold_gen_tps"] = statistics.median(r["genTokensPerSecond"] for r in p["colds"])
    if p.get("repeatedEdits"):
        # 繰り返し編集: 各系列の [0] は原文、[1] は 1 回目の編集。R1 は 2 回目以降の編集の TTFT の中央値
        later = [r for series in p["repeatedEdits"] for r in series[2:]]
        m["R1_reedit_ttft"] = statistics.median(r["ttft"] for r in later)
        m["R1_reedit_decoded"] = statistics.mean(r["promptTokensDecoded"] for r in later)
        m["R1_reedit_reused"] = statistics.mean(r["reusedTokens"] for r in later)
        m["R1_first_edit_ttft"] = statistics.median(series[1]["ttft"] for series in p["repeatedEdits"])
        m["R1_original_ttft"] = statistics.median(series[0]["ttft"] for series in p["repeatedEdits"])
    if p.get("midDocumentReedits"):
        # 文書途中の段落の繰り返し編集: 各系列の edits[0] は文書翻訳の直後の 1 回目の編集。R2 は 2 回目以降の編集の TTFT の中央値
        series = p["midDocumentReedits"]
        later = [r for x in series for r in x["edits"][1:]]
        firsts = [x["edits"][0] for x in series]
        m["R2_mid_reedit_ttft"] = statistics.median(r["ttft"] for r in later)
        m["R2_mid_reedit_decoded"] = statistics.mean(r["promptTokensDecoded"] for r in later)
        m["R2_mid_reedit_reused"] = statistics.mean(r["reusedTokens"] for r in later)
        m["R2_mid_reedit_prompt_tokens"] = statistics.mean(r["promptTokens"] for r in later)
        m["R2_first_edit_ttft"] = statistics.median(r["ttft"] for r in firsts)
        m["R2_first_edit_decoded"] = statistics.mean(r["promptTokensDecoded"] for r in firsts)
        m["R2_first_edit_reused"] = statistics.mean(r["reusedTokens"] for r in firsts)
        for x in series:
            key = f"{x['document']}#{x['paragraph']}"
            m[f"R2_mid_reedit_ttft[{key}]"] = statistics.median(r["ttft"] for r in x["edits"][1:])
            m[f"R2_first_edit_ttft[{key}]"] = x["edits"][0]["ttft"]
            m[f"R2_history_pairs[{key}]"] = x["edits"][0]["historyPairs"]
    if p.get("midEdit"):
        m["mid_edit_first_ttft"] = p["midEdit"]["ttft"]
        m["mid_edit_ttft"] = statistics.median([p["midEdit"]["ttft"]] + [r["ttft"] for r in p.get("midEditRepeats") or []])
        m["mid_edit_seconds"] = p["midEdit"]["seconds"]
        m["mid_edit_decoded"] = p["midEdit"]["promptTokensDecoded"]
    return m


def summary(result):
    per = [pass_metrics(p) for p in measured(result)]
    out = {}
    for k in per[0]:
        vals = [m[k] for m in per if m.get(k) is not None]
        if not vals:
            continue
        med = statistics.median(vals)
        spread = (max(vals) - min(vals)) / med if med else 0.0
        out[k] = {"median": med, "spread": spread, "values": vals}
    if result.get("peakRssAnonKiB"):
        out["peak_rss_anon_mib"] = {"median": result["peakRssAnonKiB"] / 1024, "spread": 0.0, "values": []}
    if result.get("peakRSSKiB"):
        out["peak_rss_mib"] = {"median": result["peakRSSKiB"] / 1024, "spread": 0.0, "values": []}
    return out


# ---- G2 -----------------------------------------------------------------

def paragraphs(text):
    """TextSegmenter と同じく空白のみの行で区切った、空白以外を含む段落。"""
    out, cur = [], []
    for line in re.split(r"\r\n|\r|\n", text):
        if line.strip(" \t　") == "":
            if cur:
                out.append("\n".join(cur))
                cur = []
        else:
            cur.append(line)
    if cur:
        out.append("\n".join(cur))
    return out


def ngrams(s, n):
    s = re.sub(r"\s+", "", s)
    return Counter(s[i:i + n] for i in range(len(s) - n + 1))


def chrf(hyps, refs, order=6, beta=2.0):
    stats = [[0, 0, 0] for _ in range(order)]
    for h, r in zip(hyps, refs):
        for n in range(1, order + 1):
            hc, rc = ngrams(h, n), ngrams(r, n)
            stats[n - 1][0] += sum(hc.values())
            stats[n - 1][1] += sum(rc.values())
            stats[n - 1][2] += sum((hc & rc).values())
    eps, f2, score, eff = 1e-16, beta ** 2, 0.0, 0
    for nh, nr, nm in stats:
        prec = nm / nh if nh > 0 else eps
        rec = nm / nr if nr > 0 else eps
        denom = f2 * prec + rec
        score += (1 + f2) * prec * rec / denom if denom > 0 else eps
        if nh > 0 and nr > 0:
            eff += 1
    return 100 * score / eff if eff else 0.0


def outputs(result):
    """最後の計測パスの文書ごとの出力（段落順）。"""
    p = measured(result)[-1]
    return {d["id"]: [r["output"] for r in d["paragraphs"]] for d in p["documents"]}, p


def references():
    with open(os.path.join(CORPUS, "corpus.json"), encoding="utf-8") as f:
        corpus = json.load(f)
    refs = {}
    for d in corpus["documents"]:
        if d.get("reference"):
            with open(os.path.join(CORPUS, d["reference"]), encoding="utf-8") as f:
                refs[d["id"]] = paragraphs(f.read())
    return refs


def quality(result):
    outs, p = outputs(result)
    refs = references()
    hyps, rs = [], []
    per_doc = {}
    for doc_id, o in outs.items():
        r = refs[doc_id]
        assert len(r) == len(o), f"{doc_id}: {len(o)} outputs vs {len(r)} references"
        per_doc[doc_id] = chrf(o, r)
        hyps += o
        rs += r
    paras = [r for d in p["documents"] for r in d["paragraphs"]]
    return {
        "chrf": chrf(hyps, rs),
        "chrf_per_doc": per_doc,
        "empty": sum(1 for r in paras if not r["output"].strip()),
        "truncated": sum(1 for r in paras if r["truncated"]),
        "paragraphs": len(paras),
    }


# ---- commands -----------------------------------------------------------

def fmt(v):
    return f"{v:.4g}" if isinstance(v, float) else str(v)


def cmd_summary(path):
    r = load(path)
    s = summary(r)
    q = quality(r)
    print(json.dumps({"label": r.get("label"), "config": r.get("config"), "metrics": s, "quality": q},
                     ensure_ascii=False, indent=1))


def compare(base_path, new_path):
    base, new = load(base_path), load(new_path)
    sb, sn = summary(base), summary(new)
    qb, qn = quality(base), quality(new)
    rows = {}
    for k in sb:
        if k in sn and sb[k]["median"]:
            rows[k] = {"base": sb[k]["median"], "new": sn[k]["median"],
                       "ratio": sn[k]["median"] / sb[k]["median"],
                       "spread_base": sb[k]["spread"], "spread_new": sn[k]["spread"]}
    targets = {k: {"ratio": rows[k]["ratio"], "target": t, "met": rows[k]["ratio"] <= t}
               for k, t in TARGETS.items() if k in rows}
    guards = {}
    if "cold_ttft" in rows:
        guards["cold_ttft_speed"] = {"ratio": 1 / rows["cold_ttft"]["ratio"], "min": 0.97,
                                     "ok": 1 / rows["cold_ttft"]["ratio"] >= 0.97}
    if "cold_gen_tps" in rows:
        guards["cold_gen_tps"] = {"ratio": rows["cold_gen_tps"]["ratio"], "min": 0.97,
                                  "ok": rows["cold_gen_tps"]["ratio"] >= 0.97}
    if "doc_gen_tps" in rows:
        guards["doc_gen_tps"] = {"ratio": rows["doc_gen_tps"]["ratio"], "min": 0.97,
                                 "ok": rows["doc_gen_tps"]["ratio"] >= 0.97}
    if "mid_edit_ttft" in rows:
        guards["mid_edit_ttft"] = {"ratio": rows["mid_edit_ttft"]["ratio"], "max": 1.0 / 0.97,
                                   "ok": rows["mid_edit_ttft"]["ratio"] <= 1.0 / 0.97}
    if "peak_rss_anon_mib" in rows:
        guards["peak_rss_anon"] = {"ratio": rows["peak_rss_anon_mib"]["ratio"], "max": 1.05,
                                   "ok": rows["peak_rss_anon_mib"]["ratio"] <= 1.05}
    if "peak_rss_mib" in rows:
        guards["peak_rss"] = {"ratio": rows["peak_rss_mib"]["ratio"], "max": 1.05,
                              "ok": rows["peak_rss_mib"]["ratio"] <= 1.05}
    # G2: 参照訳に対する chrF の低下、空・途中切れ、基準出力との段落ごとの長さ比
    ob, _ = outputs(base)
    on, _ = outputs(new)
    ratios, bad, same, total = [], [], 0, 0
    hb, hn = [], []
    for doc_id in ob:
        for i, (a, b) in enumerate(zip(ob[doc_id], on.get(doc_id, []))):
            total += 1
            same += a == b
            hb.append(a)
            hn.append(b)
            if a:
                ratio = len(b) / len(a)
                ratios.append(ratio)
                if not 0.5 <= ratio <= 2.0:
                    bad.append({"doc": doc_id, "index": i, "ratio": ratio})
    guards["G2_chrf_drop"] = {"base": qb["chrf"], "new": qn["chrf"], "drop": qb["chrf"] - qn["chrf"],
                              "max": 1.0, "ok": qb["chrf"] - qn["chrf"] <= 1.0,
                              "per_doc_base": qb["chrf_per_doc"], "per_doc_new": qn["chrf_per_doc"]}
    guards["G2_empty_truncated"] = {"base": [qb["empty"], qb["truncated"]], "new": [qn["empty"], qn["truncated"]],
                                    "ok": qn["empty"] <= qb["empty"] and qn["truncated"] <= qb["truncated"]}
    guards["G2_length_ratio"] = {"min": min(ratios), "max": max(ratios), "outside": bad, "ok": not bad}
    info = {"identical_outputs": f"{same}/{total}", "chrf_new_vs_base": chrf(hn, hb)}
    return {"base": base.get("label"), "new": new.get("label"), "targets": targets, "guards": guards,
            "metrics": rows, "info": info}


def cmd_compare(base_path, new_path):
    print(json.dumps(compare(base_path, new_path), ensure_ascii=False, indent=1))


def ratio_rows(base_path, new_path, prefix):
    """`prefix` で始まる指標の、基準 `base_path` に対する比（base3 に無い指標を、同じ基準のエンジンで測り直した結果と比べる）。"""
    sb, sn = summary(load(base_path)), summary(load(new_path))
    return {k: {"base": sb[k]["median"], "new": sn[k]["median"], "ratio": sn[k]["median"] / sb[k]["median"],
                "spread_base": sb[k]["spread"], "spread_new": sn[k]["spread"], "base_file": base_path}
            for k in sn if k.startswith(prefix) and k in sb and sb[k]["median"]}


def cmd_track1b(base_path, new_path, ref_path, r1_base_path=None, r2_base_path=None):
    c = compare(base_path, new_path)
    rows = c["metrics"]
    if r1_base_path:
        # R1 は base3 に無い指標なので、同じ基準のエンジンで測り直した結果（base3-r1）に対する比にする
        rows.update(ratio_rows(r1_base_path, new_path, "R1_"))
    if r2_base_path or r1_base_path:
        # R2 も同様（基準は旧エンジン・`--reuse off --history sliding`。省略時は R1 の基準のファイル）
        rows.update(ratio_rows(r2_base_path or r1_base_path, new_path, "R2_"))
    c["targets"] = {k: {"ratio": rows[k]["ratio"], "target": t, "met": rows[k]["ratio"] <= t}
                    for k, t in TARGETS_1B.items() if k in rows}
    for k, t in REVISED.items():
        if k in rows:
            c["guards"]["revised_" + k] = {"ratio": rows[k]["ratio"], "max": t, "ok": rows[k]["ratio"] <= t}
    # 文書途中の編集: トラック 1b では改訂前の最終値（REF）比 ≤ MID_EDIT_VS_REF。compare() の base3 比のガード（≤ 1/0.97）は
    # これに置き換え、参考値として info に残す
    g = c["guards"].pop("mid_edit_ttft", None)
    if g:
        c["info"]["mid_edit_ttft_vs_base3"] = g["ratio"]
    sr, sn = summary(load(ref_path)), summary(load(new_path))
    for k in ("mid_edit_ttft", "mid_edit_first_ttft"):
        if k in sr and k in sn:
            ratio = sn[k]["median"] / sr[k]["median"]
            c["guards"][k + "_vs_ref"] = {"ref": sr[k]["median"], "new": sn[k]["median"], "ratio": ratio,
                                          "max": MID_EDIT_VS_REF, "ok": ratio <= MID_EDIT_VS_REF}
    c["ref"] = load(ref_path).get("label")
    c["all_targets_met"] = all(v["met"] for v in c["targets"].values())
    c["all_guards_ok"] = all(v["ok"] for v in c["guards"].values())
    print(json.dumps(c, ensure_ascii=False, indent=1))


def cmd_r2(base_path, *new_paths):
    """R2 の比較表（基準と各結果の中央値・ばらつき・基準に対する比）。"""
    sb = summary(load(base_path))
    out = {"base": {"file": base_path, "label": load(base_path).get("label")}, "results": []}
    for path in new_paths:
        sn = summary(load(path))
        rows = {}
        for k in sn:
            if k.startswith("R2_"):
                row = {"new": sn[k]["median"], "spread_new": sn[k]["spread"]}
                if k in sb:
                    row["base"] = sb[k]["median"]
                    if sb[k]["median"]:
                        row["ratio"] = sn[k]["median"] / sb[k]["median"]
                rows[k] = row
        out["results"].append({"file": path, "label": load(path).get("label"), "metrics": rows})
    print(json.dumps(out, ensure_ascii=False, indent=1))


def cmd_g1(a_path, b_path):
    a, b = load(a_path), load(b_path)
    ra = [r for d in a["passes"][0]["documents"] for r in d["paragraphs"]]
    rb = [r for d in b["passes"][0]["documents"] for r in d["paragraphs"]]
    assert len(ra) == len(rb), (len(ra), len(rb))
    diff = [i for i, (x, y) in enumerate(zip(ra, rb)) if x["output"] != y["output"]]
    print(json.dumps({"requests": len(ra), "identical": len(ra) - len(diff),
                      "identical_rate": (len(ra) - len(diff)) / len(ra), "ok": (len(ra) - len(diff)) / len(ra) >= 0.99,
                      "differing_indices": diff,
                      "decoded_a": sum(r["promptTokensDecoded"] for r in ra),
                      "decoded_b": sum(r["promptTokensDecoded"] for r in rb),
                      "seconds_a": sum(r["seconds"] for r in ra), "seconds_b": sum(r["seconds"] for r in rb)},
                     indent=1))


if __name__ == "__main__":
    cmd, *args = sys.argv[1:]
    {"summary": cmd_summary, "compare": cmd_compare, "g1": cmd_g1, "track1b": cmd_track1b,
     "r2": cmd_r2}[cmd](*args)
