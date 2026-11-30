// Warehouse layout + put-away rules. Deterministic: the AI describes the parcel, these rules decide where it goes.
// The layout is served by Remote Config (`warehouse_layout`, JSON) so a warehouse can re-map zones without a release.
// The iOS app (ios/Dock/Rules.swift) implements the same rules; keep them in sync.

export const DEFAULT_LAYOUT = {
  shelf: { aisles: ['A', 'B', 'C', 'D', 'E', 'F'], bays: 12, levels: 4, perBin: 4 },
  floor: { spots: 24 },   // large / heavy / oversize boxes
  dg: { spots: 8 },       // dangerous goods: lithium batteries alone, aerosols, perfume
  cage: { spots: 8 },     // major damage: waits for the customer's decision
  hold: { spots: 8 },     // compliance or identity problem: nothing ships until cleared
  heavyLb: 50,
};

export const ZONES = {
  shelf: { name: 'Customer shelf', color: '#5aa9ff' },
  floor: { name: 'Large box floor', color: '#ffb648' },
  dg: { name: 'Dangerous goods', color: '#ff5d5d' },
  cage: { name: 'Damage cage', color: '#c77dff' },
  hold: { name: 'Compliance hold', color: '#ff8fa3' },
};

const pad = n => String(n).padStart(2, '0');

/** Stable shelf bay for a customer suite, so a customer's parcels always meet in the same bay. */
export function homeBay(suite, layout = DEFAULT_LAYOUT) {
  const digits = String(suite || '').replace(/\D/g, '');
  const n = digits ? parseInt(digits.slice(-5), 10) : 0;
  const { aisles, bays } = layout.shelf;
  return { aisle: aisles[n % aisles.length], bay: (Math.floor(n / aisles.length) % bays) + 1 };
}

/**
 * Decide zone + reasons. Order matters: identity/compliance problems beat damage, damage beats DG, DG beats size.
 * @param {{suite:string, known:boolean, weightLb:number|null, pkg:object}} p
 */
export function decideZone({ known, weightLb, pkg }, layout = DEFAULT_LAYOUT) {
  const h = pkg?.handling || [];
  const why = [];
  if (!known) why.push('suite not on file');
  if (pkg?.destination_verdict === 'prohibited') why.push('prohibited at destination');
  const unknownContents = /^unknown$/i.test(pkg?.customs_description || pkg?.contents || '');
  // A crushed sealed box goes to the damage cage even if its contents are unknown: it is opened there for the
  // customer's damage photos, which also answers what is inside. Unknown suite or prohibited goods still hold.
  if (!why.length && unknownContents && pkg?.condition === 'major_damage' && !pkg?.preliminary) {
    return { zone: 'cage', why: ['major damage: customer decides', 'contents unknown: open with damage photos'] };
  }
  if (unknownContents) why.push('contents unknown');
  if (why.length) return { zone: 'hold', why: pkg?.condition === 'major_damage' ? [...why, 'also major damage'] : why };
  // An on-device-only inspection (cloud unavailable) never routes by its damage grade: hold until the cloud re-checks.
  if (pkg?.preliminary) return { zone: 'hold', why: ['preliminary on-device check; cloud re-check queued'] };
  if (pkg?.condition === 'major_damage') return { zone: 'cage', why: ['major damage: customer decides'] };
  // same rule as the phone apps: any lithium battery (alone, packed with or inside equipment) is stored in dangerous goods
  if (pkg?.lithium === 'battery_only') why.push('lithium batteries shipped alone');
  else if ((pkg?.lithium && pkg.lithium !== 'none') || h.includes('lithium_battery')) why.push('lithium battery: UN3481 / UN3091 marking');
  if (h.includes('aerosol')) why.push('aerosol');
  if (h.includes('perfume')) why.push('perfume (flammable)');
  if (why.length) return { zone: 'dg', why };
  if (pkg?.size_class === 'large' || pkg?.size_class === 'oversize') why.push(`${pkg.size_class} box`);
  if (weightLb != null && weightLb >= layout.heavyLb) why.push(`${Math.round(weightLb)} lb`);
  if (h.includes('oversize')) why.push('oversize');
  if (why.length) return { zone: 'floor', why };
  return { zone: 'shelf', why: ['regular parcel'] };
}

/**
 * Pick a concrete location given what is already in the building (live from Firestore).
 * @param {object[]} inStock receipts currently in the warehouse: {suite, location:{zone, code}}
 */
export function assignLocation({ suite, known, weightLb, pkg }, inStock, layout = DEFAULT_LAYOUT) {
  const { zone, why } = decideZone({ known, weightLb, pkg }, layout);
  const used = new Map();
  for (const r of inStock) if (r.location?.code) used.set(r.location.code, (used.get(r.location.code) || 0) + 1);

  if (zone === 'shelf') {
    // Consolidate: same customer already on a shelf with room -> same bin.
    const mine = inStock.filter(r => r.suite === suite && r.location?.zone === 'shelf');
    for (const r of mine) if ((used.get(r.location.code) || 0) < layout.shelf.perBin)
      return { zone, code: r.location.code, why: [...why, `with ${mine.length} other parcel${mine.length > 1 ? 's' : ''} of ${suite}`] };
    const { aisle, bay } = homeBay(suite, layout);
    for (let lv = 1; lv <= layout.shelf.levels; lv++) {
      const code = `${aisle}-${pad(bay)}-${lv}`;
      if ((used.get(code) || 0) < layout.shelf.perBin) return { zone, code, why };
    }
    // Home bay full: next bay in the same aisle.
    for (let b = 1; b <= layout.shelf.bays; b++) for (let lv = 1; lv <= layout.shelf.levels; lv++) {
      const code = `${aisle}-${pad(b)}-${lv}`;
      if (!used.get(code)) return { zone, code, why: [...why, 'home bay full'] };
    }
  }
  const prefix = { floor: 'FL', dg: 'DG', cage: 'DC', hold: 'HD' }[zone] || 'FL';
  const n = (layout[zone === 'shelf' ? 'floor' : zone] || layout.floor).spots;
  for (let i = 1; i <= n; i++) {
    const code = `${prefix}-${pad(i)}`;
    if (!used.get(code)) return { zone, code, why };
  }
  return { zone, code: `${prefix}-OVF`, why: [...why, 'zone full: overflow'] };
}

/** Short receipt id, unique enough per warehouse, readable on a label: R-XXXXXXX (Crockford base32). */
export function receiptId() {
  const a = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  const r = crypto.getRandomValues(new Uint8Array(7));
  return 'R-' + Array.from(r, b => a[b & 31]).join('');
}
