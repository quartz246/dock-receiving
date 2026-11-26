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
