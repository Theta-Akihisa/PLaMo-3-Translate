// Render the corpus HTML files to PDF with Chromium (Playwright).
//   node render.js DIR        (DIR contains corpus.json and <id>.html; writes <id>.pdf)
// Paragraphs marked data-split="ID" data-lines="N" keep their first N rendered
// lines and move the rest into the element #ID (the top of the next page), so a
// paragraph is broken across a page exactly at a line wrap.
const { chromium } = require('playwright');
const fs = require('fs');
const path = require('path');

async function splitParagraphs(page) {
  await page.evaluate(() => {
    for (const el of document.querySelectorAll('[data-split]')) {
      const words = el.textContent.split(' ');
      el.innerHTML = words.map((w, i) => `<span data-i="${i}">${w.replace(/&/g, '&amp;').replace(/</g, '&lt;')}</span>`).join(' ');
      const spans = [...el.querySelectorAll('span')];
      const tops = [];
      let cut = words.length;
      for (let i = 0; i < spans.length; i++) {
        const t = Math.round(spans[i].getBoundingClientRect().top);
        if (!tops.length || t > tops[tops.length - 1] + 2) tops.push(t);
        if (tops.length > Number(el.dataset.lines)) { cut = i; break; }
      }
      if (cut >= words.length) throw new Error('split paragraph shorter than requested lines');
      const target = document.getElementById(el.dataset.split);
      el.textContent = words.slice(0, cut).join(' ');
      // the first part ends mid-paragraph: its last line must look full
      if (getComputedStyle(el).textAlign === 'justify') el.style.textAlignLast = 'justify';
      target.textContent = words.slice(cut).join(' ');
    }
  });
}

(async () => {
  const dir = process.argv[2];
  const docs = JSON.parse(fs.readFileSync(path.join(dir, 'corpus.json'), 'utf8'));
  const browser = await chromium.launch();
  const page = await browser.newPage();
  const pageMM = { A4: [210, 297], A5: [148, 210] };
  await page.emulateMedia({ media: 'print' });
  for (const d of docs) {
    // lay out at the printed content width so that measured line wraps match the PDF
    const mm = (v) => parseFloat(v);
    const w = pageMM[d.pdf.format][0] - mm(d.pdf.margin.left) - mm(d.pdf.margin.right);
    await page.setViewportSize({ width: Math.round(w * 96 / 25.4), height: 1000 });
    await page.goto('file://' + path.resolve(dir, d.id + '.html'));
    await page.evaluate(() => document.fonts.ready);
    await splitParagraphs(page);
    await page.pdf({
      path: path.join(dir, d.id + '.pdf'), format: d.pdf.format, margin: d.pdf.margin,
      displayHeaderFooter: true, headerTemplate: d.pdf.header, footerTemplate: d.pdf.footer,
      printBackground: true,
    });
  }
  await browser.close();
})().catch((e) => { console.error(e); process.exit(1); });
