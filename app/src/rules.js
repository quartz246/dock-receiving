import { HtsRag, validatePick } from './htsRag.js';
// Deterministic checks that decide when the cloud is needed. Pure functions, unit-tested.
const norm = s => String(s ?? '').toUpperCase().replace(/[^A-Z0-9]/g, '');

// Nano reads the UPS "1Z" prefix as "12" on 4/30 bench labels. UPS numbers are 1Z + 16 chars.
export function fixTracking(carrier, tracking) {
  let t = norm(tracking);
  const c = norm(carrier);
  if ((c.startsWith('UPS') || /^12[A-Z0-9]{16}$/.test(t)) && /^12[A-Z0-9]{16}$/.test(t) && /[A-Z]/.test(t.slice(2, 8))) t = '1Z' + t.slice(2);
  return t;
}

export function trackingLooksValid(carrier, t) {
  const c = norm(carrier);
  if (c.startsWith('UPS')) return /^1Z[A-Z0-9]{16}$/.test(t);
  if (c.startsWith('FEDEX')) return /^\d{12}$|^\d{15}$|^\d{20}$|^\d{22}$/.test(t);
  if (c.startsWith('USPS')) return /^9\d{21}$|^9\d{19}$|^[A-Z]{2}\d{9}US$/.test(t);
  if (c.startsWith('DHL')) return /^\d{10}$|^JJD\d+$/.test(t);
  if (c.startsWith('ONTRAC')) return /^[CD]\d{14}$/.test(t);
  return t.length >= 10;
}

const levenshtein = (a, b) => {
  const d = Array.from({ length: a.length + 1 }, (_, i) => [i, ...Array(b.length).fill(0)]);
  for (let j = 1; j <= b.length; j++) d[0][j] = j;
  for (let i = 1; i <= a.length; i++) for (let j = 1; j <= b.length; j++)
    d[i][j] = Math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
  return d[a.length][b.length];
};

// Match the read suite + name against the customer list. Catches transposed digits (bench: 1/30).
export function matchCustomer(customers, suite, name) {
  const s = norm(suite), n = norm(name);
  const exact = customers.find(c => norm(c.suite) === s);
  if (exact && levenshtein(norm(exact.name), n) <= 2) return { status: 'match', customer: exact };
  if (exact) return { status: 'name_mismatch', customer: exact };
  const byName = customers.filter(c => levenshtein(norm(c.name), n) <= 1);
  const near = byName.find(c => levenshtein(norm(c.suite), s) <= 2);
  if (near) return { status: 'corrected', customer: near, from: suite };
  return { status: 'unknown', customer: null };
}

export function hsLookup(hs, code) {
  const c = String(code ?? '').replace(/\D/g, '').slice(0, 6);
  return c.length === 6 && hs[c] ? { code: c, description: hs[c] } : null;
}

// Why a package needs the cloud. Empty list = finished on the device.
export function escalations({ label, customerMatch, barcode }) {
  const why = [];
  if (!label || label._raw) why.push('label unreadable on device');
  if (customerMatch?.status === 'unknown') why.push('suite not on file');
  if (customerMatch?.status === 'name_mismatch') why.push('name does not match suite');
  if (label && !trackingLooksValid(label.carrier, label.tracking)) why.push('tracking fails carrier format');
  if (barcode && label && norm(barcode) !== norm(label.tracking) && !norm(barcode).includes(norm(label.tracking))) why.push('barcode disagrees with printed tracking');
  return why;
}

// Pounds from a label weight like "11.9 LB" or "5.2 KG".
export function pounds(w) {
  const m = String(w || '').toUpperCase().match(/[0-9]+(\.[0-9]+)?/); if (!m) return null;
  const v = parseFloat(m[0]); return /KG/.test(String(w).toUpperCase()) ? v * 2.20462 : v;
}

// Which physical labels go on the box. Deterministic rules, not AI (same as the iOS app).
export function shipLabels({ weight, fragile, pkg }) {
  const out = [], h = pkg?.handling || [], lb = pounds(weight);
  if (lb != null && lb >= 50) out.push({ title: 'HEAVY', detail: `${Math.round(lb)} lb · team lift`, color: 'orange' });
  else if (h.includes('heavy')) out.push({ title: 'HEAVY', detail: 'team lift', color: 'orange' });
  if (pkg?.lithium === 'in_equipment' || pkg?.lithium === 'with_equipment')
    out.push({ title: 'LITHIUM BATTERY MARK', detail: `UN3481 · Li-ion ${pkg.lithium === 'in_equipment' ? 'contained in' : 'packed with'} equipment`, color: 'red' });
  else if (pkg?.lithium === 'battery_only') out.push({ title: 'LITHIUM BATTERY MARK + CAO', detail: 'UN3480 · batteries alone: cargo aircraft only', color: 'red' });
  else if (h.includes('lithium_battery')) out.push({ title: 'LITHIUM BATTERY MARK', detail: 'UN3481 · check battery type', color: 'red' });
  if (fragile || h.includes('fragile')) out.push({ title: 'FRAGILE', detail: 'handle with care', color: 'yellow' });
  if (h.includes('liquid')) out.push({ title: 'THIS SIDE UP', detail: 'liquid inside', color: 'yellow' });
  out.push({ title: 'CONTENTS', detail: 'CN23 customs contents label', color: 'gray' });
  return out;
}

// HTS-10 by RAG, no server: RETRIEVE on the device (htsRag.js, the Viabox HTS classifier ported: HTS lines under
// Gemini's HS-6, then the CBP-rulings classifier's candidates, each with schedule text, duty and citing rulings),
// then GENERATE: `pick(goods, passages)` (ai.js: Gemini through Firebase AI Logic, Gemini Nano as the hybrid fallback)
// chooses one passage. A code that is not in the passages is rejected and the retrieval top-1 is shown instead.
let ragLoad;
export const loadHtsRag = (base = '') => ragLoad ??= Promise.all([
  fetch(`${base}/data/hts_rag.json`).then(r => r.ok ? r.json() : Promise.reject(r.status)),
  fetch(`${base}/data/hs6.json`).then(r => r.ok ? r.json() : {}),
]).then(([pack, headings]) => ({ rag: new HtsRag(pack), headings })).catch(e => { ragLoad = null; throw e; });

export async function htsClassify(description, hs6, pick) {
  try {
    const { rag, headings } = await loadHtsRag();
    const r = rag.retrieve(description, hs6, headings);
    console.info(`[Dock] rag retrieve n=${r.passages.length} ms=${r.ms}`);
    const lines = r.passages.map(p => ({ hts_code: p.hts_code, hts_digits: p.hts_digits, description: p.description, duty_rate: p.duty_rate,
      confidence: p.from === 'hs6' ? 'hs6-match' : p.confidence, rulings: p.rulings.map(x => x.ruling_number) }));
    const trace = { n: r.passages.length, retrieveMs: r.ms, source: null, generateMs: 0, pick: '', cited: [], rejected: false };
    if (r.passages.length && pick) {
      const t0 = performance.now();
      const g = await pick(description, r.passages).catch(e => { console.warn('rag generate failed', e); return null; });
      trace.generateMs = Math.round(performance.now() - t0);
      const v = validatePick(g?.data, r.passages);
      if (v) {
        const k = lines.findIndex(c => c.hts_digits === v.passage.hts_digits);
        const [c] = lines.splice(k, 1);
        if (v.cited.length) c.rulings = [...v.cited, ...c.rulings.filter(x => !v.cited.includes(x))];
        lines.unshift(c);
        Object.assign(trace, { source: g.source, pick: c.hts_code, cited: v.cited });
      } else trace.rejected = !!g;
    }
    if (!trace.pick) trace.pick = lines[0]?.hts_code || '';
    console.info(`[Dock] rag generate source=${trace.source === 'in_cloud' ? 'cloud' : trace.source ? 'device' : 'none'} ms=${trace.generateMs} cited=${trace.cited.join(',')} pick=${trace.pick}`);
    return { lines: lines.slice(0, 4), agrees: r.agrees, rag: trace };
  } catch (e) { console.warn('hts rag failed', e); return null; }
}

/**
 * Packing plan for the international leg: Gemini's suggestion, then deterministic rules that override it
 * (dangerous-goods marks, damaged batteries, fragile, heavy, liquids). Returns { box, voidFill, fragile, battery, notes[], summary }.
 */
export function packingPlan({ pkg, weight, fragile: labelFragile }) {
  const h = pkg?.handling || [], lb = pounds(weight);
  let box = pkg?.box_type || 'single_wall', voidFill = !!pkg?.void_fill, battery = '';
  const notes = [];
  const fragile = !!labelFragile || h.includes('fragile') || /glass|ceramic|porcelain|mirror|crystal/i.test(pkg?.customs_description || pkg?.contents || '');
  if (fragile) { box = box === 'crate' ? 'crate' : 'double_wall'; voidFill = true; }
  if (lb != null && lb >= 50) { box = lb >= 70 ? 'crate' : 'double_wall'; notes.push('team lift; strap the carton'); }
  if (h.includes('liquid')) { notes.push('seal liquids in a leak-proof bag; this side up'); voidFill = true; }
  if (pkg?.lithium === 'in_equipment' || pkg?.lithium === 'with_equipment') battery = `UN3481 lithium mark; device switched off, terminals protected${pkg.lithium === 'with_equipment' ? '; spare cells in their own bag' : ''}`;
  if (pkg?.lithium === 'battery_only') battery = 'UN3480 lithium mark + cargo aircraft only; state of charge 30% or less; terminals taped';
  const holdBattery = (pkg?.lithium && pkg.lithium !== 'none' || h.includes('lithium_battery')) && pkg?.condition === 'major_damage';
  if (holdBattery) battery = 'Do not ship: damaged lithium battery. Hold for inspection.';
  if (h.includes('aerosol') || h.includes('perfume')) notes.push('flammable: ground or dangerous-goods service only');
  const BOX = { single_wall: 'Single-wall box', double_wall: 'Double-wall box', crate: 'Wooden crate', original_box_ok: 'Original box is fine' };
  const summary = holdBattery ? battery
    : `${BOX[box] || 'Box'}${voidFill ? ' with bubble wrap' : ''}${fragile ? ', fragile labels' : ''}${battery ? `; ${battery.split(';')[0]}` : ''}.`;
  return { box, boxLabel: BOX[box], voidFill, fragile, battery, notes, summary, hold: holdBattery };
}
