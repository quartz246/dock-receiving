// Outbound: which customer ships next, and the pick path to collect their parcels.
// Ready = in the building on a customer shelf or the large box floor, not damaged, not prohibited at the destination.
// Damage cage and compliance hold never ship from here: they need a person's decision first. Dangerous goods
// (lithium batteries) ship like the phone apps: picked from the DG area, with the dangerous goods sheet.

const READY_ZONES = new Set(['shelf', 'floor', 'dg']);

export function isShippable(r) {
  return (r.status === 'stored' || r.status === 'dg') && READY_ZONES.has(r.location?.zone)
    && r.condition !== 'major_damage' && r.condition !== 'no_parcel'
    && r.destination_verdict !== 'prohibited';
}

/** Walking order: shelf aisles A→F, bays ascending, levels ascending; then the large box floor by spot. */
export function pickOrder(a, b) {
  const key = r => {
    const c = r.location?.code || '';
    const m = c.match(/^([A-Z])-(\d+)-(\d+)$/);
    if (m) return [0, m[1].charCodeAt(0), +m[2], +m[3]];
    const f = c.match(/^(FL|DG)-(\d+)$/);           // the floor, then the dangerous goods area last
    return [f ? (f[1] === 'FL' ? 1 : 2) : 3, 0, f ? +f[2] : 999, 0];
  };
  const ka = key(a), kb = key(b);
  for (let i = 0; i < 4; i++) if (ka[i] !== kb[i]) return ka[i] - kb[i];
  return 0;
}

/**
 * Shipments ready to pick, best first: the customer whose oldest ready parcel has waited longest
 * (first in, first out), ties broken by more parcels (fuller consolidation).
 */
export function readyShipments(inStock, customers = []) {
  const bySuite = new Map();
  for (const r of inStock) if (isShippable(r) && r.suite) {
    if (!bySuite.has(r.suite)) bySuite.set(r.suite, []);
    bySuite.get(r.suite).push(r);
  }
  const names = Object.fromEntries(customers.map(c => [c.suite, c]));
  return [...bySuite.entries()].map(([suite, parcels]) => {
    parcels.sort(pickOrder);
    const oldest = parcels.reduce((m, r) => (String(r.at) < m ? String(r.at) : m), String(parcels[0].at));
    const lb = parcels.reduce((s, r) => s + (r.weight_lb || 0), 0);
    const held = inStock.filter(r => r.suite === suite && !isShippable(r)).length;
    return { suite, name: names[suite]?.name || '', country: names[suite]?.country || parcels[0].destination || '', parcels, oldest, lb, held };
  }).sort((a, b) => a.oldest.localeCompare(b.oldest) || b.parcels.length - a.parcels.length);
}

/** Group a pick list into stops: parcels in the same bin are one stop. */
export function pickStops(parcels) {
  const stops = [];
  for (const r of parcels) {
    const code = r.location.code, last = stops[stops.length - 1];
    if (last && last.code === code) last.parcels.push(r); else stops.push({ code, zone: r.location.zone, parcels: [r] });
  }
  return stops;
}
