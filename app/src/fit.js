// One screen, never a scroll: a container shows only the rows that fit its height, with a ‹ 1–6 of 35 › pager after it.
// The container must have a bounded height (flex: 1; min-height: 0; overflow: hidden). Pages are cut by the real row
// heights, so a tall row never pushes another out of sight.
export function fit(box, keep = 0) {
  if (!box) return;
  box.nextElementSibling?.classList.contains('pager') && box.nextElementSibling.remove();
  const parent = box.tagName === 'TABLE' ? (box.tBodies[0] || box) : box;
  const all = [...parent.children], rows = all.slice(keep); rows.forEach(r => r.hidden = false);
  if (!box.offsetParent || !rows.length || box.scrollHeight <= box.clientHeight + 1) return;
  const head = all.slice(0, keep).reduce((a, r) => a + r.offsetHeight, 0);
  const room = box.clientHeight - head - 46, gap = parseFloat(getComputedStyle(parent).rowGap) || 0;
  const starts = [0]; let used = 0;
  rows.forEach((r, i) => { const h = r.offsetHeight + gap; if (used + h > room && used > 0) { starts.push(i); used = 0; } used += h; });
  const pages = starts.length; let pg = Math.min(+(box.dataset.page || 0), pages - 1);
  const pager = document.createElement('div'); pager.className = 'pager';
  pager.innerHTML = '<button class="ghost" aria-label="Previous">‹</button><span></span><button class="ghost" aria-label="Next">›</button>';
  const show = () => { const a = starts[pg], b = starts[pg + 1] ?? rows.length;
    rows.forEach((r, i) => r.hidden = i < a || i >= b); box.dataset.page = pg;
    pager.children[1].textContent = `${a + 1}–${b} of ${rows.length}`;
    pager.children[0].disabled = pg === 0; pager.children[2].disabled = pg === pages - 1; };
  pager.children[0].onclick = () => { pg = Math.max(0, pg - 1); show(); };
  pager.children[2].onclick = () => { pg = Math.min(pages - 1, pg + 1); show(); };
  box.after(pager); show();
}
/** A paper document shown over the page at its real width, scaled down to fit the screen. */
export function showPaper(html, onPrint) {
  const m = document.createElement('div'); m.className = 'docmodal';
  m.innerHTML = `<div class="docwrap">${html}</div><div class="bar">${onPrint ? '<button class="docprint">Print</button>' : ''}<button class="ghost docclose">Close</button></div>`;
  m.querySelector('.docprint')?.addEventListener('click', () => { m.remove(); onPrint(); });
  m.onclick = e => { if (e.target === m || e.target.classList.contains('docclose')) m.remove(); };
  document.body.appendChild(m);
  const w = m.querySelector('.docwrap'), p = w.firstElementChild;
  const s = Math.min(1, (innerHeight - 120) / p.offsetHeight, (innerWidth - 32) / p.offsetWidth);
  p.style.transform = `scale(${s})`; p.style.transformOrigin = 'top left';
  w.style.width = Math.floor(p.offsetWidth * s) + 'px'; w.style.height = Math.floor(p.offsetHeight * s) + 'px';
}
