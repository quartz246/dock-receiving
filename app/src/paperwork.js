// Shipment paperwork beyond the three standard documents, the same as the iPhone app (ios/Dock/Station.swift):
//   - the shipment checklist: Gemini, through Firebase AI Logic, lists what has to be done before the shipment leaves;
//     items the facts make mandatory are added by a rule if the model left them out;
//   - the dangerous goods sheet for a parcel with lithium batteries (Gemini drafts it from fixed lists of marks and rules);
//   - the export filing: a rule in the code decides whether one is needed (a line worth more than USD 2,500);
//     Gemini only prepares it. Nothing is filed from here, and no ITN is ever made up.
import { getGenerativeModel, InferenceMode, Schema } from 'firebase/ai';
import { ai, settings } from './firebase.js';

export const EEI_THRESHOLD = 2500;
export const DG_MARKS = ['Lithium battery mark with the UN number and a phone number', 'Class 9A lithium battery hazard label', 'Cargo Aircraft Only label'];
export const DG_CITATIONS = ['49 CFR 173.185', 'IATA DGR Packing Instruction 965', 'IATA DGR Packing Instruction 966', 'IATA DGR Packing Instruction 967',
  'IATA DGR Packing Instruction 968', 'IATA DGR Packing Instruction 969', 'IATA DGR Packing Instruction 970'];
export const BY = 'Gemini · Firebase AI Logic';

const e = list => Schema.enumString({ enum: list });
const checkSchema = Schema.object({ properties: { items: Schema.array({ items: Schema.object({ properties: {
  task: Schema.string({ description: 'What to do, as a short instruction, at most 12 words' }),
  why: Schema.string({ description: 'Why, from the facts given, at most 16 words' }),
  kind: e(['packing', 'label', 'document', 'filing', 'check']) } }) }) } });
const eeiSchema = Schema.object({ properties: {
  citation: e(['15 CFR 30.2(a)(1)', '15 CFR 30.2(a)(1)(iv)', 'to confirm']),
  licenseCode: e(['C33', 'to confirm']), exportInfoCode: e(['OS', 'GS', 'to confirm']), origin: e(['D', 'F', '?']),
  note: Schema.string({ description: 'One short sentence on what the filer must check before filing. No invented numbers.' }) } });
const dgSchema = Schema.object({ properties: {
  unNumber: e(['UN3480', 'UN3481', 'UN3090', 'UN3091', 'to confirm']),
  configuration: e(['batteries alone', 'packed with equipment', 'contained in equipment', 'to confirm']),
  packing: Schema.string({ description: 'How to pack it, at most 35 words' }),
  marks: Schema.array({ items: Schema.string() }),
  limits: Schema.string({ description: 'Limits that apply, at most 30 words; write to confirm where the watt-hour rating is not known' }),
  citations: Schema.array({ items: Schema.string() }) } });

/** One typed call to Gemini through Firebase AI Logic; up to three tries on a busy or dropped answer. */
async function ask(schema, system, prompt, what) {
  const model = getGenerativeModel(ai, { mode: InferenceMode.ONLY_IN_CLOUD, inCloudParams: { model: settings.cloud_model, systemInstruction: system,
    generationConfig: { responseMimeType: 'application/json', responseSchema: schema, temperature: 0 } } });
  let last;
  for (let n = 1; n <= 3; n++) {
    try { return JSON.parse((await model.generateContent(prompt)).response.text()); }
    catch (err) { last = err; console.warn(`[Dock] ${what}: try ${n} failed: ${String(err?.message || err).slice(0, 120)}`); if (/401|403|App Check|429|RESOURCE_EXHAUSTED/i.test(String(err?.message || err))) break; await new Promise(r => setTimeout(r, 800 * n)); }
  }
  throw last;
}

export const hasLithium = p => !!p.lithium && p.lithium !== 'none' || p.seen?.battery === 'lithium';
const words = s => String(s || '').replace(/_/g, ' ');

/** The rule: which lines are worth more than USD 2,500. Returns [{ n, p, value }] (n is the 1-based line number). */
export function eeiLines(parcels, values) { return parcels.map((p, i) => ({ n: i + 1, p, value: +values[p.rid] || 0 })).filter(l => l.value > EEI_THRESHOLD); }

/** Gemini prepares the export filing for the lines the rule selected. Returns { required, lines, prepared, ... }. */
export async function draftEEI(x, parcels, values, countryName) {
  const over = eeiLines(parcels, values);
  if (!over.length) { console.log('[Dock] EEI needed=false (no line over USD 2,500, rule in code)'); return null; }
  const d = { required: true, lines: over.map(l => l.n), rids: over.map(l => l.p.rid), prepared: false };
  const t0 = Date.now();
  const lines = over.map(l => `Line ${l.n}: ${l.p.customs_description || l.p.contents || 'goods to describe'}, quantity ${l.p.quantity || 1}, tariff number ${l.p.hts10 || l.p.hs6 || 'unknown'}, declared value USD ${Math.round(l.value)}`).join('\n');
  try {
    const r = await ask(eeiSchema, 'You help a small US freight forwarder prepare Electronic Export Information (EEI) for the Automated Export System. You suggest the codes; a person confirms them before filing. Never invent an ITN, an EIN or a licence number.',
      `Shipment from the United States to ${countryName}. These lines are each worth more than USD 2,500, so Electronic Export Information must be filed in the Automated Export System:\n${lines}\nPrepare the filing: the codes, the origin, the rule, and what the filer must check.`, 'EEI filing');
    Object.assign(d, r, { prepared: true, by: BY, ms: Date.now() - t0 });
  } catch (err) { d.error = String(err?.message || err).slice(0, 160); }
  console.log(`[Dock] EEI needed=true (rule in code: line over USD 2,500) lines=${d.lines.join(',')} prepared_by=${d.prepared ? d.by : 'nobody: could not prepare, retry'}`);
  return d;
}

/** The shipment checklist. Returns [{ task, why, kind, done, by }]. */
export async function draftChecklist(x, parcels, values, countryName, eeiNeeded, old = []) {
  const facts = parcels.map((p, i) => {
    const f = [`Parcel ${i + 1}: ${p.customs_description || p.contents || 'contents not analysed yet'}, quantity ${p.quantity || 1}`];
    if (p.weight_lb) f.push(`${Math.round(p.weight_lb * 10) / 10} lb`);
    if (p.hs6) f.push(`HS ${p.hs6}`);
    if (values[p.rid]) f.push(`declared value USD ${Math.round(values[p.rid])}`);
    if (p.condition && p.condition !== 'ok') f.push(`condition ${words(p.condition)}`);
    if (hasLithium(p)) f.push(`lithium batteries: ${words(p.lithium && p.lithium !== 'none' ? p.lithium : 'seen on the box')}${p.seen?.un ? ` (${p.seen.un})` : ''}`);
    if (p.pack_summary) f.push(`packing note: ${p.pack_summary}`);
    if (p.destination_verdict) f.push(`destination check: ${p.destination_verdict}`);
    return f.join('; ');
  }).join('\n');
  const dg = parcels.some(hasLithium), t0 = Date.now();
  let items = [];
  try {
    const r = await ask(checkSchema, 'You write the pre-shipment checklist for a small US shipper: packing, marks and labels, documents, filings and checks, from the facts given only. Each item is one action a worker can tick off. Do not invent regulations, numbers or fees. A person confirms everything.',
      `Shipment from the United States to ${countryName}, ${parcels.length} parcel${parcels.length === 1 ? '' : 's'}:\n${facts}\nExport filing (EEI) in AES: ${eeiNeeded ? 'needed, a line is over USD 2,500' : 'not needed for value'}.\nDocuments the app has drafted: commercial invoice, packing list, customs declaration${eeiNeeded ? ', AES export filing' : ''}${dg ? ', dangerous goods sheet' : ''}.\nWrite the checklist for this shipment, in the order the work is done, 4 to 9 items.`, 'shipment checklist');
    items = (r.items || []).slice(0, 10).map(i => ({ task: i.task, why: i.why, kind: i.kind, done: false, by: BY }));
  } catch (err) { console.warn('[Dock] checklist not built by Gemini:', String(err?.message || err).slice(0, 120)); }
  const fromModel = items.length, has = ws => items.some(i => ws.some(w => i.task.toLowerCase().includes(w)));
  if (dg && !has(['lithium', 'battery'])) items.push({ task: 'Apply the lithium battery mark and check the dangerous goods sheet', why: 'a parcel holds lithium batteries', kind: 'label', done: false, by: 'rule' });
  if (eeiNeeded && !has(['eei', 'aes', 'export filing', 'electronic export'])) items.push({ task: 'File the export filing (EEI) in AES and write the ITN on the invoice', why: 'a line is worth more than USD 2,500', kind: 'filing', done: false, by: 'rule' });
  if (parcels.some(p => p.destination_verdict === 'restricted') && !has(['restrict', 'destination'])) items.push({ task: 'Check the destination restriction before shipping', why: 'a parcel is restricted at the destination', kind: 'check', done: false, by: 'rule' });
  const was = Object.fromEntries(old.map(i => [i.task, i.done]));
  for (const i of items) i.done = !!was[i.task];
  console.log(`[Dock] checklist suite=${x.suite} items=${items.length} from_gemini=${fromModel} added_by_rule=${items.length - fromModel} ms=${Date.now() - t0}`);
  return items;
}

/** Gemini drafts the dangerous goods sheet for one parcel; marks and rules outside the app's lists are dropped. */
export async function draftDG(p, countryName) {
  const t0 = Date.now(), keep = (got, allowed) => allowed.filter(a => (got || []).some(g => String(g).trim().toLowerCase() === a.toLowerCase()));
  const r = await ask(dgSchema, "You prepare a draft dangerous goods sheet for a parcel that contains lithium cells or batteries, for a small US shipper. Use only the marks and rules listed in the prompt, copied exactly. Do not invent section numbers, watt-hour ratings or phone numbers. Where a fact is not known, write 'to confirm'. A person confirms every item before shipping.",
    `Parcel leaving the United States for ${countryName} by air or ground. Goods: ${p.customs_description || p.contents || 'goods with lithium batteries'}. Lithium battery status seen on the photo: ${words(p.lithium && p.lithium !== 'none' ? p.lithium : 'lithium battery mark on the box')}.\nMarks you may choose from:\n${DG_MARKS.map(m => '- ' + m).join('\n')}\nRules you may cite:\n${DG_CITATIONS.map(m => '- ' + m).join('\n')}\nPrepare the dangerous goods sheet for this parcel.`, 'dangerous goods sheet');
  const marks = keep(r.marks, DG_MARKS), citations = keep(r.citations, DG_CITATIONS);
  return { un: r.unNumber, configuration: r.configuration, packing: r.packing, limits: r.limits, marks, citations,
    dropped: (r.marks || []).length - marks.length + (r.citations || []).length - citations.length, by: BY, ms: Date.now() - t0 };
}

/** The two extra documents in the same shape as the standard ones (office.js buildDocs). */
export function eeiDoc(x, d, parcels, values, dest, shipper, date) {
  const over = eeiLines(parcels, values);
  return { id: `S-${x.suite}-aes`, title: 'AES export filing (EEI) · prepared, not filed', boxes: [['Reference', 'S-' + x.suite], ['Date', date], ['U.S. principal party in interest', shipper], ['Country of ultimate destination', dest],
    ['Why it is needed', `A line is worth more than USD 2,500 (${d.citation || '15 CFR Part 30, to confirm'})`], ['Licence code', d.licenseCode || 'to confirm'], ['Export information code', d.exportInfoCode || 'to confirm'], ['ITN', 'issued by AES when the filing is accepted']],
    columns: ['Line', 'Description of goods', 'Qty', 'Schedule B / HTS', 'Value USD', 'Origin (D/F)'], rows: over.map(l => [l.n, l.p.customs_description || '', l.p.quantity || 1, l.p.hts10 || l.p.hs6 || 'to confirm', Math.round(l.value), d.origin || '?']),
    remarksTitle: 'BEFORE FILING', remarks: [d.note || 'Prepared by rule; the codes could not be suggested. Retry, or fill them in by hand.', 'Codes are suggestions. A person confirms each one before filing in AES.'], fields: ['EIN of the exporter', 'Filed by and date'] };
}
export function dgDoc(x, p, d, dest, date) {
  return { id: `S-${x.suite}-dg-${p.rid}`, title: 'Dangerous goods sheet · lithium batteries', boxes: [['Reference', 'S-' + x.suite], ['Date', date], ['Receipt', p.rid], ['Country of destination', dest],
    ['UN number', d.un || 'to confirm'], ['How the batteries are shipped', d.configuration || 'to confirm']],
    columns: ['Goods', 'Packing'], rows: [[p.customs_description || p.contents || '', d.packing || 'to confirm']],
    remarksTitle: 'MARKS, LIMITS AND RULES', remarks: [...(d.marks.length ? d.marks.map(m => 'Mark: ' + m) : ['Marks: to confirm']), 'Limits: ' + (d.limits || 'to confirm'), 'Rules relied on: ' + (d.citations.join('; ') || 'to confirm'), 'Draft. A person confirms every item before shipping.'], fields: ['Checked by', 'Emergency phone number on the mark'] };
}
