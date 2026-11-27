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

// HTS-10 from the Viabox classifier: lines under Gemini's HS-6 first, then the CBP-rulings classifier as a second opinion.
const HTS = import.meta.env?.VITE_HTS_BASE || 'https://hts.viaboxwarehouse.com';
export async function htsClassify(description, hs6) {
  const g = String(hs6 || '').replace(/\D/g, '').slice(0, 6);
  const get = (path, q) => fetch(`${HTS}${path}?${new URLSearchParams(q)}`, { signal: AbortSignal.timeout(8000) }).then(r => r.ok ? r.json() : Promise.reject(r.status));
  try {
    const unknown = !description || /^unknown$/i.test(description);
    const [lines, indep] = await Promise.all([
      g.length === 6 ? get('/api/lines', { hs6: g, q: description || '' }).then(d => d.lines) : [],
      unknown ? [] : get('/api/classify', { q: description }).then(d => d.candidates),
    ]);
    const agrees = g.length === 6 && indep.slice(0, 3).some(c => c.hts_digits.startsWith(g));
    const out = lines.slice(0, 3);
    if (indep[0] && !out.some(c => c.hts_digits === indep[0].hts_digits)) out.push(indep[0]);
    return { lines: out, agrees };
  } catch (e) { console.warn('hts failed', e); return null; }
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
