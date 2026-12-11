"""Deterministic generator for the labelled PDF-reflow corpus.

Each document is an HTML page (rendered to PDF by render.js with Chromium) plus
its gold paragraphs. Running headers/footers are drawn by Chromium's
header/footer templates and are listed as `noise` (regexes): they are not part
of any gold paragraph and must be removed by the reflow.

    python3 corpus.py --out DIR        # writes DIR/<id>.html and DIR/corpus.json
    python3 corpus.py --gold gold.json # writes only the gold (no HTML)

Gold paragraph texts are whitespace-normalised plain text. `indent: true`
marks Japanese paragraphs written with a literal U+3000 indent in the source.
"""
import argparse
import html
import json
import os
import random
import re

import text_pool as tp

LAYOUTS = [
    "en_justified", "en_ragged", "en_narrow", "en_lists", "en_report", "en_footnotes",
    "ja_indent", "ja_block", "ja_mixed",
    "two_column_en", "two_column_ja",
]
REPORT_ONLY = {"two_column_en", "two_column_ja"}
DOCS_PER_LAYOUT = 2
SET_SEED = {"dev": 1000, "test": 2000}
SET_HALF = {"dev": 0, "test": 1}

EN_SERIF = ["Liberation Serif", "DejaVu Serif", "Caladea", "Bitstream Charter", "FreeSerif"]
EN_SANS = ["Liberation Sans", "Inter", "Carlito", "DejaVu Sans", "FreeSans"]
JA_FONTS = ["IPAGothic", "IPAPGothic"]


class Doc:
    def __init__(self, doc_id, set_name, layout, lang, rng):
        self.id, self.set, self.layout, self.lang, self.rng = doc_id, set_name, layout, lang, rng
        self.body = []        # HTML fragments
        self.paras = []       # gold paragraphs
        self.noise = []       # regexes for running headers / footers
        self.css = ""
        self.pdf = {"format": "A4", "margin": {"top": "22mm", "bottom": "22mm", "left": "25mm", "right": "25mm"},
                    "header": "", "footer": ""}
        self.manual_pages = None
        self.fig = 0

    # --- gold + html helpers -------------------------------------------------
    def gold(self, text, kind, indent=False):
        t = re.sub(r"\s+", " ", text).strip()
        self.paras.append({"text": t, "kind": kind, "indent": indent})
        return t

    def heading(self, text, tag="h2"):
        self.gold(text, "heading")
        self.body.append(f"<{tag}>{html.escape(text)}</{tag}>")

    def para(self, text, cls="", indent=False, attrs=""):
        self.gold(text, "para", indent)
        src = ("　" + text) if indent else text
        c = f' class="{cls}"' if cls else ""
        self.body.append(f"<p{c}{attrs}>{html.escape(src)}</p>")

    def item(self, marker, text, sep=" "):
        full = marker + sep + text
        self.gold(full, "list")
        self.body.append(f'<p class="li">{html.escape(full)}</p>')

    def caption(self, text):
        self.fig += 1
        t = text.format(n=self.fig)
        self.gold(t, "caption")
        h = self.rng.choice([30, 40, 55])
        self.body.append(f'<div class="fig" style="height:{h}mm"></div><p class="cap">{html.escape(t)}</p>')

    def table(self, rows):
        out = ['<table>']
        for r in rows:
            self.gold(" ".join(r), "table")
            out.append("<tr>" + "".join(f"<td>{html.escape(c)}</td>" for c in r) + "</tr>")
        out.append("</table>")
        self.body.append("".join(out))

    def stats(self, pairs):
        out = ['<div class="stats">']
        for value, label in pairs:
            self.gold(value, "stat")
            self.gold(label, "stat")
            out.append(f'<div class="stat"><div class="v">{html.escape(value)}</div>'
                       f'<div class="l">{html.escape(label)}</div></div>')
        out.append("</div>")
        self.body.append("".join(out))

    def set_header_footer(self, header=None, footer=None, size="8pt"):
        """header/footer: text with {n} (page number) and {N} (total pages)."""
        def tmpl(t, align):
            if not t:
                return "<span></span>"
            h = html.escape(t).replace("{n}", '<span class="pageNumber"></span>') \
                              .replace("{N}", '<span class="totalPages"></span>')
            return (f'<div style="font-size:{size};width:100%;text-align:{align};'
                    f'padding:0 20mm;font-family:{self.font_stack()}">{h}</div>')
        align = self.rng.choice(["center", "right", "left"])
        self.pdf["header"] = tmpl(header, align)
        self.pdf["footer"] = tmpl(footer, "center")
        for where, t in (("header", header), ("footer", footer)):
            if t:
                rx = re.escape(t).replace(r"\{n\}", r"\d+").replace(r"\{N\}", r"\d+").replace("\\ ", r"\s*")
                self.noise.append({"re": "^" + rx + "$", "where": where})

    def font_stack(self):
        return "'IPAGothic'" if self.lang == "ja" else "'Liberation Sans'"

    # --- text helpers ---------------------------------------------------------
    def sentences(self, pool, lo, hi):
        """Draw without replacement across the document (reshuffle when exhausted),
        so that a sentence rarely appears twice in one document."""
        n = self.rng.randint(lo, hi)
        decks = self.__dict__.setdefault("decks", {})
        out = []
        while len(out) < n:
            deck = decks.get((len(pool), pool[0]))
            if not deck:
                deck = pool[:]
                self.rng.shuffle(deck)
                decks[(len(pool), pool[0])] = deck
            s = deck.pop()
            if s not in out:
                out.append(s)
        return out

    def en_para_text(self, pool, lo=2, hi=6):
        return " ".join(self.sentences(pool, lo, hi))

    def ja_para_text(self, pool, lo=2, hi=5):
        return "".join(self.sentences(pool, lo, hi))

    def to_dict(self, with_html=True):
        d = {"id": self.id, "set": self.set, "layout": self.layout, "lang": self.lang,
             "report_only": self.layout in REPORT_ONLY,
             "paragraphs": self.paras, "noise": self.noise, "manual_pages": self.manual_pages}
        if with_html:
            d["pdf"] = self.pdf
            d["html"] = self.html()
        return d

    def html(self):
        return ("<!doctype html><html lang=\"%s\"><head><meta charset=\"utf-8\"><style>%s</style></head>"
                "<body>%s</body></html>" % (self.lang, BASE_CSS + self.css, "\n".join(self.body)))


BASE_CSS = """
html,body{margin:0;padding:0}
h1{font-size:1.5em;margin:0 0 .8em 0;text-align:left;text-indent:0}
h2{font-size:1.2em;margin:1em 0 .5em 0;text-align:left;text-indent:0}
h3{font-size:1.05em;margin:.8em 0 .4em 0;text-align:left;text-indent:0}
p{margin:0}
p.li{padding-left:1.6em;text-indent:-1.6em;margin:.15em 0}
p.cap{font-size:.9em;margin:.3em 0 1em 0;text-indent:0;text-align:left}
div.fig{background:#ddd;margin:.8em auto 0 auto;width:70%}
table{border-collapse:collapse;margin:.8em 0}
td{border:1px solid #999;padding:2px 8px}
div.stats{margin:1em 0}
div.stat{margin:0 0 .6em 0}
div.stat .v{font-size:1.6em;font-weight:bold}
div.stat .l{font-size:.85em}
"""


def common_css(doc, family, size, align, hyphens, para_style, line_height=1.4):
    css = f"body{{font-family:'{family}';font-size:{size}pt;line-height:{line_height};text-align:{align};"
    css += "hyphens:auto;-webkit-hyphens:auto}" if hyphens else "hyphens:manual}"
    if para_style == "indent":
        css += "p{text-indent:1.5em}"
    else:
        css += "p{margin:0 0 .7em 0}"
    doc.css += css


def margins(doc, side_mm):
    doc.pdf["margin"]["left"] = doc.pdf["margin"]["right"] = f"{side_mm}mm"


# --- layouts -------------------------------------------------------------------

def build_en_article(doc, pool, numbered, sub=True, short_paras=False):
    r = doc.rng
    doc.heading(r.choice(tp.half(tp.EN_TITLES, SET_HALF[doc.set])), "h1")
    heads = r.sample(tp.half(tp.EN_HEADINGS, SET_HALF[doc.set]), 6)
    for si, h in enumerate(heads, 1):
        doc.heading(f"{si} {h}" if numbered else h)
        for _ in range(r.randint(2, 4)):
            lo, hi = (1, 3) if short_paras and r.random() < 0.4 else (2, 6)
            doc.para(doc.en_para_text(pool, lo, hi))
        if sub and numbered and si in (2, 3):
            doc.heading(f"{si}.1 {r.choice(heads)} Details", "h3")
            doc.para(doc.en_para_text(pool, 3, 6))


def layout_en_justified(doc):
    r = doc.rng
    pool = tp.half(tp.EN_SENTENCES, SET_HALF[doc.set])
    common_css(doc, r.choice(EN_SERIF), r.choice([10.5, 11, 12]), "justify", True, r.choice(["indent", "block"]))
    margins(doc, r.choice([22, 28, 34]))
    title = r.choice(tp.half(tp.EN_TITLES, SET_HALF[doc.set]))
    doc.set_header_footer(header=title, footer="{n}")
    build_en_article(doc, pool, numbered=True)


def layout_en_ragged(doc):
    r = doc.rng
    pool = tp.half(tp.EN_SENTENCES, SET_HALF[doc.set])
    common_css(doc, r.choice(EN_SANS), r.choice([10, 11, 12]), "left", False, "block")
    margins(doc, r.choice([20, 30, 40]))
    doc.set_header_footer(footer="- {n} -")
    build_en_article(doc, pool, numbered=False, short_paras=True)


def layout_en_narrow(doc):
    r = doc.rng
    pool = tp.half(tp.EN_SENTENCES, SET_HALF[doc.set])
    common_css(doc, r.choice(EN_SERIF + EN_SANS), r.choice([9.5, 10, 11]), "justify", True,
               r.choice(["indent", "block"]), 1.3)
    doc.pdf["format"] = "A5"
    doc.pdf["margin"].update(top="18mm", bottom="18mm")
    margins(doc, r.choice([22, 26, 30]))
    title = r.choice(tp.half(tp.EN_TITLES, SET_HALF[doc.set]))
    doc.set_header_footer(header=title + " {n}")
    build_en_article(doc, pool, numbered=True, sub=False)


def layout_en_lists(doc):
    r = doc.rng
    h = SET_HALF[doc.set]
    pool = tp.half(tp.EN_SENTENCES, h)
    common_css(doc, r.choice(EN_SERIF + EN_SANS), r.choice([10.5, 11, 12]), r.choice(["justify", "left"]),
               False, "block")
    margins(doc, r.choice([22, 30]))
    doc.set_header_footer(footer="Page {n} of {N}")
    doc.heading(r.choice(tp.half(tp.EN_TITLES, h)), "h1")
    items = tp.EN_LIST_ITEMS
    long_items = tp.EN_LONG_ITEMS
    styles = ["-", "•", "1.", "(1)"]
    r.shuffle(styles)
    for si, style in enumerate(styles, 1):
        doc.heading(f"{si}. {r.choice(tp.half(tp.EN_HEADINGS, h))}")
        doc.para(doc.en_para_text(pool, 2, 4))
        chosen = r.sample(items, 3) + r.sample(long_items, 1)
        r.shuffle(chosen)
        for k, it in enumerate(chosen, 1):
            marker = {"-": "-", "•": "•", "1.": f"{k}.", "(1)": f"({k})"}[style]
            doc.item(marker, it)
        doc.para(doc.en_para_text(pool, 2, 5))
    doc.heading("References")
    refs = tp.EN_REFERENCES[:]
    r.shuffle(refs)
    for k, ref in enumerate(refs, 1):
        doc.item(f"[{k}]", ref)


def layout_en_report(doc):
    r = doc.rng
    h = SET_HALF[doc.set]
    pool = tp.half(tp.EN_SENTENCES, h)
    common_css(doc, r.choice(EN_SANS + EN_SERIF), r.choice([10, 11]), r.choice(["justify", "left"]),
               r.random() < 0.5, "block")
    margins(doc, r.choice([20, 25]))
    year = r.choice(["2023", "2024", "2025"])
    doc.set_header_footer(header=f"Annual Engineering Review {year}", footer="{n} / {N}")
    doc.heading(f"Engineering Review {year}", "h1")
    doc.stats([(year, "First public release"), (r.choice(["12", "40", "128"]), "Supported languages"),
               (r.choice(["1.5 GB", "0.6 GB"]), "Model size")])
    for si in range(1, 4):
        doc.heading(f"{si}. {r.choice(tp.half(tp.EN_HEADINGS, h))}")
        doc.para(doc.en_para_text(pool, 2, 5))
        doc.caption(r.choice(tp.EN_CAPTIONS))
        doc.para(doc.en_para_text(pool, 2, 5))
        if si == 2:
            years = sorted(r.sample(["2019", "2020", "2021", "2022", "2023", "2024"], 4))
            doc.table([["Year", "Documents", "Pages"]] +
                      [[y, str(r.randint(10, 99)), str(r.randint(100, 999))] for y in years])
            doc.para(doc.en_para_text(pool, 2, 4))


def layout_en_footnotes(doc):
    """Manual pages: a paragraph is split across each page break and the page
    bottom carries footnotes, so the footnote sits between the two halves in
    extraction order. render.js splits `data-split` paragraphs at a line wrap."""
    r = doc.rng
    h = SET_HALF[doc.set]
    pool = tp.half(tp.EN_SENTENCES, h)
    fam, size = r.choice(EN_SERIF), r.choice([10.5, 11])
    common_css(doc, fam, size, r.choice(["justify", "left"]), False, r.choice(["indent", "block"]))
    margins(doc, 25)
    doc.pdf["margin"].update(top="20mm", bottom="20mm")
    doc.set_header_footer(footer="{n}")
    doc.css += ("section.page{height:250mm;position:relative;break-after:page;overflow:visible}"
                "section.page:last-child{break-after:auto}"
                "div.fnarea{position:absolute;bottom:0;left:0;right:0;font-size:.8em;border-top:1px solid #999;"
                "padding-top:2mm;text-indent:0}div.fnarea p{text-indent:0;margin:0 0 .3em 0}")
    npages = 3
    doc.manual_pages = npages
    fn_no = 0
    pages = []
    for pg in range(npages):
        blocks = []
        if pg == 0:
            doc.heading(r.choice(tp.half(tp.EN_TITLES, h)), "h1")
            blocks.append(doc.body.pop())
        if pg > 0:
            blocks.append(f'<p class="cont" id="cont{pg}" style="text-indent:0"></p>')
            # gold of the split paragraph was recorded on the previous page
        for _ in range(r.randint(2, 3)):
            if r.random() < 0.3:
                doc.heading(f"{len(pages) + 1}.{_ + 1} {r.choice(tp.half(tp.EN_HEADINGS, h))}")
                blocks.append(doc.body.pop())
            doc.para(doc.en_para_text(pool, 2, 4))
            blocks.append(doc.body.pop())
        notes = []
        if pg < npages - 1:
            text = doc.en_para_text(pool, 5, 7)
            doc.gold(text, "para")
            nlines = r.choice([2, 3])
            blocks.append(f'<p data-split="cont{pg + 1}" data-lines="{nlines}">{html.escape(text)}</p>')
        for _ in range(r.randint(1, 2)):
            fn_no += 1
            mark = str(fn_no) if r.random() < 0.7 else "*"
            fn = f"{mark} {r.choice(tp.EN_FOOTNOTES)}"
            notes.append(fn)
        # footnote gold paragraphs come after the split paragraph (reading order)
        for fn in notes:
            doc.gold(fn, "footnote")
        fnhtml = "".join(f"<p>{html.escape(fn)}</p>" for fn in notes)
        pages.append(f'<section class="page">{"".join(blocks)}<div class="fnarea">{fnhtml}</div></section>')
    doc.body = pages


def build_ja_article(doc, heading_style, indent_mode, mixed_ratio=0.0, lists=False):
    r = doc.rng
    h = SET_HALF[doc.set]
    pool = tp.half(tp.JA_SENTENCES, h)
    mixed = tp.half(tp.JA_MIXED_SENTENCES, h)
    doc.heading(r.choice(tp.half(tp.JA_TITLES, h) or tp.JA_TITLES), "h1")
    heads = r.sample(tp.half(tp.JA_HEADINGS_NUM, h), 4) + r.sample(tp.half(tp.JA_HEADINGS_PLAIN, h), 2)
    for si, hd in enumerate(heads, 1):
        if heading_style == "chapter":
            doc.heading(f"第{si}章 {hd}")
        elif heading_style == "dotted":
            doc.heading(f"{si}. {hd}" if si < 5 else hd)
        else:
            doc.heading(f"{si} {hd}" if si % 2 else hd)
        for _ in range(r.randint(2, 4)):
            n = r.randint(1, 5)
            sents = [doc.sentences(mixed, 1, 1)[0] if r.random() < mixed_ratio else doc.sentences(pool, 1, 1)[0]
                     for _ in range(n)]
            text = "".join(dict.fromkeys(sents))
            if indent_mode == "literal":
                doc.para(text, indent=True)
            elif indent_mode == "mixed":
                if r.random() < 0.5:
                    doc.para(text, indent=True)
                else:
                    doc.para(text, attrs=' style="text-indent:1em"')
            else:
                doc.para(text)
        if lists and si in (2, 3):
            style = r.choice(["・", "（1）", "1．", "①"])
            for k, it in enumerate(r.sample(tp.JA_LIST_ITEMS, 3) + r.sample(tp.JA_LONG_ITEMS, 1), 1):
                marker = {"・": "・", "（1）": f"（{k}）", "1．": f"{k}．", "①": "①②③④"[k - 1]}[style]
                doc.item(marker, it, sep="")
        if si == 2 and r.random() < 0.6:
            doc.caption(r.choice(tp.JA_CAPTIONS))


def ja_css(doc, align="justify", block=False):
    r = doc.rng
    size = r.choice([10, 10.5, 11])
    doc.css += (f"body{{font-family:'{r.choice(JA_FONTS)}';font-size:{size}pt;line-height:1.6;text-align:{align};"
                "line-break:strict}")
    doc.css += "p{margin:0 0 .6em 0}" if block else "p{margin:0}"
    margins(doc, r.choice([22, 28, 34]))


def layout_ja_indent(doc):
    ja_css(doc)
    title = doc.rng.choice(tp.JA_TITLES)
    doc.set_header_footer(header=title, footer="— {n} —")
    build_ja_article(doc, "chapter", "literal", mixed_ratio=0.15)


def layout_ja_block(doc):
    ja_css(doc, block=True)
    doc.set_header_footer(footer="{n}")
    build_ja_article(doc, "dotted", "none", mixed_ratio=0.1, lists=True)


def layout_ja_mixed(doc):
    ja_css(doc, align=doc.rng.choice(["justify", "left"]))
    doc.set_header_footer(header="PLaMo 翻訳アプリ 開発ガイド", footer="{n} / {N}")
    build_ja_article(doc, "plain", "mixed", mixed_ratio=0.6, lists=True)


def layout_two_column_en(doc):
    r = doc.rng
    pool = tp.half(tp.EN_SENTENCES, SET_HALF[doc.set])
    common_css(doc, r.choice(EN_SERIF), 10, "justify", True, "indent", 1.3)
    doc.css += "body{column-count:2;column-gap:8mm}h1{column-span:all}"
    margins(doc, 18)
    doc.set_header_footer(footer="{n}")
    build_en_article(doc, pool, numbered=True)


def layout_two_column_ja(doc):
    ja_css(doc)
    doc.css += "body{column-count:2;column-gap:8mm}h1{column-span:all}"
    margins(doc, 18)
    doc.set_header_footer(footer="{n}")
    build_ja_article(doc, "dotted", "literal", mixed_ratio=0.2)


BUILDERS = {name: globals()["layout_" + name] for name in LAYOUTS}


def build_corpus():
    docs = []
    for set_name in ("dev", "test"):
        for li, layout in enumerate(LAYOUTS):
            for k in range(DOCS_PER_LAYOUT):
                rng = random.Random(SET_SEED[set_name] + 37 * li + k)
                lang = "ja" if "ja" in layout else "en"
                doc = Doc(f"{set_name}-{layout}-{k + 1}", set_name, layout, lang, rng)
                BUILDERS[layout](doc)
                docs.append(doc)
    return docs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out")
    ap.add_argument("--gold")
    a = ap.parse_args()
    docs = build_corpus()
    if a.out:
        os.makedirs(a.out, exist_ok=True)
        meta = []
        for d in docs:
            dd = d.to_dict()
            with open(os.path.join(a.out, d.id + ".html"), "w", encoding="utf-8") as f:
                f.write(dd.pop("html"))
            meta.append(dd)
        with open(os.path.join(a.out, "corpus.json"), "w", encoding="utf-8") as f:
            json.dump(meta, f, ensure_ascii=False, indent=1)
    if a.gold:
        with open(a.gold, "w", encoding="utf-8") as f:
            json.dump([d.to_dict(with_html=False) for d in docs], f, ensure_ascii=False, indent=1)
            f.write("\n")


if __name__ == "__main__":
    main()
