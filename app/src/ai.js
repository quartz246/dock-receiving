// The hybrid split, measured on our bench (see /bench):
//   ON DEVICE (Gemini Nano via Firebase AI Logic): read the label. 4.3 s, names 30/30, suites 29/30.
//   IN CLOUD  (Gemini via Firebase AI Logic): judge the package. Nano under-rates damage and invents HS codes.
// Escalation is rule-based (suite not on file, tracking fails check, barcode disagrees), never the
// model's self-reported confidence, which Nano always puts at 0.7-0.95.
import { getGenerativeModel, InferenceMode, Schema } from 'firebase/ai';
import { ai, settings, cloudEnabled } from './firebase.js';
import { ragContext, RAG_PROMPT } from './htsRag.js';

const LABEL_PROMPT = `This is a photo of a shipping label on a parcel arriving at a package forwarding warehouse.
Read the label exactly. recipient = the person name under SHIP TO. suite = the customer suite/locker code line (like VBX-12345).
tracking = the tracking number without spaces. carrier = shipping company. sender = the FROM company name.
weight = weight with unit. fragile = true only if the label says FRAGILE.
label_found = true only if a shipping label is clearly visible and readable in this photo. If it is not (a dark, blurred or empty
photo, a room, a person, a box with no label), set label_found to false and leave every other field empty.
Never invent a name, a suite, a tracking number or a carrier: copy only what is printed on this label.`;

const labelJson = {
  type: 'object',
  properties: {
    label_found: { type: 'boolean' },
    carrier: { type: 'string' }, tracking: { type: 'string' }, recipient: { type: 'string' }, suite: { type: 'string' },
    street: { type: 'string' }, city: { type: 'string' }, state: { type: 'string' }, zip: { type: 'string' },
    sender: { type: 'string' }, weight: { type: 'string' }, fragile: { type: 'boolean' },
  },
  required: ['label_found', 'carrier', 'tracking', 'recipient', 'suite', 'zip', 'sender', 'weight', 'fragile'],
};

const labelSchema = Schema.object({
  properties: {
    label_found: Schema.boolean(),
    carrier: Schema.string(), tracking: Schema.string(), recipient: Schema.string(), suite: Schema.string(),
    street: Schema.string(), city: Schema.string(), state: Schema.string(), zip: Schema.string(),
    sender: Schema.string(), weight: Schema.string(), fragile: Schema.boolean(),
  },
  optionalProperties: ['street', 'city', 'state'],
});

const INSPECT_PROMPT = `You are the senior receiving inspector at a package forwarding warehouse that re-ships US purchases abroad.
Look at this photo of an incoming parcel (and its contents if open). Be strict about damage: crushed corners, torn tape,
holes, wet marks or anything spilling out are damage. If no parcel is visible, say so in contents and set condition to "no_parcel".
Return:
- condition: intact | minor_damage | major_damage | no_parcel
- damage_notes: short, concrete
- contents: what the item most likely is, from box print, brand, visible items or label; "unknown" if you cannot tell
- hs6: the 6-digit Harmonized System code for the contents (digits only), or "" if contents unknown
- handling: flags from fragile, liquid, lithium_battery, aerosol, perfume, magnet, heavy, oversize, perishable
- restricted: true if this is commonly prohibited or restricted for international air shipping (lithium batteries shipped alone, aerosols, perfume, flammables, weapons parts)
- packing: one sentence of packing instructions for the international leg (e.g. "repack in double-wall box with 5 cm padding")
- photos_needed: true if the customer should get damage photos before we ship
- customs_description: plain customs description for a CN23 form, specific about material and use (e.g. "Men's cotton T-shirts")
- quantity: estimated number of items inside, at least 1
- box_type: single_wall | double_wall | crate | original_box_ok, for repacking for the international leg
- void_fill: true if bubble wrap or void fill is needed
- pack_summary: one short sentence, e.g. "Double-wall box with bubble wrap; apply the UN3481 lithium label."
- size_class: small (fits in one hand) | medium (shoebox to carry-on) | large (bigger than a carry-on) | oversize (needs two people or a pallet), judged against the photo
- lithium: none | in_equipment | with_equipment | battery_only
- destination_verdict: allowed | restricted | prohibited, for air courier into the destination country, judged by that country's customs prohibitions and dangerous-goods rules
- destination_note: one sentence: why, and what document, license or carrier rule applies; "" if plainly allowed
Describe the goods inside, never the shipping box itself. If the box is sealed and nothing printed on it says what is inside,
set contents and customs_description to "unknown" and hs6 to "".`;

const inspectSchema = Schema.object({
  properties: {
    condition: Schema.enumString({ enum: ['intact', 'minor_damage', 'major_damage', 'no_parcel'] }),
    damage_notes: Schema.string(),
    contents: Schema.string(),
    hs6: Schema.string(),
    handling: Schema.array({ items: Schema.enumString({ enum: ['fragile', 'liquid', 'lithium_battery', 'aerosol', 'perfume', 'magnet', 'heavy', 'oversize', 'perishable'] }) }),
    restricted: Schema.boolean(),
    packing: Schema.string(),
    photos_needed: Schema.boolean(),
    customs_description: Schema.string(),
    quantity: Schema.integer(),
    size_class: Schema.enumString({ enum: ['small', 'medium', 'large', 'oversize'] }),
    box_type: Schema.enumString({ enum: ['single_wall', 'double_wall', 'crate', 'original_box_ok'] }),
    void_fill: Schema.boolean(),
    pack_summary: Schema.string(),
    lithium: Schema.enumString({ enum: ['none', 'in_equipment', 'with_equipment', 'battery_only'] }),
    destination_verdict: Schema.enumString({ enum: ['allowed', 'restricted', 'prohibited'] }),
    destination_note: Schema.string(),
  },
});

let labelModel, cloudLabelModel, inspectModel, draftModel, askModel;

export function buildModels() {
  const cloud = settings.cloud_model;
  // "Ask Dock": the worker's spoken questions about the warehouse. Short text in, short text out: on device first.
  askModel = getGenerativeModel(ai, {
    mode: InferenceMode.PREFER_ON_DEVICE,
    onDeviceParams: { createOptions: { expectedInputs: [{ type: 'text' }], expectedOutputs: [{ type: 'text', languages: ['en'] }], temperature: 0.2, topK: 3 } },
    inCloudParams: { model: cloud, generationConfig: { temperature: 0.2, maxOutputTokens: 120 } },
  });
  // Label read: on-device first. Falls back to cloud only if the device has no model.
  labelModel = getGenerativeModel(ai, {
    mode: InferenceMode.PREFER_ON_DEVICE,
    onDeviceParams: {
      createOptions: { expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }], temperature: 0.1, topK: 1 },
      promptOptions: { responseConstraint: labelJson },
    },
    inCloudParams: { model: cloud, generationConfig: { responseMimeType: 'application/json', responseSchema: labelSchema, temperature: 0 } },
  });
  // Explicit cloud re-read, used only when the device read fails a rule and the worker allows it.
  cloudLabelModel = getGenerativeModel(ai, {
    mode: InferenceMode.ONLY_IN_CLOUD,
    inCloudParams: { model: cloud, generationConfig: { responseMimeType: 'application/json', responseSchema: labelSchema, temperature: 0 } },
  });
  // Package judgment: cloud. Works offline as a device draft, re-judged in the cloud when back online.
  inspectModel = getGenerativeModel(ai, {
    mode: InferenceMode.ONLY_IN_CLOUD,
    inCloudParams: { model: cloud, generationConfig: { responseMimeType: 'application/json', responseSchema: inspectSchema, temperature: 0 } },
  });
  draftModel = getGenerativeModel(ai, {
    mode: InferenceMode.ONLY_ON_DEVICE,
    onDeviceParams: {
      createOptions: { expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }], temperature: 0.1, topK: 1 },
      promptOptions: { responseConstraint: {
        type: 'object',
        properties: { condition: { type: 'string', enum: ['intact', 'minor_damage', 'major_damage', 'no_parcel'] }, contents: { type: 'string' }, handling: { type: 'array', items: { type: 'string' } } },
        required: ['condition', 'contents', 'handling'] } },
    },
  });
  return labelModel;
}

export async function deviceStatus() {
  if (!('LanguageModel' in self)) return 'unavailable';
  try {
    return await self.LanguageModel.availability({ expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }] });
  } catch { return 'unavailable'; }
}

export function warmDevice(onProgress) {
  try { labelModel.initializeDeviceModel?.(onProgress); } catch { /* older SDK */ }
}

const imagePart = (b64, mime = 'image/jpeg') => ({ inlineData: { data: b64, mimeType: mime } });

async function run(model, prompt, b64) {
  const t0 = performance.now();
  const res = await model.generateContent([prompt, imagePart(b64)]);
  const ms = Math.round(performance.now() - t0);
  const text = res.response.text();
  let data; try { data = JSON.parse(text); } catch { data = { _raw: text }; }
  return { data, ms, source: res.response.inferenceSource || 'in_cloud' };
}

export const readLabel = b64 => run(labelModel, LABEL_PROMPT, b64);
export const rereadLabelInCloud = b64 => run(cloudLabelModel, LABEL_PROMPT, b64);
// Quota errors (429 / RESOURCE_EXHAUSTED / "exceeded your current quota": the free tier for gemini-3.5-flash-lite is
// 500 requests per day per project) start ONE shared pause (the error's retryDelay, else 10 min): no retry, every cloud call fails at once,
// without a request, until it ends. Same rule as iOS CloudQuota.
export const cloudQuota = { until: 0, pauseMs: 600_000 };
export const isQuotaError = e => /\b429\b|RESOURCE_EXHAUSTED|exceeded your current quota/i.test(String(e?.message || e));
export const quotaPaused = () => Date.now() < cloudQuota.until;
// Seconds from the error's RetryInfo ("retryDelay": "38826s") or message ("Please retry in 38826.2s"), capped at 24 h.
export function retryDelayMs(e) {
  const t = String(e?.message || e) + ' ' + (() => { try { return JSON.stringify(e?.customErrorData || e?.details || ''); } catch { return ''; } })();
  const m = t.match(/retryDelay\W{0,4}(\d+(?:\.\d+)?)s/i) || t.match(/retry in (\d+(?:\.\d+)?)\s?s/i);
  return m ? Math.min(+m[1] * 1000, 86_400_000) : null;
}
export function tripQuota(e) {
  if (quotaPaused()) return;
  cloudQuota.until = Date.now() + (retryDelayMs(e) ?? cloudQuota.pauseMs);
  console.warn(`[Dock] cloud quota exhausted, re-checks paused until ${new Date(cloudQuota.until).toLocaleTimeString()}`);
}
// One retry on transient cloud errors (Gemini "high demand" 500/503) before the caller falls back to the device.
export const inspectInCloud = async (b64, country = 'unknown') => {
  if (quotaPaused()) throw new Error(`Gemini quota exhausted: cloud paused until ${new Date(cloudQuota.until).toLocaleTimeString()}`);
  try { return await run(inspectModel, `${INSPECT_PROMPT}\nDestination country: ${country}.`, b64); }
  catch (e) {
    if (isQuotaError(e)) { tripQuota(e); throw e; }
    if (!/\b(500|503)\b|INTERNAL|UNAVAILABLE|high demand|fetch/i.test(String(e?.message || e))) throw e;
    console.warn('cloud retry 1 after', String(e?.message || e).slice(0, 80));
    await new Promise(r => setTimeout(r, 1000));
    return run(inspectModel, `${INSPECT_PROMPT}\nDestination country: ${country}.`, b64);
  }
};
export const inspectDraftOnDevice = b64 => run(draftModel, 'Look at this parcel photo. condition: intact, minor_damage, major_damage or no_parcel. contents: likely item or unknown. handling: any of fragile, liquid, lithium_battery, heavy, oversize.', b64);

const ASK_PROMPT = `You are Dock, the voice assistant of a package forwarding warehouse receiving station.
Answer the dock worker in one or two short spoken sentences. Use only the inventory and current parcel below.
Say locations like "Large box floor, F L 07". If the answer is not in the data, say you don't know.`;

/** Answer a spoken question. Returns { text, ms, source }. */
export async function askDock(question, context) {
  const t0 = performance.now();
  const res = await askModel.generateContent(`${ASK_PROMPT}\n\nDATA:\n${JSON.stringify(context)}\n\nQUESTION: ${question}`);
  return { text: res.response.text().trim(), ms: Math.round(performance.now() - t0), source: res.response.inferenceSource || 'in_cloud' };
}

/**
 * HTS RAG, generate step: the model sees the goods and ONLY the retrieved passages, and must pick one of their codes
 * (schema enum) and cite rulings from them. Cloud Gemini through Firebase AI Logic first; Gemini Nano on the device
 * gets the same passages when the cloud is unreachable (PREFER_IN_CLOUD), or always in the device-only demo.
 */
export async function htsPickRag(goods, passages) {
  const codes = passages.map(p => p.hts_code);
  const json = { type: 'object', properties: {
    passage: { type: 'integer' }, hts_code: { type: 'string', enum: codes },
    rulings: { type: 'array', items: { type: 'string' } }, reason: { type: 'string' } }, required: ['passage', 'hts_code', 'rulings', 'reason'] };
  const model = getGenerativeModel(ai, {
    mode: cloudEnabled && !quotaPaused() ? InferenceMode.PREFER_IN_CLOUD : InferenceMode.ONLY_ON_DEVICE,
    onDeviceParams: { createOptions: { expectedInputs: [{ type: 'text' }], expectedOutputs: [{ type: 'text', languages: ['en'] }], temperature: 0.1, topK: 1 },
      promptOptions: { responseConstraint: json } },
    inCloudParams: { model: settings.cloud_model, generationConfig: { temperature: 0, responseMimeType: 'application/json', responseSchema: Schema.object({
      properties: { passage: Schema.integer(), hts_code: Schema.enumString({ enum: codes }), rulings: Schema.array({ items: Schema.string() }), reason: Schema.string() } }) } },
  });
  const t0 = performance.now();
  const res = await model.generateContent(`${RAG_PROMPT}\n\nGoods: ${goods}\n\nPassages:\n${ragContext(passages)}`)
    .catch(e => { if (isQuotaError(e)) tripQuota(e); throw e; });
  let data; try { data = JSON.parse(res.response.text()); } catch { data = null; }
  return { data, ms: Math.round(performance.now() - t0), source: res.response.inferenceSource || 'in_cloud' };
}
