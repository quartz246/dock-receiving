// 4x6 thermal labels: the RECEIVING label (where the box lives, who it belongs to) and the CONTENTS label (customs).
import { prepareZXingModule, writeBarcode } from 'zxing-wasm/full';
import { ZONES } from './warehouse.js';

prepareZXingModule({ overrides: { locateFile: (p, prefix) => (p.endsWith('.wasm') ? '/zxing_full.wasm' : prefix + p) } });

const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

export async function code128Svg(text) {
  const r = await writeBarcode(text, { format: 'Code128', scale: 3, withQuietZones: false, withHRT: false });
  if (r.error) throw new Error(r.error);
  return r.svg.replace('<svg ', '<svg preserveAspectRatio="none" ');
}

export const shortName = name => {
  const p = String(name || '').trim().split(/\s+/);
  return p.length > 1 ? `${p[0]} ${p[p.length - 1][0]}.` : p[0] || '';
};

const MARK = { HEAVY: 'HEAVY', 'LITHIUM BATTERY MARK': 'LITHIUM', 'LITHIUM BATTERY MARK + CAO': 'LITHIUM CAO', FRAGILE: 'FRAGILE', 'THIS SIDE UP': 'THIS SIDE UP' };

export async function receivingLabelHtml(r) {
  const marks = (r.labels || []).map(t => MARK[t]).filter(Boolean);
  if (r.location?.zone === 'cage') marks.unshift('DAMAGED');
  if (r.location?.zone === 'hold') marks.unshift('HOLD');
  const bc = await code128Svg(r.rid);
  const zone = ZONES[r.location?.zone]?.name || '';
  return `<div class="lbl">
    <div class="row top"><span>VIABOX · RECEIVED</span><span>${esc(new Date(r.at || Date.now()).toLocaleString([], { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' }))}</span></div>
    <div class="suite">${esc(r.suite || 'NO SUITE')}</div>
    <div class="row who"><span>${esc(shortName(r.customer_name))}</span><span class="dest">→ ${esc(r.destination || '?')}</span></div>
    <div class="loc"><small>${esc(zone.toUpperCase())}</small><b>${esc(r.location?.code || '')}</b></div>
    ${marks.length ? `<div class="marks">${marks.map(m => `<span>${esc(m)}</span>`).join('')}</div>` : ''}
    <div class="bc">${bc}</div>
    <div class="rid">${esc(r.rid)}</div>
    <div class="row foot"><span>${esc(r.carrier || '')} …${esc(String(r.tracking || '').slice(-6))}</span><span>${esc(r.weight || '')}</span><span>${esc((r.condition || '').replace('_', ' '))}</span></div>
  </div>`;
}

export function contentsLabelHtml(r) {
  const li = r.lithium === 'battery_only' ? 'UN3480 LITHIUM ION BATTERIES · CARGO AIRCRAFT ONLY'
    : (r.lithium === 'in_equipment' || r.lithium === 'with_equipment') ? `UN3481 LITHIUM ION BATTERIES ${r.lithium === 'in_equipment' ? 'CONTAINED IN' : 'PACKED WITH'} EQUIPMENT` : '';
  return `<div class="lbl">
    <div class="row top"><span>CONTENTS · CUSTOMS (CN23 DRAFT)</span><span>${esc(r.rid)}</span></div>
    <div class="row who"><span class="suite sm">${esc(r.suite || '')}</span><span class="dest">→ ${esc(r.destination || '?')}</span></div>
    <div class="goods">${esc(r.customs_description || r.contents || '')}</div>
    <div class="row"><span>Qty ${esc(r.quantity ?? 1)}</span><span>${esc(r.weight || '')}</span></div>
    <div class="hts">HS/HTS ${esc(r.hts10 || r.hs6 || '—')}</div>
    ${li ? `<div class="li">${li}</div>` : ''}
    <div class="row foot"><span>Assists a licensed customs broker; verify before filing.</span></div>
  </div>`;
}

const PRINT_CSS = `@page{size:4in 6in;margin:0}*{box-sizing:border-box}body{margin:0;font-family:system-ui,-apple-system,sans-serif;color:#000;background:#fff}
.lbl{width:4in;height:6in;padding:.16in;display:flex;flex-direction:column;gap:6px;page-break-after:always}
.row{display:flex;justify-content:space-between;gap:8px}.top{font:700 11px system-ui;letter-spacing:.06em;border-bottom:2px solid #000;padding-bottom:4px}
.suite{font:900 44px/1 ui-monospace,Menlo,monospace;letter-spacing:-.02em}.suite.sm{font-size:26px}
.who{font:700 20px system-ui}.dest{font-weight:900}
.loc{border:4px solid #000;border-radius:6px;padding:4px 10px;display:flex;flex-direction:column}.loc small{font:800 12px system-ui;letter-spacing:.1em}.loc b{font:900 64px/1 ui-monospace,Menlo,monospace}
.marks{display:flex;flex-wrap:wrap;gap:4px}.marks span{background:#000;color:#fff;font:900 15px system-ui;padding:3px 8px;border-radius:3px}
.bc{height:.9in}.bc svg{width:100%;height:100%}.rid{text-align:center;font:700 16px ui-monospace,Menlo,monospace;letter-spacing:.2em}
.foot{margin-top:auto;font:600 11px system-ui;border-top:1px solid #000;padding-top:4px}
.goods{font:700 22px/1.15 system-ui}.hts{font:900 24px ui-monospace,Menlo,monospace}.li{font:900 14px system-ui;border:3px solid #000;padding:4px}`;

/** Print one or more labels through the browser print dialog (AirPrint / thermal printer driver). */
export function printLabels(htmlParts, title = 'Labels') {
  const w = window.open('', '_blank', 'width=440,height=680');
  if (!w) return false;
  w.document.write(`<!doctype html><title>${esc(title)}</title><style>${PRINT_CSS}</style>${htmlParts.join('')}`);
  w.document.close();
  w.onload = () => { w.focus(); w.print(); };
  setTimeout(() => { try { w.focus(); w.print(); } catch { /* closed */ } }, 400);
  return true;
}

/** Full HTML document for an on-screen preview iframe (isolated from the app's CSS). */
export const previewDoc = htmlParts => `<!doctype html><style>${PRINT_CSS}body{background:#fff;overflow:hidden;color-scheme:light}.lbl{background:#fff;transform:scale(var(--s,1));transform-origin:top left}</style>${htmlParts.join('')}`;
