#!/usr/bin/env python3
"""PDF paragraph-reflow benchmark (proxy for PDFKit).

Pipeline per document:
  corpus.py (HTML + gold) -> render.js (Chromium PDF) -> pdftotext (per page)
  -> real Swift PDFTextReflow (runner/main.swift + the Core source file) -> metrics

Extraction modes (`--mode`):
  raw           TARGET. `pdftotext -raw`, split at form feeds, blank lines removed. This
                approximates PDFKit `PDFPage.string` (content-stream order, no blank lines,
                no indentation). A literal U+3000 indent is restored at the start of a
                paragraph whose source had one: the glyph is in the PDF (its ToUnicode maps
                to U+3000, which PDFKit keeps) but poppler drops it as whitespace.
  raw-noindent  Same as raw without the U+3000 restoration.
  default       `pdftotext` default (reading-order) mode, blank lines kept. Reported only.
In every mode U+2010 (the hyphen Chromium draws for automatic hyphenation) is mapped to
"-", the character most PDF producers (TeX, Word) emit, so the reflow cannot cheat.

Results are a PROXY: real PDFKit output can differ (header/footer position, spacing).

Usage:
  python3 bench.py [--set dev|test|all] [--mode raw|raw-noindent|default|all]
                   [--label NAME] [--out FILE.json] [--dump DIR] [--render]
"""
import argparse
import json
import os
import re
import subprocess
import sys
from collections import Counter, defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
CORE_FILE = os.path.join(REPO, "apple", "PlamoTranslateKit", "Sources", "PlamoTranslateCore", "PDFTextReflow.swift")
GOLD_FILE = os.path.join(HERE, "gold.json")

CJK = "　-ヿ㐀-䶿一-鿿豈-﫿＀-￯"
CJK_SPACE = re.compile(rf"(?<=[{CJK}]) | (?=[{CJK}])")
WS = re.compile(r"\s+")


def norm(s):
    """Whitespace-normalised text: runs of whitespace -> one space, and no space next to
    a CJK character (whether a space existed at a line break between a Latin word and a
    Japanese word is not recoverable from PDF text and does not matter for translation)."""
    s = s.replace("‐", "-")
    s = WS.sub(" ", s).strip()
    return CJK_SPACE.sub("", s)


def key(s):
    return "".join(s.replace("‐", "-").split())


def levenshtein(a, b):
    """Bit-parallel edit distance (Myers/Hyyro) using Python big ints."""
    if len(a) < len(b):
        a, b = b, a
    if not b:
        return len(a)
    m = len(b)
    peq = defaultdict(int)
    for i, c in enumerate(b):
        peq[c] |= 1 << i
    mask = (1 << m) - 1
    high = 1 << (m - 1)
    pv, mv, score = mask, 0, m
    for c in a:
        eq = peq.get(c, 0)
        xv = eq | mv
        xh = (((eq & pv) + pv) ^ pv) | eq
        ph = mv | (~(xh | pv) & mask)
        mh = pv & xh
        if ph & high:
            score += 1
        elif mh & high:
            score -= 1
        ph = ((ph << 1) | 1) & mask
        mh = (mh << 1) & mask
        pv = mh | (~(xv | ph) & mask)
        mv = ph & xv
    return score


# --- corpus / extraction ---------------------------------------------------------

def sh(cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


def prepare(work, render):
    cdir = os.path.join(work, "corpus")
    sh([sys.executable, os.path.join(HERE, "corpus.py"), "--out", cdir, "--gold", os.path.join(work, "gold.json")])
    with open(os.path.join(work, "gold.json"), encoding="utf-8") as f:
        fresh = json.load(f)
    with open(GOLD_FILE, encoding="utf-8") as f:
        committed = json.load(f)
    if fresh != committed:
        sys.exit("gold.json differs from the generator output; run `python3 corpus.py --gold gold.json` and review")
    with open(os.path.join(cdir, "corpus.json"), encoding="utf-8") as f:
        docs = json.load(f)
    if render or any(not os.path.exists(os.path.join(cdir, d["id"] + ".pdf")) for d in docs):
        sh(["node", os.path.join(HERE, "render.js"), cdir])
    for d in docs:
        if d["manual_pages"]:
            n = pdf_pages(os.path.join(cdir, d["id"] + ".pdf"))
            if n != d["manual_pages"]:
                sys.exit(f"{d['id']}: expected {d['manual_pages']} pages, got {n}")
    return cdir, docs


def pdf_pages(path):
    out = subprocess.run(["pdfinfo", path], capture_output=True, text=True, check=True).stdout
    return int(re.search(r"^Pages:\s+(\d+)", out, re.M).group(1))


def extract(pdf, mode):
    args = ["pdftotext", "-enc", "UTF-8"] + (["-raw"] if mode.startswith("raw") else []) + [pdf, "-"]
    text = subprocess.run(args, capture_output=True, text=True, check=True).stdout
    pages = text.split("\f")
    if pages and not pages[-1].strip():
        pages = pages[:-1]
    out = []
    for p in pages:
        lines = [ln.replace("‐", "-").rstrip() for ln in p.split("\n")]
        if mode.startswith("raw"):
            lines = [ln for ln in lines if ln.strip()]
        out.append(lines)
    return out


class Stream:
    """Non-whitespace character stream with a label per character, for locating lines."""

    def __init__(self, texts):
        self.chars, self.label, self.offset = [], [], []
        for i, t in enumerate(texts):
            k = key(t)
            self.chars.append(k)
            self.label += [i] * len(k)
            self.offset += list(range(len(k)))
        self.s = "".join(self.chars)
        self.used = bytearray(len(self.s))
        self.cursor = 0

    def find(self, line_key):
        variants = [line_key]
        if line_key.endswith("-") and len(line_key) > 1:
            variants.append(line_key[:-1])
        for v in variants:
            if not v:
                continue
            pos = self._search(v)
            if pos is not None:
                for i in range(pos, pos + len(v)):
                    self.used[i] = 1
                self.cursor = pos + len(v)
                return pos, len(v)
        return None

    def _free(self, pos, n):
        return not any(self.used[pos:pos + n])

    def _search(self, v):
        s = self.s
        if s.startswith(v, self.cursor) and self._free(self.cursor, len(v)):
            return self.cursor
        for start in (self.cursor, 0):
            pos = s.find(v, start)
            while pos != -1:
                if self._free(pos, len(v)):
                    return pos
                pos = s.find(v, pos + 1)
        return None


def analyse(doc, pages, mode):
    """Label every extracted line: noise / content (gold paragraph id) / unmatched."""
    gold = Stream([p["text"] for p in doc["paragraphs"]])
    lines = []   # dicts: page, idx (in page), text, kind, para
    issues = Counter()
    for pi, page in enumerate(pages):
        # Header/footer templates give one line per page each. Chromium draws them after the body,
        # so in raw (content-stream) order both are at the end of the page; in reading order the
        # header is the first line. Only that occurrence is noise (the page-1 title may repeat it).
        noise_idx = set()
        for nz in doc["noise"]:
            rx = re.compile(nz["re"])
            hits = [i for i, t in enumerate(page) if rx.match(t.strip())]
            if hits:
                noise_idx.add(hits[0] if (nz["where"] == "header" and mode == "default") else hits[-1])
        for li, text in enumerate(page):
            t = text.strip()
            rec = {"page": pi, "idx": li, "text": text, "kind": "blank", "para": None}
            if t:
                if li in noise_idx:
                    rec["kind"] = "noise"
                else:
                    m = gold.find(key(t))
                    if m is None:
                        rec["kind"] = "unmatched"
                        issues["unmatched_lines"] += 1
                    else:
                        pos, n = m
                        rec["kind"] = "content"
                        rec["para"] = gold.label[pos]
                        rec["para_offset"] = gold.offset[pos]
                        if gold.label[pos + n - 1] != rec["para"]:
                            issues["straddling_lines"] += 1
            lines.append(rec)
    missing = len(gold.s) - sum(gold.used)
    if missing:
        issues["gold_chars_not_extracted"] += missing
    if mode == "raw":
        seen = set()
        for rec in lines:
            if rec["kind"] == "content" and rec["para"] not in seen:
                seen.add(rec["para"])
                if doc["paragraphs"][rec["para"]]["indent"] and rec["para_offset"] == 0:
                    rec["text"] = "　" + rec["text"].lstrip()
    return lines, issues


def score_doc(doc, lines, output):
    out_paras = [p for p in re.split(r"\n\s*\n", output) if p.strip()]
    ostream = Stream(out_paras)
    content = [r for r in lines if r["kind"] == "content"]
    for r in content:
        m = ostream.find(key(r["text"]))
        r["out"] = None if m is None else ostream.label[m[0]]

    pairs = []   # (gold_join: bool, pred_join: bool|None, cross_page: bool, a, b)
    by_para = defaultdict(list)
    for r in content:
        by_para[r["para"]].append(r)
    for rs in by_para.values():
        for a, b in zip(rs, rs[1:]):
            pairs.append((True, a, b))
    for a, b in zip(content, content[1:]):
        if a["para"] != b["para"]:
            pairs.append((False, a, b))
    st = Counter()
    errors = []
    for gold_join, a, b in pairs:
        if a["out"] is None or b["out"] is None:
            pred_join = None
        else:
            pred_join = a["out"] == b["out"]
        cross = a["page"] != b["page"]
        gold_break = not gold_join
        pred_break = pred_join is False or (pred_join is None and gold_join)
        if gold_break and pred_break:
            st["tp"] += 1
        elif gold_break:
            st["fn"] += 1
        elif pred_break:
            st["fp"] += 1
        else:
            st["tn"] += 1
        if cross:
            if gold_join:
                st["xp_join_gold"] += 1
                st["xp_join_ok"] += int(pred_join is True)
            else:
                st["xp_break_gold"] += 1
                st["xp_false_join"] += int(pred_join is True)
        if gold_break and pred_join is True:
            st["false_join"] += 1
        if (gold_join and pred_join is not True) or (gold_break and pred_join is not False):
            errors.append({"gold": "join" if gold_join else "break",
                           "pred": {True: "join", False: "break", None: "dropped"}[pred_join],
                           "cross_page": cross, "a": a["text"], "b": b["text"]})
    st["dropped_lines"] = sum(1 for r in content if r["out"] is None)

    gold_norm = [norm(p["text"]) for p in doc["paragraphs"]]
    out_norm = [norm(p) for p in out_paras]
    oc = Counter(out_norm)
    exact = 0
    for g in gold_norm:
        if oc[g] > 0:
            oc[g] -= 1
            exact += 1
    st["gold_paras"] = len(gold_norm)
    st["exact"] = exact
    first_line = {}
    for i, r in enumerate(content):
        first_line.setdefault(r["para"], i)
    order = sorted(range(len(gold_norm)), key=lambda p: (first_line.get(p, 10 ** 9), p))
    g_text = "\n".join(gold_norm[p] for p in order)
    o_text = "\n".join(out_norm)
    st["edits"] = levenshtein(g_text, o_text)
    st["gold_chars"] = len(g_text)
    return st, errors, out_paras


def summarise(st):
    tp, fp, fn = st["tp"], st["fp"], st["fn"]
    prec = tp / (tp + fp) if tp + fp else 1.0
    rec = tp / (tp + fn) if tp + fn else 1.0
    f1 = 2 * prec * rec / (prec + rec) if prec + rec else 0.0
    gold_breaks = tp + fn
    r = {
        "break_f1": round(f1, 4), "break_precision": round(prec, 4), "break_recall": round(rec, 4),
        "exact_paragraph_rate": round(st["exact"] / st["gold_paras"], 4) if st["gold_paras"] else None,
        "cer": round(st["edits"] / st["gold_chars"], 5) if st["gold_chars"] else None,
        "cross_page_join_rate": round(st["xp_join_ok"] / st["xp_join_gold"], 4) if st["xp_join_gold"] else None,
        "cross_page_false_join_rate": (round(st["xp_false_join"] / st["xp_break_gold"], 4)
                                       if st["xp_break_gold"] else None),
        "false_join_rate": round(st["false_join"] / gold_breaks, 4) if gold_breaks else None,
        "counts": {k: st[k] for k in ("tp", "fp", "fn", "tn", "gold_paras", "exact", "edits", "gold_chars",
                                      "xp_join_gold", "xp_join_ok", "xp_break_gold", "xp_false_join",
                                      "false_join", "dropped_lines")},
    }
    return r


def build_runner(work, core):
    exe = os.path.join(work, "reflow-runner-" + os.path.basename(core).replace(".swift", ""))
    sh(["swiftc", "-O", "-module-name", "ReflowRunner", core, os.path.join(HERE, "runner", "main.swift"),
        "-o", exe], stdout=subprocess.DEVNULL)
    return exe


def run(args):
    work = args.work
    os.makedirs(work, exist_ok=True)
    cdir, docs = prepare(work, args.render)
    sets = ["dev", "test"] if args.set == "all" else [args.set]
    docs = [d for d in docs if d["set"] in sets]
    modes = ["raw", "raw-noindent", "default"] if args.mode == "all" else [args.mode]
    exe = build_runner(work, args.core)
    report = {"label": args.label, "proxy": "pdftotext (poppler) stands in for PDFKit PDFPage.string",
              "modes": {}}
    for mode in modes:
        analysed = {}
        for d in docs:
            pages = extract(os.path.join(cdir, d["id"] + ".pdf"), mode)
            lines, issues = analyse(d, pages, mode)
            analysed[d["id"]] = (lines, issues)
        payload = {"docs": [{"id": d["id"], "pages": [
            "\n".join(r["text"] for r in analysed[d["id"]][0] if r["page"] == pi)
            for pi in range(1 + max(r["page"] for r in analysed[d["id"]][0]))]} for d in docs]}
        res = subprocess.run([exe], input=json.dumps(payload).encode(), capture_output=True, check=True)
        outputs = json.loads(res.stdout)
        agg = defaultdict(Counter)   # (set, group) -> counts
        per_doc = {}
        issues_total = Counter()
        for d in docs:
            lines, issues = analysed[d["id"]]
            issues_total.update(issues)
            st, errors, out_paras = score_doc(d, lines, outputs[d["id"]])
            per_doc[d["id"]] = {"layout": d["layout"], **summarise(st), "issues": dict(issues)}
            group = "report_only" if d["report_only"] else "main"
            agg[(d["set"], group)].update(st)
            agg[(d["set"], "layout:" + d["layout"])].update(st)
            if args.dump:
                ddir = os.path.join(args.dump, mode)
                os.makedirs(ddir, exist_ok=True)
                with open(os.path.join(ddir, d["id"] + ".txt"), "w", encoding="utf-8") as f:
                    f.write("=== ERRORS ===\n")
                    for e in errors:
                        f.write(f"[gold {e['gold']} / pred {e['pred']}{' / X-PAGE' if e['cross_page'] else ''}]\n"
                                f"   A: {e['a']}\n   B: {e['b']}\n")
                    f.write("\n=== INPUT ===\n")
                    for r in lines:
                        f.write(f"p{r['page']} {r['kind'][:4]:4} {r['para'] if r['para'] is not None else '':>3} "
                                f"| {r['text']}\n")
                    f.write("\n=== OUTPUT ===\n" + "\n\n".join(out_paras) + "\n")
        mrep = {"extraction_issues": dict(issues_total), "sets": {}, "per_doc": per_doc}
        for s in sets:
            srep = {"main": summarise(agg[(s, "main")]), "report_only": summarise(agg[(s, "report_only")]),
                    "per_layout": {}}
            for (s2, g), st in sorted(agg.items()):
                if s2 == s and g.startswith("layout:"):
                    srep["per_layout"][g[7:]] = summarise(st)
            mrep["sets"][s] = srep
        report["modes"][mode] = mrep
    return report


def print_table(report):
    for mode, m in report["modes"].items():
        print(f"## mode={mode}  issues={m['extraction_issues']}", file=sys.stderr)
        for s, srep in m["sets"].items():
            print(f"  [{s}]", file=sys.stderr)
            rows = [("MAIN", srep["main"])] + [(k, v) for k, v in srep["per_layout"].items()]
            for name, r in rows:
                print(f"    {name:16} F1 {r['break_f1']:.3f} (P {r['break_precision']:.3f} R {r['break_recall']:.3f})"
                      f"  exact {r['exact_paragraph_rate']:.3f}  CER {r['cer'] * 100:.2f}%"
                      f"  xpage {r['cross_page_join_rate']}  xfalse {r['cross_page_false_join_rate']}"
                      f"  falsejoin {r['false_join_rate']}", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--set", default="dev", choices=["dev", "test", "all"])
    ap.add_argument("--mode", default="raw", choices=["raw", "raw-noindent", "default", "all"])
    ap.add_argument("--label", default="")
    ap.add_argument("--work", default=os.path.join(HERE, ".build"))
    ap.add_argument("--core", default=CORE_FILE, help="PDFTextReflow.swift to test (default: the Core source)")
    ap.add_argument("--out")
    ap.add_argument("--dump")
    ap.add_argument("--render", action="store_true", help="re-render PDFs even if they exist")
    args = ap.parse_args()
    report = run(args)
    print_table(report)
    js = json.dumps(report, ensure_ascii=False, indent=1)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(js + "\n")
    else:
        print(js)


if __name__ == "__main__":
    main()
