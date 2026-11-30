// Dock: receiving station. Scan (device) → Inspect (cloud) → Put away (rules + live Firestore inventory) → Done.
import { readBarcodes } from 'zxing-wasm/full';
import { collection, doc, setDoc, getDoc, updateDoc, writeBatch, onSnapshot, query, where, getDocs, serverTimestamp } from 'firebase/firestore';
import { cloudEnabled, db, signIn, loadSettings, settings, wcol, wdoc, warehouseLabel } from './firebase.js';
import { buildModels, deviceStatus, warmDevice, readLabel, rereadLabelInCloud, inspectInCloud, inspectDraftOnDevice, askDock, htsPickRag, quotaPaused, cloudQuota } from './ai.js';
import { fixTracking, matchCustomer, escalations, shipLabels, htsClassify, loadHtsRag, pounds, packingPlan } from './rules.js';
import { DEFAULT_LAYOUT, ZONES, assignLocation, receiptId } from './warehouse.js';
import { readyShipments, pickStops, pickOrder } from './shipping.js';
import { draftChecklist, draftDG, draftEEI, eeiDoc, dgDoc, hasLithium } from './paperwork.js';
import { buildDocs, paper as paperHtml } from './office.js';
import { fit, showPaper } from './fit.js';
import { receivingLabelHtml, contentsLabelHtml, printLabels, previewDoc, shortName } from './labels.js';
import { announce, speak, codeClips, repeat, setVoice, voiceEnabled, parseCommand, listen, canListen, loadBank, unlockAudio } from './voice.js';
setVoice(false);      // this app does not speak: text and cards only
document.getElementById('station').textContent = warehouseLabel();

const $ = id => document.getElementById(id);
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const today = new Date().toISOString().slice(0, 10);

// ---------- state ----------
const S = {
  step: 'scan', labelB64: null, label: null, labelSource: null, labelMs: 0, match: null, barcode: null, why: [],
  pkg: null, pkgSource: null, pkgMs: 0, hts: null, htsPick: null, loc: null, rec: null, busy: false,
};
let customers = [], layout = DEFAULT_LAYOUT, inStock = [], todayList = [], deviceState = 'unknown';
const queue = []; // parcels inspected offline, re-judged in the cloud when back online
const stats = JSON.parse(localStorage.getItem('dock.stats') || '{"device":0,"cloud":0,"pii":0,"labelMs":[]}');
const saveStats = () => localStorage.setItem('dock.stats', JSON.stringify(stats));
const count = (source, ms, isLabel) => { source === 'on_device' ? stats.device++ : stats.cloud++; if (isLabel && ms) stats.labelMs.push(ms); saveStats(); renderMeters(); };

const known = () => S.match && ['match', 'corrected'].includes(S.match.status);
const country = () => S.match?.customer?.country || 'unknown';
const COUNTRY_NAME = { NG: 'Nigeria', DE: 'Germany', AU: 'Australia', AE: 'United Arab Emirates', BR: 'Brazil', JP: 'Japan', IN: 'India', FR: 'France', SA: 'Saudi Arabia', CA: 'Canada', MX: 'Mexico', KR: 'South Korea', ZA: 'South Africa', IL: 'Israel', GB: 'United Kingdom' };
const countryName = c => COUNTRY_NAME[c] || c;
const custName = () => S.match?.customer?.name || S.label?.recipient || '';

// ---------- camera ----------
let stream;
async function startCamera() {
  try {
    stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment', width: { ideal: 1920 }, height: { ideal: 1440 } }, audio: false });
    $('video').srcObject = stream; await $('video').play(); showLive();
  } catch { $('hint').textContent = 'No camera here: upload a photo or use a sample'; }
}
function showLive() { if (!stream) return showPreview(); $('video').hidden = false; $('still').hidden = true; $('viewer').classList.remove('has-still'); }
function showStill(b64) { $('still').src = 'data:image/jpeg;base64,' + b64; $('still').hidden = false; $('video').hidden = true; $('viewer').classList.add('has-still'); }
/** True when a photo shows nothing: too dark or one flat colour (lens covered, phone face down). Checked before any AI call. */
function blankPhoto(canvas) {
  const t = document.createElement('canvas'); t.width = 48; t.height = 36; const g = t.getContext('2d'); g.drawImage(canvas, 0, 0, 48, 36);
  const d = g.getImageData(0, 0, 48, 36).data; let sum = 0, sq = 0; const n = d.length / 4;
  for (let i = 0; i < d.length; i += 4) { const y = 0.299 * d[i] + 0.587 * d[i + 1] + 0.114 * d[i + 2]; sum += y; sq += y * y; }
  const mean = sum / n, sd = Math.sqrt(Math.max(0, sq / n - mean * mean));
  return mean < 22 || sd < 9;
}
function frameToB64() {
  const v = $('video'); if (!v.videoWidth) { toast('The camera is not ready yet'); return null; }
  const c = document.createElement('canvas'); const s = Math.min(1, 1280 / v.videoWidth);
  c.width = v.videoWidth * s; c.height = v.videoHeight * s; c.getContext('2d').drawImage(v, 0, 0, c.width, c.height);
  if (blankPhoto(c)) { showResult(S.step === 'scan' ? 'label' : 'parcel', false, 'The camera sees nothing', ['Too dark, or the lens is covered. Point it at the ' + (S.step === 'scan' ? 'label' : 'parcel') + ' and snap again.'], 'none', 0); return null; }
  return c.toDataURL('image/jpeg', 0.88).split(',')[1];
}
async function blobToB64(blob) {
  const bmp = await createImageBitmap(blob); const s = Math.min(1, 1280 / Math.max(bmp.width, bmp.height));
  const c = document.createElement('canvas'); c.width = bmp.width * s; c.height = bmp.height * s; c.getContext('2d').drawImage(bmp, 0, 0, c.width, c.height);
  return c.toDataURL('image/jpeg', 0.88).split(',')[1];
}

// ---------- step machine ----------
const STEPS = ['scan', 'inspect', 'putaway', 'done'];
function setStep(step) {
  clearResult();
  S.step = step;
  const i = STEPS.indexOf(step);
  document.querySelectorAll('#stepper li').forEach((li, j) => { li.classList.toggle('active', j === i); li.classList.toggle('done', j < i); });
  const capture = step === 'scan' || step === 'inspect';
  if (capture) $('putCard').hidden = true; else if (step === 'putaway' && S.loc) $('putCard').hidden = false;
  $('captureBar').hidden = !capture; $('viewer').hidden = !capture;
  $('viewer').classList.toggle('compact', step === 'inspect');
  $('primary').textContent = { scan: 'Snap label', inspect: 'Snap parcel', putaway: 'Confirm put away', done: 'Next parcel' }[step];
  $('goShip').hidden = step !== 'done';
  if (capture) { hint(step === 'scan' ? 'Point at the shipping label' : 'Show the whole parcel, label side up'); showLive(); }
  updatePrimary();
}
function hint(t, spinning = false) { $('hint').innerHTML = (spinning ? '<span class="spin"></span>' : '') + esc(t); }
function setBusy(on, msg) { S.busy = on; if (on && msg) hint(msg, true); $('shutter').disabled = on; $('sample').disabled = on; updatePrimary(); }
function updatePrimary() { $('primary').disabled = S.busy || (S.step === 'scan' && !$('consent').hidden); }

// ---------- after each snap: what was read, which AI read it, and a Next button ----------
function aiLine(source, ms) {
  const t = ms ? ` · ${(ms / 1000).toFixed(1)} s` : '';
  return { on_device: `Read on this device · Gemini Nano · Firebase AI Logic${t}`, in_cloud: `Read by Gemini in the cloud · Firebase AI Logic${t}`,
    queued: 'Quick look on this device · checked by Gemini when online', none: 'Checked on this phone · no AI call made' }[source] || 'Not read';
}
function showResult(kind, ok, title, lines, source, ms) {
  S.review = { kind, ok };
  const el = $('result'); el.hidden = false; el.className = 'result ' + (ok ? 'ok' : 'bad');
  el.innerHTML = `<div class="ai ${esc(source || '')}"><span>${ok ? '✓' : '!'}</span>${esc(aiLine(source, ms))}</div><div class="rt">${esc(title)}</div>` +
    lines.filter(Boolean).map(l => `<div class="rl">${esc(l)}</div>`).join('');
  $('hint').hidden = true; $('viewer').classList.remove('compact');
  $('putCard').hidden = true;                    // shown on the next screen, never under the photo
  $('primary').textContent = ok ? (kind === 'label' ? 'Next: snap the parcel  →' : 'Next: put it away  →') : (kind === 'label' ? 'Retake the label' : 'Retake the parcel');
  updatePrimary();
}
function clearResult() { S.review = null; $('result').hidden = true; $('hint').hidden = false; }
function next() {
  const r = S.review; clearResult();
  if (!r.ok) { setStep(S.step); return; }                                // retake: back to the live camera, same step
  setStep(r.kind === 'label' ? 'inspect' : 'putaway');
}

function take(b64) { if (!b64 || S.busy) return; if (S.review) clearResult(); if (S.step === 'scan') doLabel(b64); else if (S.step === 'inspect') doParcel(b64); }

// ---------- 1 · scan label (on device) ----------
async function doLabel(b64) {
  resetCards(); S.labelB64 = b64; showStill(b64); setBusy(true, deviceState === 'available' ? 'Reading the label on this device…' : 'Gemini is reading the label…');
  const [res, codes] = await Promise.all([
    readLabel(b64).catch(e => ({ data: { _raw: String(e) }, ms: 0, source: 'error' })),
    readBarcodes(Uint8Array.from(atob(b64), c => c.charCodeAt(0)), { formats: ['Code128', 'DataMatrix', 'PDF417', 'QRCode'], tryHarder: true }).catch(() => []),
  ]);
  if (res.source !== 'error') count(res.source, res.ms, true);
  if (res.source === 'in_cloud') stats.pii++;
  applyLabel(res, codes.find(c => c.isValid)?.text || null);
}

function applyLabel(res, barcode) {
  const l = res.data; S.labelSource = res.source; S.labelMs = res.ms;
  if (l && !l._raw) for (const k of Object.keys(l)) if (l[k] === 'null' || l[k] === null) l[k] = '';      // a model may write the word null
  if (l && !l._raw) l.tracking = fixTracking(l.carrier, l.tracking);
  S.label = l; S.barcode = barcode;
  S.match = l && !l._raw ? matchCustomer(customers, l.suite, l.recipient) : { status: 'unknown' };
  if (S.match.status === 'corrected') l.suite = S.match.customer.suite;
  S.why = l && !l._raw ? escalations({ label: l, customerMatch: S.match, barcode }) : ['label unreadable'];
  renderCustomer(res);
  setBusy(false);
  const offerCloud = S.why.length && res.source !== 'in_cloud' && cloudEnabled && settings.cloud_label_reread !== 'never';
  $('consent').hidden = !offerCloud; updatePrimary();
  if (offerCloud && settings.cloud_label_reread === 'always') return $('consentYes').click();
  // The suite, never the name, is spoken on the floor.
  const status = { match: 'on_file', corrected: 'on_file', unknown: 'not_on_file', name_mismatch: 'name_mismatch' }[S.match.status];
  const extra = S.why.some(w => /tracking|barcode/.test(w)) ? ['check_label'] : [];
  if (!l || l._raw) announce(['unreadable'], 'Label unreadable. Try again.');
  else announce(['suite', ...codeClips(l.suite), status, ...extra], `Suite ${l.suite}. ${S.why.length ? 'Check: ' + S.why.join(', ') : 'Customer on file'}.`);
  const unreadable = !l || l._raw || l.label_found === false || (!l.suite && !l.tracking);
  if (unreadable) showResult('label', false, 'No shipping label read in that photo', ['Point the camera at the label and snap again.'], res.source, res.ms);
  else showResult('label', true, `${custName() || 'Name not read'} · Suite ${l.suite || '—'}`, [known() ? `✓ Customer on file  →  ${countryName(country())}` : '✗ Suite not on file: the parcel goes to hold',
    [l.carrier, l.tracking].filter(Boolean).join(' · '), S.why.length ? 'Check: ' + S.why.join(' · ') : ''], res.source, res.ms);
  if (offerCloud && !unreadable) {        // the cloud re-read question sits on the result, not in a card below
    const a = document.createElement('div'); a.className = 'act';
    a.innerHTML = '<button class="btn">Re-read with Gemini</button><button class="btn primary">Continue</button>';
    a.children[0].onclick = () => $('consentYes').click(); a.children[1].onclick = () => { $('consentNo').click(); next(); };
    $('result').appendChild(a);
  }
}

function renderCustomer(res) {
  const l = S.label || {}; $('custCard').hidden = false;
  if (S.labelB64) { $('labelThumb').src = 'data:image/jpeg;base64,' + S.labelB64; $('labelThumb').hidden = false; }
  srcBadge($('labelSrc'), res.source, res.ms);
  $('custName').textContent = custName() || '—';
  $('custSuite').textContent = l.suite || '—';
  $('custDest').textContent = known() ? '→ ' + countryName(country()) : '';
  const m = S.match;
  $('custStatus').className = 'tag ' + m.status;
  $('custStatus').textContent = { match: '✓ Customer on file', corrected: `✓ Suite corrected from ${m.from}`, unknown: '✗ Suite not on file', name_mismatch: '✗ Name does not match suite' }[m.status];
  const bc = S.barcode && l.tracking && S.barcode.replace(/\W/g, '').includes(l.tracking) ? '  ✓ barcode' : '';
  $('labelFields').innerHTML = [['Carrier', l.carrier], ['Tracking', (l.tracking || '') + bc], ['From', l.sender], ['Weight', l.weight], ['Fragile', l.fragile ? 'YES' : 'no']]
    .map(([k, v]) => `<dt>${k}</dt><dd>${esc(v || '—')}</dd>`).join('');
  $('labelWhy').hidden = !S.why.length; $('labelWhy').textContent = 'Check: ' + S.why.join(' · ');
}

// ---------- 2 · inspect parcel (cloud) ----------
async function doParcel(b64) {
  showStill(b64); thumbOf(b64).then(t => S.thumb = t);
  let r;
  if (!cloudEnabled) {
    setBusy(true, 'Offline: quick look on this device…');
    r = await inspectDraftOnDevice(b64).catch(() => null);
    if (r) { count(r.source, 0, false); r = { ...r, source: 'queued', data: { ...r.data, preliminary: true } }; queue.push({ b64, ridRef: () => S.rec?.rid }); }
  } else {
    setBusy(true, 'Gemini is checking the parcel…');
    r = await inspectInCloud(b64, country()).catch(e => { console.error(e); return null; });
    if (r) count(r.source, 0, false);
    else { // cloud down after a retry: quick on-device look, preliminary only, re-checked in the cloud later
      setBusy(true, 'Cloud busy: quick look on this device…');
      r = await inspectDraftOnDevice(b64).catch(() => null);
      if (r) { count(r.source, 0, false); r = { ...r, source: 'queued', data: { ...r.data, preliminary: true } }; queue.push({ b64, ridRef: () => S.rec?.rid }); clearTimeout(drainTimer); drainTimer = setTimeout(drainQueue, quotaPaused() ? cloudQuota.until - Date.now() + 5000 : 30000); }
    }
  }
  setBusy(false);
  if (!r || r.data?._raw) { showResult('parcel', false, 'Could not check the parcel', ['Try another photo of the whole box.'], r?.source, r?.ms); announce(['inspect_failed'], 'Could not inspect. Try another photo.'); return; }
  S.pkg = r.data; S.pkgSource = r.source; S.pkgMs = r.ms;
  if (S.pkg.condition === 'no_parcel') {
    // No box in the photo: never put anything away. Stay on Inspect and ask for a retake.
    renderParcel(); showResult('parcel', false, 'No box in that photo', ['Show the whole parcel, label side up, and snap again.'], S.pkgSource, S.pkgMs); announce(['no_parcel'], 'No parcel in the photo.');
    toast('No box in that photo. Retake it.'); return;
  }
  renderParcel(); renderContents(); renderPack();
  computePutaway();
  const marks0 = shipLabels({ weight: S.label?.weight, fragile: S.label?.fragile, pkg: S.pkg }).map(x => x.title);
  showResult('parcel', true, `${(S.pkg.condition || '').replace('_', ' ').replace(/^./, c => c.toUpperCase())} · ${S.pkg.contents || 'contents not seen'}`,
    [`Goes to ${ZONES[S.loc.zone].name} · ${S.loc.code}`, marks0.length ? 'Marks: ' + marks0.join(', ') : ''], S.pkgSource, S.pkgMs);
  const MARK_CLIP = { HEAVY: 'heavy', LITHIUM: 'lithium', FRAGILE: 'fragile', THIS: 'this_side_up' };
  const marks = shipLabels({ weight: S.label?.weight, fragile: S.label?.fragile, pkg: S.pkg }).map(x => MARK_CLIP[x.title.split(' ')[0]]).filter(Boolean);
  announce([S.pkg.condition, ...new Set(marks), 'z_' + S.loc.zone, ...codeClips(S.loc.code)],
    `${(S.pkg.condition || '').replace('_', ' ')}. ${marks.join(', ')}. ${ZONES[S.loc.zone].name}, ${S.loc.code}.`);
  if (r.source !== 'queued') customs();
}

function renderParcel() {
  const p = S.pkg; $('pkgCard').hidden = false;
  srcBadge($('pkgSrc'), S.pkgSource, S.pkgMs);
  $('cond').className = 'cond ' + p.condition; $('cond').textContent = (p.condition || '').replace('_', ' ').toUpperCase();
  $('damage').textContent = /^(none|n\/a|no damage\.?)$/i.test((p.damage_notes || '').trim()) ? '' : p.damage_notes || '';
  $('pkgFields').innerHTML = [['Contents', p.contents], ['Size', p.size_class], ['Packing', p.packing]].map(([k, v]) => v ? `<dt>${k}</dt><dd>${esc(v)}</dd>` : '').join('');
  $('applyLabels').innerHTML = shipLabels({ weight: S.label?.weight, fragile: S.label?.fragile, pkg: p }).map(l => `<span class="${l.color}" title="${esc(l.detail)}">${esc(l.title)}</span>`).join('');
}

async function customs() {
  const p = S.pkg; $('customsCard').hidden = false;
  const v = p.destination_verdict || '';
  $('verdict').className = 'verdict ' + v; $('verdict').textContent = v ? `${v.toUpperCase()} → ${country()}` : '';
  $('customsFields').innerHTML = [['Goods', p.customs_description], ['Qty', p.quantity], ['Lithium', (p.lithium || 'none').replace('_', ' ')]].map(([k, val]) => `<dt>${k}</dt><dd>${esc(val ?? '—')}</dd>`).join('');
  $('destNote').textContent = p.destination_note || '';
  $('htsList').innerHTML = '<span class="muted"><span class="spin"></span>Looking up HTS code…</span>'; $('htsNote').textContent = '';
  S.hts = await htsClassify(p.customs_description || p.contents, p.hs6, htsPickRag);
  S.htsPick = S.hts?.lines?.[0] || null;
  renderHts(); renderContents(); refreshPreview();
}
function renderHts() {
  const h = S.hts;
  if (!h || !h.lines.length) {
    $('htsList').innerHTML = ''; $('htsNote').className = 'note warn';
    $('htsNote').textContent = h ? 'No HTS lines found: classify by hand.' : `HTS data not loaded: using Gemini HS-6 ${S.pkg?.hs6 || '—'}`; $('ragSteps').innerHTML = ''; return;
  }
  $('htsList').innerHTML = h.lines.map((c, i) => `<button data-i="${i}" class="${c === S.htsPick ? 'on' : ''}"><span class="radio"></span><span><b>${esc(c.hts_code)}</b><small>${esc(c.description)}</small>${c.rulings?.length ? `<small class="mono">CBP ${esc(c.rulings.slice(0, 3).join(', '))}</small>` : ''}</span><i>${esc(c.duty_rate || '')}</i></button>`).join('');
  $('htsList').querySelectorAll('button').forEach(b => b.onclick = () => { S.htsPick = h.lines[+b.dataset.i]; renderHts(); refreshPreview(); });
  $('htsNote').className = 'note ' + (h.agrees ? 'ok' : 'warn');
  $('htsNote').textContent = h.agrees ? '✓ CBP rulings classifier agrees with Gemini' : '⚠ Rulings classifier disagrees with Gemini: confirm the code';
  const t = h.rag, cite = t?.cited?.length ? ` citing ruling ${t.cited.slice(0, 2).join(', ')}` : '';
  $('ragSteps').innerHTML = !t?.n ? '' : [`Retrieved ${t.n} passages on device in ${t.retrieveMs} ms`,
    t.source === 'in_cloud' ? `Gemini · Firebase AI Logic picked HTS ${t.pick}${cite} · ${(t.generateMs / 1000).toFixed(1)} s`
      : t.source ? `Gemini Nano on device picked HTS ${t.pick}${cite} · ${(t.generateMs / 1000).toFixed(1)} s`
      : t.rejected ? `Model's code was not in the passages: rulings classifier top pick ${t.pick}` : `No model: rulings classifier top pick ${t.pick}`]
    .map(x => `<div>${esc(x)}</div>`).join('');
}

// ---------- 3 · put away (rules + live inventory) ----------
function computePutaway() {
  S.loc = assignLocation({ suite: S.label?.suite, known: known(), weightLb: pounds(S.label?.weight), pkg: S.pkg }, inStock, layout);
  const z = ZONES[S.loc.zone];
  $('putCard').hidden = false;
  $('loc').style.background = z.color; $('locZone').textContent = z.name; $('locCode').textContent = S.loc.code;
  $('putZone').textContent = z.name; $('putZone').style.color = z.color;
  $('putWhy').innerHTML = S.loc.why.map(w => `<li>${esc(w)}</li>`).join('');
  $('locWhere').textContent = whereText(S.loc.code);
  zoomMap($('miniMap'), S.loc.code);
  S.rec = buildReceipt(S.rec?.rid);
  refreshPreview();
}

function buildReceipt(rid = receiptId()) {
  const l = S.label || {}, p = S.pkg || {};
  const status = { shelf: 'stored', floor: 'stored', dg: 'dg', cage: 'damage', hold: 'hold' }[S.loc.zone];
  return {
    rid, day: today, at: new Date().toISOString(), suite: l.suite || null, customer_status: S.match?.status || 'unknown', destination: country(),
    carrier: l.carrier || '', tracking: l.tracking || '', weight: l.weight || '', weight_lb: pounds(l.weight), sender: l.sender || '',
    label_source: S.labelSource, package_source: S.pkgSource, condition: p.condition || '', damage_notes: p.damage_notes || '', contents: p.contents || '',
    customs_description: p.customs_description || '', quantity: p.quantity ?? 1, size_class: p.size_class || '', lithium: p.lithium || 'none', hs6: p.hs6 || '',
    hts10: S.htsPick?.hts_code || '', hts_agrees_hs6: !!S.hts?.agrees, hts_rulings: S.htsPick?.rulings || [], destination_verdict: p.destination_verdict || '', handling: p.handling || [],
    labels: shipLabels({ weight: l.weight, fragile: l.fragile, pkg: p }).map(x => x.title), pack_summary: S.pack?.summary || '', box_type: S.pack?.box || '', battery_handling: S.pack?.battery || '', location: { zone: S.loc.zone, code: S.loc.code }, status, platform: 'web',
    customer_name: custName(), // printed on the label only; stripped before saving
  };
}

let previewSeq = 0;
async function refreshPreview() {
  if (!S.loc) return;
  S.rec = { ...buildReceipt(S.rec?.rid) };
  const seq = ++previewSeq, html = await receivingLabelHtml(S.rec).catch(e => `<p>${esc(e.message)}</p>`);
  if (seq !== previewSeq) return;
  const f = $('labelPreview'); f.srcdoc = previewDoc([html]).replace('--s,1', '--s,' + (f.clientWidth / 384 || 0.5));
}

async function confirmPutaway() {
  if (!S.rec || !S.pkg || S.pkg.condition === 'no_parcel') return announce(['nothing_to_put'], 'Nothing to put away yet.');
  const rec = { ...buildReceipt(S.rec.rid) };
  const { customer_name, ...stored } = rec; // never store the recipient's name; the suite identifies the customer
  if (cloudEnabled) {
    // Not awaited: Firestore's persistent cache keeps the write through dead spots and syncs when signal returns.
    setDoc(wdoc('receipts', rec.rid), { ...stored, has_photo: !!S.thumb, createdAt: serverTimestamp() }).catch(e => toast('Save failed: ' + e.code));
    if (S.thumb) setDoc(wdoc('photos', rec.rid), { rid: rec.rid, jpg: S.thumb, at: rec.at }).catch(e => console.warn('photo', e.code));
  } else {
    const all = JSON.parse(localStorage.getItem('dock.receipts') || '[]'); all.push(stored); localStorage.setItem('dock.receipts', JSON.stringify(all.slice(-1000))); loadLocal();
  }
  setStep('done');
  ['custCard', 'pkgCard', 'customsCard', 'putCard'].forEach(id => $(id).hidden = true);
  $('doneCard').hidden = false; $('doneText').textContent = `${rec.rid} → ${rec.location.code}`;
  $('doneSub').textContent = `${ZONES[rec.location.zone].name} · ${rec.suite || 'no suite'} · ${rec.condition.replace('_', ' ')}`;
  navigator.vibrate?.(60);
  announce(['stored', ...codeClips(rec.location.code)], `Stored. ${rec.location.code}.`);
  // no automatic jump: the worker reads where it went and taps Next parcel
}
let nextTimer;

function nextParcel() {
  Object.assign(S, { thumb: null, labelB64: null, label: null, match: null, barcode: null, why: [], pkg: null, hts: null, htsPick: null, loc: null, rec: null });
  resetCards(); setStep('scan');
}
function resetCards() { ['custCard', 'pkgCard', 'contentsCard', 'packCard', 'customsCard', 'putCard', 'doneCard'].forEach(id => $(id).hidden = true); $('consent').hidden = true; }

function markDamaged() {
  if (!S.pkg) return announce(['show_parcel'], 'Show me the parcel.');
  S.pkg = { ...S.pkg, condition: 'major_damage', photos_needed: true, damage_notes: S.pkg.damage_notes || 'Marked damaged by the worker' };
  renderParcel(); computePutaway(); if (S.step !== 'putaway') setStep('putaway');
  announce(['marked_damaged', 'z_' + S.loc.zone, ...codeClips(S.loc.code)], `Marked damaged. ${ZONES[S.loc.zone].name}, ${S.loc.code}.`);
}

async function printReceiving() { if (S.rec || todayList.length) printLabels([await receivingLabelHtml(S.rec || todayList[0])], 'Receiving label'); }
function printContents() { if (S.rec) printLabels([contentsLabelHtml(S.rec)], 'Contents label'); }

// ---------- warehouse map ----------
function occupancy() {
  const m = new Map();
  for (const r of inStock) if (r.location?.code) {
    const key = r.location.zone === 'shelf' ? r.location.code.split('-').slice(0, 2).join('-') : r.location.code;
    m.set(key, (m.get(key) || 0) + 1);
  }
  return m;
}
/** Where a location code is, in words: "Aisle E · Bay 7 · Level 1 (bottom shelf)". */
function whereText(code) {
  const m = /^([A-Z])-(\d\d)-(\d)$/.exec(code || '');
  if (m) { const lv = +m[3]; return `Aisle ${m[1]} · Bay ${+m[2]} · Level ${lv}${lv === 1 ? ' (bottom shelf)' : lv === layout.shelf.levels ? ' (top shelf)' : ''}`; }
  const f = /^([A-Z]{2})-(\d\d)$/.exec(code || ''); if (!f) return '';
  return { FL: 'Large box floor', DG: 'Dangerous goods cage', DC: 'Damage cage', HD: 'Compliance hold' }[f[1]] + ' · spot ' + (+f[2]);
}
/** A close-up of the one place a parcel goes or comes from, drawn big enough to read from arm's length:
 *  for a shelf, the aisle with its bay numbers and the level stack of the target bay; for the other zones, their numbered spots. */
function zoomMap(svg, code) {
  const out = [], Y = '#FFC800', INK = '#111418', EMPTY = '#E7EAEE';
  const m = /^([A-Z])-(\d\d)-(\d)$/.exec(code || '');
  if (m) {
    // phone-sized: the aisle's bays in two rows of six, the target bay's levels stacked beside them
    const bays = layout.shelf.bays, levels = layout.shelf.levels, cols = Math.ceil(bays / 2), bw = 52, bh = 52, g = 7, x0 = 58, tb = +m[2], tl = +m[3];
    out.push(`<text x="2" y="44" class="zl">${m[1]}</text><text x="2" y="70" class="zs">aisle</text>`);
    for (let b = 1; b <= bays; b++) {
      const on = b === tb, c = (b - 1) % cols, r = Math.floor((b - 1) / cols), x = x0 + c * (bw + g), y = r * (bh + g);
      out.push(`<rect x="${x}" y="${y}" width="${bw}" height="${bh}" rx="9" fill="${on ? Y : EMPTY}" ${on ? `stroke="${INK}" stroke-width="3.5"` : ''}/><text x="${x + bw / 2}" y="${y + bh / 2 + 9}" text-anchor="middle" class="${on ? 'zn on' : 'zn'}">${b}</text>`);
    }
    const lx = x0 + cols * (bw + g) + 18, gh = 2 * bh + g, lh = (gh - (levels - 1) * 5) / levels;
    for (let l = levels; l >= 1; l--) { const y = (levels - l) * (lh + 5), on = l === tl;
      out.push(`<rect x="${lx}" y="${y}" width="92" height="${lh}" rx="7" fill="${on ? Y : EMPTY}" ${on ? `stroke="${INK}" stroke-width="3.5"` : ''}/><text x="${lx + 46}" y="${y + lh / 2 + 6}" text-anchor="middle" class="${on ? 'zm on' : 'zm'}">Level ${l}</text>`); }
    const W = lx + 92, H = gh;
    svg.setAttribute('viewBox', `-2 -4 ${W + 6} ${H + 8}`);
  } else {
    const f = /^([A-Z]{2})-(\d\d)$/.exec(code || ''); const zone = f && { FL: 'floor', DG: 'dg', DC: 'cage', HD: 'hold' }[f[1]];
    const n = zone ? layout[zone].spots : 0, cols = Math.min(n, 8), w = 60, h = 48, g = 8, t = f ? +f[2] : 0;
    for (let i = 1; i <= n; i++) { const c = (i - 1) % cols, r = Math.floor((i - 1) / cols), on = i === t, x = c * (w + g), y = r * (h + g);
      out.push(`<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="8" fill="${on ? Y : EMPTY}" ${on ? `stroke="${INK}" stroke-width="3"` : ''}/><text x="${x + w / 2}" y="${y + h / 2 + 9}" text-anchor="middle" class="${on ? 'zn on' : 'zn'}">${i}</text>`); }
    svg.setAttribute('viewBox', `-4 -4 ${cols * (w + g) + 4} ${Math.ceil(n / cols) * (h + g) + 4}`);
  }
  svg.innerHTML = out.join('');
}

function drawMap(svg, targetCode, { onCell, targets } = {}) {
  const L = layout, occ = occupancy(), cw = 24, ch = 16, g = 3;
  const keyOf = c => c && /^[A-Z]-\d\d-\d$/.test(c) ? c.split('-').slice(0, 2).join('-') : c;
  const tKeys = new Set((targets || [targetCode]).filter(Boolean).map(keyOf)), tKey = { has: k => tKeys.has(k) };
  const out = [];
  const cell = (x, y, w, h, key, zone, cap) => {
    const n = occ.get(key) || 0, cls = ['cell', n ? 'used' : '', n >= cap ? 'full' : '', tKey.has(key) ? 'target' : ''].join(' ');
    out.push(`<rect class="${cls}" data-key="${key}" x="${x}" y="${y}" width="${w}" height="${h}" rx="3" style="${n || tKey.has(key) ? `fill:${ZONES[zone].color}` : ''}"><title>${key}: ${n}</title></rect>`);
  };
  // shelf: aisles x bays
  const sx = 16, sy = 14;
  out.push(`<text x="${sx}" y="10">CUSTOMER SHELVES</text>`);
  L.shelf.aisles.forEach((a, ai) => {
    out.push(`<text x="4" y="${sy + ai * (ch + g) + 11}">${a}</text>`);
    for (let b = 1; b <= L.shelf.bays; b++) cell(sx + (b - 1) * (cw + g), sy + ai * (ch + g), cw, ch, `${a}-${String(b).padStart(2, '0')}`, 'shelf', L.shelf.levels * L.shelf.perBin);
  });
  const fy = sy + L.shelf.aisles.length * (ch + g) + 18, fcols = 6, fw = 30, fh = 22;
  out.push(`<text x="${sx}" y="${fy - 5}">LARGE BOX FLOOR</text>`);
  for (let i = 1; i <= L.floor.spots; i++) { const c = (i - 1) % fcols, r = Math.floor((i - 1) / fcols); cell(sx + c * (fw + g), fy + r * (fh + g), fw, fh, `FL-${String(i).padStart(2, '0')}`, 'floor', 1); }
  const rx = sx + fcols * (fw + g) + 14, small = [['dg', 'DG', 'DANGEROUS GOODS'], ['cage', 'DC', 'DAMAGE CAGE'], ['hold', 'HD', 'HOLD']];
  small.forEach(([zone, pre, name], zi) => {
    const y = fy + zi * 34; out.push(`<text x="${rx}" y="${y - 3}">${name}</text>`);
    for (let i = 1; i <= L[zone].spots; i++) cell(rx + (i - 1) * 15, y, 12, 18, `${pre}-${String(i).padStart(2, '0')}`, zone, 1);
  });
  const H = Math.max(fy + Math.ceil(L.floor.spots / fcols) * (fh + g), fy + small.length * 34) + 4;
  const W = Math.max(sx + L.shelf.bays * (cw + g), rx + Math.max(...small.map(([z]) => L[z].spots)) * 15) + 4;
  svg.setAttribute('viewBox', `0 0 ${W} ${H}`); svg.innerHTML = out.join('');
  if (onCell) svg.querySelectorAll('rect').forEach(r => r.onclick = () => onCell(r.dataset.key));
}

let zoneOn = 'shelf';
function renderWarehouse() {
  const byZone = Object.fromEntries(Object.keys(ZONES).map(z => [z, inStock.filter(r => r.location?.zone === z)]));
  $('mapBanner').hidden = !mapFocus; if (mapFocus) $('mapBanner').textContent = mapFocus.label;
  $('zoneTiles').innerHTML = Object.entries(ZONES).map(([z, v]) => `<button class="ztile ${z === zoneOn && !mapFocus ? 'on' : ''}" data-z="${z}" style="--zc:${v.color}"><b>${byZone[z].length}</b><span>${v.name}</span></button>`).join('');
  $('zoneTiles').querySelectorAll('button').forEach(b => b.onclick = () => { zoneOn = b.dataset.z; mapFocus = null; $('zoneList').dataset.page = 0; renderWarehouse(); });
  const list = (mapFocus ? inStock.filter(r => mapFocus.codes.some(c => r.location?.code === c || r.location?.code?.startsWith(c + '-'))) : byZone[zoneOn])
    .slice().sort((a, b) => String(a.location?.code).localeCompare(String(b.location?.code)));
  $('zoneList').innerHTML = list.length ? list.map(r => `<li data-rid="${esc(r.rid)}"><span class="bigloc" style="--zc:${ZONES[r.location?.zone]?.color || '#999'}">${esc(r.location?.code || '')}</span><div><div class="l1">${esc(r.customs_description || r.contents || 'contents not checked yet')}</div><div class="l2">${esc(r.suite || '—')} · ${esc(r.rid)} · ${esc(whereText(r.location?.code))}</div></div></li>`).join('')
    : `<li class="emptyrow">Nothing in ${esc(ZONES[zoneOn].name.toLowerCase())}.</li>`;
  $('zoneList').querySelectorAll('li[data-rid]').forEach(li => li.onclick = () => openDetail(li.dataset.rid));
  $('stockCount').textContent = inStock.length || '';
  renderShip();
  if (S.step === 'putaway' && S.loc) zoomMap($('miniMap'), S.loc.code);
}
const row = r => `<li data-rid="${esc(r.rid)}"><div class="l1"><code>${esc(r.suite || '—')}</code>${esc(r.customs_description || r.contents || '')}</div>
  <span class="loccode" style="background:${ZONES[r.location?.zone]?.color || '#888'}">${esc(r.location?.code || '')}</span>
  <div class="l2">${esc(r.rid)} · ${esc((r.condition || '').replace('_', ' '))} · ${esc(r.destination || '')}${r.at ? ' · ' + new Date(r.at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : ''}</div></li>`;

function renderToday() {
  $('todayList').innerHTML = todayList.length ? todayList.map(row).join('') : '<li class="muted">Nothing received yet today.</li>';
  $('todayCount').textContent = todayList.length ? `· ${todayList.length}` : '';
  $('recvCount').textContent = todayList.length || '';
  $('doneList').innerHTML = todayList.slice(0, 4).map(row).join('');
}
function renderMeters() {
  $('mDevice').textContent = stats.device; $('mCloud').textContent = stats.cloud; $('mPII').textContent = stats.pii;
  const m = stats.labelMs.slice(-50); $('mAvg').textContent = m.length ? (m.reduce((a, b) => a + b, 0) / m.length / 1000).toFixed(1) + ' s' : '–';
}

// ---------- live data ----------
function subscribe() {
  if (!cloudEnabled) return loadLocal();
  const sortNew = a => a.sort((x, y) => String(y.at).localeCompare(String(x.at)));
  onSnapshot(query(wcol('receipts'), where('status', 'in', ['stored', 'dg', 'damage', 'hold'])), { includeMetadataChanges: true }, snap => {
    inStock = sortNew(snap.docs.map(d => d.data())); renderWarehouse();
    const pending = snap.metadata.hasPendingWrites;
    $('sync').textContent = pending ? (navigator.onLine ? 'Syncing…' : 'Offline · saved') : snap.metadata.fromCache ? 'Cached' : 'Live';
    $('sync').className = 'chip ' + (pending ? 'warn' : snap.metadata.fromCache ? '' : 'ok');
  }, e => { console.error(e); $('sync').textContent = 'Sync error'; $('sync').className = 'chip warn'; });
  onSnapshot(query(wcol('receipts'), where('day', '==', today)), snap => { todayList = sortNew(snap.docs.map(d => d.data())); renderToday(); });
}
function loadLocal() {
  const all = JSON.parse(localStorage.getItem('dock.receipts') || '[]');
  inStock = all.filter(r => ['stored', 'dg', 'damage', 'hold'].includes(r.status)).reverse();
  todayList = all.filter(r => r.day === today).reverse();
  $('sync').textContent = 'Local only'; $('sync').className = 'chip';
  renderWarehouse(); renderToday();
}
// One drain at a time for the whole queue. After a quota error it waits on the shared pause (ai.js cloudQuota) and
// sends nothing; each parcel gets at most 5 cloud attempts, then stays preliminary.
let draining = false, drainTimer = 0;
async function drainQueue() {
  if (draining) return; draining = true;
  try {
    while (navigator.onLine && cloudEnabled && queue.length) {
      if (quotaPaused()) { clearTimeout(drainTimer); drainTimer = setTimeout(drainQueue, cloudQuota.until - Date.now() + 5000 + Math.random() * 30000); break; }
      const q = queue.shift(); q.tries = (q.tries || 0) + 1;
      const r = await inspectInCloud(q.b64).catch(() => null);
      if (!r) {
        if (q.tries < 5) queue.unshift(q); else console.warn('[Dock] cloud re-check gave up after 5 attempts');
        if (quotaPaused()) continue; // schedules the one wake-up at the end of the pause
        clearTimeout(drainTimer); drainTimer = setTimeout(drainQueue, 60000); break;
      }
      count(r.source, 0, false);
    count(r.source, 0, false);
      const rid = q.ridRef(); if (rid) setDoc(wdoc('receipts', rid), { condition: r.data.condition, contents: r.data.contents, customs_description: r.data.customs_description, hs6: r.data.hs6, package_source: 'in_cloud' }, { merge: true });
    }
  } finally { draining = false; }
}

// ---------- voice ----------
async function talk() {
  const mic = $('mic'); if (mic.classList.contains('live')) return;
  $('voicePanel').hidden = false; $('heard').textContent = '';
  if (!canListen) { $('answer').textContent = 'Type a question or command.'; $('askInput').focus(); return; }
  mic.classList.add('live'); $('answer').textContent = 'Listening…';
  let heard = '';
  try { heard = await listen({ onPartial: t => $('heard').textContent = t }); }
  catch (e) { $('answer').textContent = e.message === 'not-allowed' ? 'Microphone blocked: allow it, or type below.' : 'Did not catch that. Type below or try again.'; }
  mic.classList.remove('live');
  if (!heard) { if ($('answer').textContent === 'Listening…') $('answer').textContent = 'Did not catch that.'; return; }
  handleUtterance(heard);
}

async function handleUtterance(heard) {
  $('voicePanel').hidden = false; $('heard').textContent = heard;
  const { cmd, text } = parseCommand(heard);
  const act = {
    confirm: () => S.step === 'putaway' ? confirmPutaway() : announce(['nothing_to_put'], 'Nothing to put away yet.'),
    next: () => nextParcel(), repeat: () => repeat(), print: () => printReceiving(), print_contents: () => printContents(),
    damaged: () => markDamaged(), cancel: () => { $('voicePanel').hidden = true; }, sample: () => $('sample').click(),
    next_shipment: () => { document.querySelector('.tabs button[data-tab="ship"]').click(); }, picked: () => shipAction(),
    show_map: () => showOnMap(heard),
    pack: () => { if (!S.pack) return announce(['show_parcel'], 'Show me the parcel.'); $('answer').textContent = S.pack.summary; speak(S.pack.summary, { force: true }); },
  }[cmd];
  if (act) { $('answer').textContent = '✓ ' + cmd.replace('_', ' '); act(); setTimeout(() => $('voicePanel').hidden = true, 1500); return; }
  $('answer').innerHTML = '<span class="spin"></span>Thinking…';
  try {
    askQuestion = text;
    const r = await askDock(text, askContext());
    $('answer').textContent = r.text;
    $('answer').insertAdjacentHTML('beforeend', ` <span class="src ${r.source}">${r.source === 'on_device' ? 'ON DEVICE' : 'CLOUD'} · ${(r.ms / 1000).toFixed(1)} s</span>`);
    count(r.source, 0, false); speak(r.text, { force: true });
  } catch (e) { console.error(e); $('answer').textContent = 'Could not answer right now.'; }
}
const COUNTRY = { NG: 'nigeria', DE: 'germany', AU: 'australia', AE: 'emirates|uae|dubai', BR: 'brazil', JP: 'japan', IN: 'india', FR: 'france',
  SA: 'saudi', CA: 'canada', MX: 'mexico', KR: 'korea', ZA: 'south africa', IL: 'israel', GB: 'britain|england|uk|united kingdom' };
/** Retrieval before generation: narrow the inventory to what the question names (country, suite, customer), so the small
 *  on-device model answers from a handful of rows instead of guessing across the whole building. */
function focusFor(q) {
  const t = String(q || '').toLowerCase();
  const cc = Object.entries(COUNTRY).filter(([, re]) => new RegExp(`\\b(${re})\\b`).test(t)).map(([c]) => c);
  const st = t.match(/\b[a-z]{2,4}[- ]?\d{4,6}\b|\b\d{4,6}\b/); const nq = st ? st[0].toUpperCase().replace(/[^A-Z0-9]/g, '') : '';
  const names = customers.filter(c => t.split(/\W+/).some(w => w.length >= 3 && c.name.toLowerCase().split(' ').includes(w))).map(c => c.suite);
  return r => (cc.length ? cc.includes(r.destination) : true) && (nq ? String(r.suite).replace(/[^A-Z0-9]/g, '').includes(nq) : true) && (names.length ? names.includes(r.suite) : true);
}
let askQuestion = '';
function askContext() {
  // Customer names stay on the device: include them only when the on-device model will answer.
  const names = deviceState === 'available' ? Object.fromEntries(customers.map(c => [c.suite, c.name])) : {};
  const f = focusFor(askQuestion), focused = inStock.filter(f);
  const stock = (focused.length && focused.length < inStock.length ? focused : inStock).slice(0, 120).map(r => ({ suite: r.suite, name: names[r.suite], where: `${ZONES[r.location?.zone]?.name} ${r.location?.code}`, condition: r.condition, goods: r.customs_description || r.contents, to: r.destination }));
  const current = S.label ? { suite: S.label.suite, name: names[S.label.suite], step: S.step, condition: S.pkg?.condition, goods: S.pkg?.customs_description, location: S.loc && `${ZONES[S.loc.zone].name} ${S.loc.code}`, checks: S.why } : null;
  const ready = shipments.slice(0, 10).map(x => ({ suite: x.suite, name: names[x.suite], to: x.country, parcels: x.parcels.length, pick: pickStops(x.parcels).map(st => st.code) }));
  return { current, in_stock: stock, ready_to_ship_in_pick_order: ready, received_today: todayList.length };
}

// ---------- ui plumbing ----------
function srcBadge(el, source, ms) {
  el.className = 'src ' + source;
  el.textContent = ({ on_device: 'ON DEVICE · GEMINI NANO', in_cloud: 'GEMINI · FIREBASE AI LOGIC', queued: 'ON DEVICE · PRELIMINARY' }[source] || 'NOT READ') + (ms ? ` · ${(ms / 1000).toFixed(1)} s` : '');
}
function toast(t) { const el = $('toast'); el.textContent = t; el.hidden = false; clearTimeout(toast.t); toast.t = setTimeout(() => el.hidden = true, 2600); }
const SPEAKER = on => `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 9v6h4l5 4V5L8 9z"/>${on ? '<path d="M16 9a4 4 0 0 1 0 6M18.5 6.5a8 8 0 0 1 0 11"/>' : '<path d="M17 9l5 6M22 9l-5 6"/>'}</svg>`;
function renderVoiceToggle() { $('voiceToggle').innerHTML = SPEAKER(voiceEnabled()); $('voiceToggle').setAttribute('aria-pressed', voiceEnabled()); }

$('shutter').onclick = () => snapSample();
$('file').onchange = async e => { const f = e.target.files[0]; if (f) take(await blobToB64(f)); e.target.value = ''; };
const SAMPLES = { scan: ['L03', 'L04', 'L05', 'L06', 'L07'], inspect: ['C01', 'pkg1', 'B01', 'pkg2', 'pkg3'] };
const sampleI = { scan: 0, inspect: 0 };
function sampleName() { const list = SAMPLES[S.step]; return list ? list[sampleI[S.step] % list.length] : null; }
function showPreview() {
  const n = sampleName(); if (!n || S.review) return;
  $('still').src = `/data/${n}.jpg`; $('still').hidden = false; $('video').hidden = true; $('viewer').classList.add('has-still');
  const list = SAMPLES[S.step];
  hint(`Sample ${S.step === 'scan' ? 'label' : 'parcel'} ${(sampleI[S.step] % list.length) + 1} of ${list.length} · tap Snap`);
}
async function snapSample() {
  const n = sampleName(); if (!n || S.busy) return;
  sampleI[S.step]++;
  take(await blobToB64(await (await fetch(`/data/${n}.jpg`)).blob()));
}
$('sample').textContent = 'Other sample';
$('sample').onclick = () => { if (S.busy) return; if (S.review) clearResult(); sampleI[S.step] = (sampleI[S.step] || 0) + 1; showPreview(); };
// logo menu: start over (this browser's progress only; the warehouse's stock is shared and stays)
$('brand').onclick = e => { e.stopPropagation(); $('brandMenu').hidden = !$('brandMenu').hidden; };
document.addEventListener('click', e => { if (!$('brandMenu').hidden && !$('brandMenu').contains(e.target)) $('brandMenu').hidden = true; });
$('startOver').onclick = () => {
  $('brandMenu').hidden = true;
  document.querySelectorAll('.sheetmodal, .docmodal').forEach(m => m.remove());
  for (const k in paperwork) delete paperwork[k];
  Object.assign(ship, { suite: null, stop: 0, picked: new Set(), phase: 'pick', last: '' });
  clearResult(); nextParcel();
  document.querySelector('.tabs button[data-tab="receive"]').click();
  toast('Started over · step 1');
};
$('goShip').onclick = () => document.querySelector('.tabs button[data-tab="ship"]').click();
$('primary').onclick = () => document.querySelector('.tabs button.active')?.dataset.tab === 'ship' ? shipAction() : S.review ? next() : ({ scan: () => snapSample(), inspect: () => snapSample(), putaway: confirmPutaway, done: nextParcel }[S.step])();
$('consentYes').onclick = async () => {
  $('consent').hidden = true; setBusy(true, 'Re-reading label in the cloud…');
  const r = await rereadLabelInCloud(S.labelB64).catch(() => null); setBusy(false);
  if (!r) return toast('Cloud re-read failed');
  stats.pii++; count(r.source, r.ms, false); applyLabel(r, S.barcode);
};
$('consentNo').onclick = () => { $('consent').hidden = true; updatePrimary(); };
$('printReceiving').onclick = printReceiving;
$('printContents').onclick = printContents;
$('mic').onclick = talk;
$('voiceClose').onclick = () => $('voicePanel').hidden = true;
$('askForm').onsubmit = e => { e.preventDefault(); const q = $('askInput').value.trim(); if (q) { $('askInput').value = ''; handleUtterance(q); } };
document.addEventListener('pointerdown', () => unlockAudio(), { once: true });
$('voiceToggle').onclick = () => { setVoice(!voiceEnabled()); renderVoiceToggle(); toast(voiceEnabled() ? 'Spoken feedback on' : 'Spoken feedback off'); };
document.querySelectorAll('.tabs button').forEach(b => b.onclick = () => {
  document.querySelectorAll('.tabs button').forEach(x => x.classList.toggle('active', x === b));
  document.querySelectorAll('.tab').forEach(t => t.classList.toggle('active', t.id === 'tab-' + b.dataset.tab));
  $('actionbar').hidden = !['receive', 'ship'].includes(b.dataset.tab); document.body.classList.toggle('nobar', $('actionbar').hidden);
  if (b.dataset.tab !== 'receive') $('goShip').hidden = true;
  if (b.dataset.tab === 'ship') { renderShip(); setShipPrimary(); } else if (b.dataset.tab === 'receive') setStep(S.step);
  if (b.dataset.tab === 'warehouse') renderWarehouse();
});
window.addEventListener('online', () => drainQueue());

// ---------- one screen, never a scroll: a list shows the rows that fit, and pages with ‹ › ----------
let fitting = false;
function fitList(ul) {
  if (!ul || !ul.offsetParent) return;
  fitting = true;
  ul.querySelector(':scope > .pager')?.remove();
  const items = [...ul.children]; items.forEach(li => li.hidden = false);
  const avail = ul.clientHeight, need = ul.scrollHeight;
  if (!items.length || need <= avail + 1) { fitting = false; return; }
  const gap = parseFloat(getComputedStyle(ul).rowGap) || 6, h = Math.max(...items.slice(0, 4).map(li => li.offsetHeight)) + gap;
  const per = Math.max(1, Math.floor((avail - 46) / h)), pages = Math.ceil(items.length / per);
  let pg = Math.min(+(ul.dataset.page || 0), pages - 1);
  const pager = document.createElement('li'); pager.className = 'pager';
  pager.innerHTML = '<button aria-label="Previous">‹</button><span></span><button aria-label="Next">›</button>';
  const show = () => { fitting = true; items.forEach((li, i) => li.hidden = Math.floor(i / per) !== pg); ul.dataset.page = pg;
    pager.children[1].textContent = `${pg * per + 1}–${Math.min(items.length, (pg + 1) * per)} of ${items.length}`;
    pager.children[0].disabled = pg === 0; pager.children[2].disabled = pg === pages - 1; queueMicrotask(() => fitting = false); };
  pager.children[0].onclick = e => { e.stopPropagation(); pg = Math.max(0, pg - 1); show(); };
  pager.children[2].onclick = e => { e.stopPropagation(); pg = Math.min(pages - 1, pg + 1); show(); };
  ul.appendChild(pager); show();
}
const FIT = ['doneList', 'todayList', 'zoneList'];
let fitT; const fitAll = () => { clearTimeout(fitT); fitT = setTimeout(() => { FIT.forEach(id => fitList($(id))); document.querySelectorAll('#cellInfo .list').forEach(fitList); }, 30); };
new MutationObserver(() => { if (!fitting) fitAll(); }).observe(document.querySelector('main'), { childList: true, subtree: true, attributes: true, attributeFilter: ['hidden', 'class'] });
window.addEventListener('resize', fitAll);

// ---------- boot ----------
(async () => {
  renderVoiceToggle(); renderMeters(); setStep('scan');
  // no voice bank: the app does not speak
  // Local-only demo photo (git-ignored, never uploaded): used first when present.
  await loadSettings(); buildModels(); loadHtsRag().catch(e => console.warn("hts rag pack", e));
  try { if (settings.warehouse_layout) layout = { ...DEFAULT_LAYOUT, ...JSON.parse(settings.warehouse_layout) }; } catch { /* keep defaults */ }
  if (cloudEnabled) {
    await signIn().catch(e => console.error('auth', e));
    customers = (await getDocs(collection(db, 'customers')).catch(() => ({ docs: [] }))).docs.map(d => d.data());
  }
  if (!customers.length) customers = await (await fetch('/data/demo-customers.json')).json();
  subscribe();
  deviceState = await deviceStatus();
  const pill = $('device');
  pill.textContent = { available: 'AI: Gemini Nano on this device', downloadable: 'AI: get Gemini Nano', downloading: 'Gemini Nano…', unavailable: 'AI: Gemini in the cloud' }[deviceState] || deviceState;
  pill.className = 'chip ' + (deviceState === 'available' ? 'ok' : deviceState === 'unavailable' ? 'cloud' : 'warn');
  if (deviceState !== 'available') $('hybridNote').textContent = 'This browser has no on-device model, so Gemini in the cloud reads the labels here too. In the iPhone and Android apps the label is read on the phone and never leaves it.';
  if (deviceState === 'downloadable' || deviceState === 'downloading') pill.onclick = () => warmDevice(p => {
    pill.textContent = `Nano ${Math.round(p * 100)}%`; if (p >= 1) { deviceState = 'available'; pill.textContent = 'Nano ready'; pill.className = 'chip ok'; }
  });
  // owner: camera off in the web app; Snap uses the sample shown in the viewer (Upload takes your own photo)
  showPreview();
})();

// Dev-only test hook (stripped from production builds): lets the e2e test exercise Ask Dock without a microphone.
if (import.meta.env.DEV) window.dockTest = { ask: q => { askQuestion = q; return askDock(q, askContext()); }, parse: parseCommand, utter: q => handleUtterance(q), announce, codeClips, loadBank };
if (import.meta.env.DEV) window.dockTest.liveProbe = async model => {
  const { getLiveGenerativeModel, ResponseModality } = await import('firebase/ai');
  const { ai } = await import('./firebase.js');
  const t0 = performance.now();
  try {
    const m = getLiveGenerativeModel(ai, { model, generationConfig: { responseModalities: [ResponseModality.AUDIO] } });
    const s = await m.connect(); const tc = performance.now();
    await s.send('Say: parcel stored.');
    let first = 0, audio = 0, text = '';
    for await (const msg of s.receive()) {
      for (const p of msg.modelTurn?.parts || []) { if (p.inlineData) { audio += p.inlineData.data.length; first ||= performance.now(); } if (p.text) text += p.text; }
      if (msg.outputTranscription?.text) text += msg.outputTranscription.text;
      if (msg.turnComplete) break;
    }
    await s.close();
    return { model, ok: true, connectMs: Math.round(tc - t0), firstAudioMs: Math.round(first - tc), audioB64: audio, text };
  } catch (e) { return { model, ok: false, err: String(e.message || e).slice(0, 200) }; }
};

// ---------- ship: next shipment + pick path ----------
let shipments = [], picked = new Set();
// Ship: one stop at a time, the location as big as it can be; then the paperwork; then shipped.
const ship = { suite: null, stop: 0, picked: new Set(), phase: 'pick', last: '' };
function renderShip() {
  shipments = readyShipments(inStock, customers);
  $('shipBadge').textContent = shipments.length || '';
  const s = shipments[0];
  $('shipEmpty').hidden = !!s || ship.phase === 'shipped'; $('shipBody').hidden = !s && ship.phase !== 'shipped';
  if (ship.phase === 'shipped') { $('shipBody').innerHTML = `<ol class="stepper shipsteps"><li class="done">Pick</li><li class="done">Pack · paperwork</li><li class="active">Shipped</li></ol><div class="shipdone"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="12"/><path d="M6.5 12.5l3.5 3.5 7.5-8"/></svg><b>Shipped</b><span>${esc(ship.last)}</span><small>${shipments.length ? shipments.length + ' more shipment' + (shipments.length > 1 ? 's' : '') + ' ready' : 'Nothing else is ready to ship'}</small></div>`; setShipPrimary(); return; }
  if (!s) { setShipPrimary(); return; }
  if (ship.suite !== s.suite) Object.assign(ship, { suite: s.suite, stop: 0, picked: new Set(), phase: 'pick' });
  const stops = pickStops(s.parcels); ship.stops = stops; ship.s = s;
  preparePaperwork(s);
  const sp = ship.phase === 'pick' ? 0 : 1;
  const steps = `<ol class="stepper shipsteps">${['Pick', 'Pack · paperwork', 'Shipped'].map((t, i) => `<li class="${i === sp ? 'active' : i < sp ? 'done' : ''}">${t}</li>`).join('')}</ol>`;
  const head = steps + `<div class="shiphead"><div><b>${esc(s.name || s.suite)}</b><span>${esc(s.suite)} → ${esc(countryName(s.country || '?'))} · ${s.parcels.length} parcel${s.parcels.length > 1 ? 's' : ''}</span></div><em>${shipments.length > 1 ? `1 of ${shipments.length}` : ''}</em></div>`;
  const dots = `<div class="dots">${stops.map((st, i) => `<i class="${ship.picked.has(i) ? 'done' : i === ship.stop && ship.phase === 'pick' ? 'on' : ''}"></i>`).join('')}</div>`;
  if (ship.phase === 'pick') {
    const st = stops[ship.stop];
    $('shipBody').innerHTML = head + paperStrip(s) + `<div class="stopcard"><small>Stop ${ship.stop + 1} of ${stops.length} · go to</small>
      <div class="bigcode">${esc(st.code)}</div><div class="where">${esc(whereText(st.code))}</div>
      <div class="map-wrap"><svg class="map zoom" id="shipZoom"></svg></div>
      <div class="take">${st.parcels.map(p => `<div><img data-rid="${esc(p.rid)}" alt="" hidden><span><b>${esc(p.customs_description || p.contents || 'parcel')}${(p.quantity || 1) > 1 ? ' × ' + p.quantity : ''}</b><small>${esc(p.rid)}${p.weight_lb ? ' · ' + Math.round(p.weight_lb) + ' lb' : ''}</small></span></div>`).join('')}</div>
      <button class="btn ghost skip" id="notHere">Not here</button></div>` + '';
    zoomMap($('shipZoom'), st.code); loadThumbs($('shipBody'));
    $('notHere').onclick = () => { toast(`${st.code} skipped: tell the office`); nextStop(); };
  } else {
    const P = paperwork[s.suite] || { state: 'working', steps: [] };
    const done = (P.checklist || []).filter(c => c.done).length;
    $('shipBody').innerHTML = head + paperStrip(s) + `<div class="stopcard packcard"><small>All ${s.parcels.length} picked · pack and check the paperwork</small>
      <ul class="steps">${P.steps.map(x => `<li class="by-${x.by}"><span title="${BY[x.by][1]}">${BY[x.by][0]}</span><div><b>${esc(x.what)}</b><small>${BY[x.by][1]}${x.ms ? ' · ' + (x.ms / 1000).toFixed(1) + ' s' : ''}</small></div></li>`).join('') || '<li class="by-gemini"><span class="spin"></span><div><b>Gemini is working…</b></div></li>'}</ul>
      <div class="docbtns">${P.checklist ? `<button class="btn" id="ckOpen">Checklist ${done}/${P.checklist.length}</button>` : ''}${(P.docs || []).map((d, i) => `<button class="btn ghost" data-doc="${i}">${esc(d.title.split(' ·')[0])}</button>`).join('')}</div></div>` + '';
    $('ckOpen') && ($('ckOpen').onclick = () => openChecklist(s));
    $('shipBody').querySelectorAll('[data-doc]').forEach(b => b.onclick = () => showPaper(paperHtml(P.docs[+b.dataset.doc]), () => printLabels([paperHtml(P.docs[+b.dataset.doc])], P.docs[+b.dataset.doc].title)));
    requestAnimationFrame(() => fit($('shipBody').querySelector('.steps')));
  }
  $('paperRetry') && ($('paperRetry').onclick = () => { delete paperwork[s.suite]; preparePaperwork(s); });
  setShipPrimary();
}
// The cloud back office, inside Ship: as soon as a shipment is next, Gemini prepares its paperwork while the worker
// picks. Every step says who did it: Gemini (Firebase AI Logic), a rule in the app, or the app laying out a form.
const paperwork = {};      // suite -> { state, steps: [{ what, by, ms }], checklist, dg, eei, docs, error }
const SHIPPER = 'FireDock Demo Forwarding\n(demo data, not a real company)';
async function preparePaperwork(s) {
  if (paperwork[s.suite] && paperwork[s.suite].state !== 'failed') return;
  const P = paperwork[s.suite] = { state: 'working', steps: [], dg: {}, docs: [] }; renderShip();
  const dest = countryName(s.country || '?'), date = new Date().toISOString().slice(0, 10), ms = t => Math.round(performance.now() - t);
  try {
    for (const p of s.parcels) if (!p.customs_description || /^unknown$/i.test(p.customs_description)) {
      const ph = await getDoc(wdoc('photos', p.rid)).catch(() => null); if (!ph?.exists()) continue;
      const t = performance.now(), r = (await inspectInCloud(ph.data().jpg, dest)).data;
      Object.assign(p, { customs_description: r.customs_description || r.contents, hs6: String(r.hs6 || '').replace(/\D/g, ''), lithium: r.lithium || 'none', pack_summary: r.pack_summary || r.packing || '' });
      P.steps.push({ what: `Contents of ${p.rid}: ${p.customs_description}`, by: 'gemini', ms: ms(t) }); renderShip();
    }
    for (const p of s.parcels.filter(hasLithium)) {
      P.dg[p.rid] = await draftDG(p, dest);
      P.steps.push({ what: `Dangerous goods sheet · ${P.dg[p.rid].un}`, by: 'gemini', ms: P.dg[p.rid].ms }); renderShip();
    }
    P.eei = await draftEEI(s, s.parcels, {}, dest);
    P.steps.push(P.eei ? { what: 'Export filing (EEI) prepared', by: 'gemini', ms: P.eei.ms } : { what: 'Export filing: not needed, no line over USD 2,500', by: 'rule' });
    const t = performance.now();
    P.checklist = await draftChecklist(s, s.parcels, {}, dest, !!P.eei?.required, s.parcels[0].checklist || []);
    const fromGemini = P.checklist.filter(i => i.by !== 'rule').length;
    P.steps.push({ what: `Shipment checklist · ${P.checklist.length} items`, by: fromGemini ? 'gemini' : 'rule', ms: fromGemini ? ms(t) : 0 });
    if (fromGemini && cloudEnabled) updateDoc(wdoc('receipts', s.parcels[0].rid), { checklist: P.checklist }).catch(() => {});
    P.docs = [...buildDocs(s, date), ...s.parcels.filter(p => P.dg[p.rid]?.un).map(p => dgDoc(s, p, P.dg[p.rid], dest, date)), ...(P.eei?.required ? [eeiDoc(s, P.eei, s.parcels, {}, dest, SHIPPER, date)] : [])];
    P.steps.push({ what: `${P.docs.length} documents filled in: ${P.docs.map(d => d.title.split(' ·')[0]).join(', ')}`, by: 'app' });
    P.state = P.steps.some(x => x.by === 'gemini') ? 'ready' : 'failed';
    if (P.state === 'failed') P.error = 'Gemini did not answer: the checklist came from the rules only.';
  } catch (e) { P.state = 'failed'; P.error = /401|403|App Check/i.test(String(e?.message || e)) ? 'Gemini refused this browser (App Check).' : 'Gemini did not answer: ' + String(e?.message || e).slice(0, 90); }
  renderShip();
}
const BY = { gemini: ['☁', 'Gemini · Firebase AI Logic'], rule: ['§', 'Rule in the app'], app: ['▦', 'Laid out by the app'] };
function paperStrip(s) {
  const P = paperwork[s.suite];
  if (!P || P.state === 'working') return `<div class="aistrip working"><span class="spin"></span><b>Gemini is preparing the paperwork while you pick</b><small>${P?.steps.length ? esc(P.steps[P.steps.length - 1].what) : 'Firebase AI Logic · cloud'}</small></div>`;
  if (P.state === 'failed') return `<div class="aistrip bad"><b>! ${esc(P.error)}</b><button class="btn ghost" id="paperRetry">Retry</button></div>`;
  const g = P.steps.filter(x => x.by === 'gemini');
  return `<div class="aistrip ok"><b>☁ Paperwork ready · Gemini did ${g.length} step${g.length === 1 ? '' : 's'}</b><small>Firebase AI Logic · ${(g.reduce((a, x) => a + (x.ms || 0), 0) / 1000).toFixed(1)} s in the cloud</small></div>`;
}
function openChecklist(s) {
  const P = paperwork[s.suite]; if (!P?.checklist) return;
  const m = document.createElement('div'); m.className = 'sheetmodal';
  const draw = () => { m.innerHTML = `<div class="sheetcard"><header><b>Shipment checklist</b><small>☁ Written by Gemini · Firebase AI Logic from the contents, destination and customs rules</small></header>
    <ul class="checks">${P.checklist.map((c, i) => `<li class="${c.done ? 'done' : ''}" data-i="${i}"><i>${c.done ? '✓' : ''}</i><div><b>${esc(c.task)}</b><small>${esc(c.why)} · ${c.by === 'rule' ? 'added by a rule' : 'Gemini'}</small></div></li>`).join('')}</ul>
    <button class="btn primary" id="ckClose">Done</button></div>`;
    m.querySelectorAll('.checks li').forEach(li => li.onclick = () => { const c = P.checklist[+li.dataset.i]; c.done = !c.done; if (cloudEnabled) updateDoc(wdoc('receipts', s.parcels[0].rid), { checklist: P.checklist }).catch(() => {}); draw(); });
    m.querySelector('#ckClose').onclick = () => { m.remove(); renderShip(); };
    requestAnimationFrame(() => fit(m.querySelector('.checks'))); };
  document.body.appendChild(m); draw();
}

function nextStop() { if (ship.stop < ship.stops.length - 1) ship.stop++; else ship.phase = 'packed'; renderShip(); }
async function shipAction() {
  if (ship.phase === 'shipped') { ship.phase = 'pick'; ship.suite = null; return renderShip(); }
  const s = ship.s; if (!s) return;
  if (ship.phase === 'pick') { ship.picked.add(ship.stop); navigator.vibrate?.(40); return nextStop(); }
  // packed: mark shipped
  if (cloudEnabled) {
    const b = writeBatch(db);
    for (const p of s.parcels) b.update(wdoc('receipts', p.rid), { status: 'shipped', shipped_at: new Date().toISOString(), shipment: `S-${s.suite}-${today}` });
    try { await b.commit(); } catch (e) { return toast('Not saved: ' + (e.code || e.message)); }
  } else {
    const all = JSON.parse(localStorage.getItem('dock.receipts') || '[]');
    for (const r of all) if (s.parcels.some(p => p.rid === r.rid)) r.status = 'shipped';
    localStorage.setItem('dock.receipts', JSON.stringify(all)); loadLocal();
  }
  navigator.vibrate?.(60);
  ship.last = `${s.suite} → ${countryName(s.country || '?')} · ${s.parcels.length} parcel${s.parcels.length > 1 ? 's' : ''}`; ship.phase = 'shipped'; ship.suite = null;
  renderShip();
}
function speakShipment() {
  const s = shipments[0];
  if (!s) return announce(['no_shipments'], 'No shipments ready.');
  const stops = pickStops(s.parcels), ids = ['next_shipment', 'suite', ...codeClips(s.suite), ...(s.parcels.length < 10 ? ['c_' + s.parcels.length, 'parcels'] : []), 'pick'];
  stops.forEach((st, i) => { if (i) ids.push('then'); if (st.zone === 'floor') ids.push('z_floor'); ids.push(...codeClips(st.code)); });
  announce(ids, `Next shipment. Suite ${s.suite}, ${s.parcels.length} parcels. Pick ${stops.map(st => st.code).join(', then ')}.`, { force: true });
}

function setShipPrimary() {
  if (document.querySelector('.tabs button.active')?.dataset.tab !== 'ship') return;
  const t = ship.phase === 'shipped' ? (shipments.length ? 'Next shipment  →' : 'Done') : !shipments.length ? 'No shipment ready' : ship.phase === 'pick' ? (ship.stop < (ship.stops?.length || 1) - 1 ? 'Picked  ·  next stop  →' : 'Picked  ·  all done') : 'Mark shipped';
  const P = ship.s && paperwork[ship.s.suite], ck = P?.checklist || [], left = ck.filter(c => !c.done).length;
  const gate = ship.phase === 'packed' && shipments.length && (!ck.length || left > 0);   // shipped only after every check is ticked
  $('primary').textContent = gate ? (ck.length ? `Tick the checklist first · ${ck.length - left}/${ck.length}` : 'Waiting for the checklist…') : t;
  $('primary').disabled = (ship.phase !== 'shipped' && !shipments.length) || gate;
}

// ---------- show on map ----------
let mapFocus = null;
/** Resolve a spoken/typed request to map locations: next shipment, a suite or customer, a code, a zone, or goods. */
function resolveMap(text) {
  const q = String(text || '').toLowerCase().replace(/^(please )?(show|find|highlight)( me)?|on (the )?map|^where (do i|should i|to) pick( from)?|^where (is|are)|the |\?/g, ' ').replace(/\s+/g, ' ').trim();
  if (!q || /^(it|them|where|pick|picks|pick list|the pick|next shipment|shipment|what to pick|where to pick)( from)?$/.test(q) || /\b(pick|shipment)\b/.test(q)) {
    const s0 = shipments[0]; if (!s0) return { kind: 'none', label: 'No shipments ready', codes: [] };
    const stops = pickStops(s0.parcels); return { kind: 'ship', label: `Pick for ${s0.suite}: ${stops.map(x => x.code).join(' → ')}`, codes: stops.map(x => x.code) };
  }
  const norm = x => String(x || '').toUpperCase().replace(/[^A-Z0-9]/g, '');
  const st = q.match(/\b[a-z]{2,4}[- ]?\d{4,6}\b|\b\d{4,6}\b/); const nq = st ? norm(st[0]) : '';
  const code = q.toUpperCase().match(/\b(FL|DG|DC|HD)[ -]?(\d{1,2})\b|\b([A-F])[ -]?(\d{1,2})(?:[ -]?(\d))?\b/);
  const zones = { cage: 'cage', damage: 'cage', hold: 'hold', 'dangerous': 'dg', dg: 'dg', floor: 'floor', large: 'floor', shelf: 'shelf', shelves: 'shelf' };
  let hits = [], label = '';
  const suiteHit = inStock.filter(r => nq.length >= 4 && /\d/.test(nq) && norm(r.suite).includes(nq));
  const nameSuites = new Set(customers.filter(c => q.length >= 3 && q.split(' ').some(w => w.length >= 3 && c.name.toLowerCase().includes(w))).map(c => c.suite));
  const zw = Object.keys(zones).find(w => new RegExp(`\\b${w}\\b`).test(q));
  if (suiteHit.length) { hits = suiteHit; label = `${suiteHit[0].suite}`; }
  else if (code) { const c = code[1] ? `${code[1]}-${code[2].padStart(2, '0')}` : `${code[3]}-${code[4].padStart(2, '0')}${code[5] ? '-' + code[5] : ''}`; hits = inStock.filter(r => r.location?.code?.startsWith(c)); label = c; if (!hits.length) return { kind: 'code', label: `${c}: empty`, codes: [c] }; }
  else if (zw) { hits = inStock.filter(r => r.location?.zone === zones[zw]); label = ZONES[zones[zw]].name; }
  else if (nameSuites.size) { hits = inStock.filter(r => nameSuites.has(r.suite)); label = customers.filter(c => nameSuites.has(c.suite)).map(c => c.name).join(', '); }
  else { const words = q.split(' ').filter(w => w.length >= 4); hits = inStock.filter(r => words.some(w => String(r.customs_description || r.contents || '').toLowerCase().includes(w))); label = `"${q}"`; }
  const codes = [...new Set(hits.sort(pickOrder).map(r => r.location.code))];
  return { kind: 'stock', label: codes.length ? `${label}: ${codes.join(' · ')}` : `Nothing found for ${label}`, codes };
}
function showOnMap(text) {
  const r = resolveMap(text);
  if (r.kind === 'ship') { document.querySelector('.tabs button[data-tab="ship"]').click(); $('answer').textContent = '✓ ' + r.label; return; }
  mapFocus = r.codes.length ? r : null;
  document.querySelector('.tabs button[data-tab="warehouse"]').click();
  $('answer').textContent = r.label;
  if (r.codes.length) announce(r.codes.flatMap((c, i) => [...(i ? ['then'] : []), ...codeClips(c)]), r.label, { force: true });
  else announce(['cancel'], r.label, { force: true });
}
if (import.meta.env.DEV) Object.assign(window.dockTest, { showOnMap, resolveMap });

// ---------- parcel photos (Firestore thumbnails) ----------
/** 320x240 JPEG thumbnail of a photo, base64 (~10-20 KB): enough to recognise the box on the shelf. */
async function thumbOf(b64) {
  const img = new Image(); img.src = 'data:image/jpeg;base64,' + b64; await img.decode();
  const c = document.createElement('canvas'); c.width = 320; c.height = 240;
  const s = Math.max(320 / img.width, 240 / img.height), w = img.width * s, h = img.height * s;
  c.getContext('2d').drawImage(img, (320 - w) / 2, (240 - h) / 2, w, h);
  return c.toDataURL('image/jpeg', 0.6).split(',')[1];
}
const thumbCache = new Map();
function thumb(rid) {
  if (!cloudEnabled) return Promise.resolve(null);
  if (!thumbCache.has(rid)) thumbCache.set(rid, getDoc(wdoc('photos', rid)).then(d => d.exists() ? d.data() : null).catch(() => null));
  return thumbCache.get(rid);
}
function loadThumbs(root) {
  root.querySelectorAll('img[data-rid]').forEach(async el => {
    const p = await thumb(el.dataset.rid); if (!p) return;
    el.src = 'data:image/jpeg;base64,' + p.jpg; el.hidden = false;
    if (p.demo) { el.title = p.credit || 'Demo photo'; el.classList.add('demo'); }
    el.onclick = e => { e.stopPropagation(); el.classList.toggle('zoom'); };
  });
}

// ---------- parcel detail (tap any received parcel) ----------
async function openDetail(rid) {
  let r = [...inStock, ...todayList].find(x => x.rid === rid);
  if (cloudEnabled) { const d = await getDoc(wdoc('receipts', rid)).catch(() => null); if (d?.exists()) r = { ...r, ...d.data() }; }
  if (!r) return;
  const z = ZONES[r.location?.zone] || { name: '', color: '#888' };
  $('dTitle').textContent = `${r.rid} · ${r.suite || 'no suite'}`;
  $('dLoc').style.background = z.color; $('dLoc').innerHTML = `<small>${esc(z.name)}</small><b>${esc(r.location?.code || '')}</b>`;
  const at = r.at ? new Date(r.at) : null, ago = at ? Math.round((Date.now() - at) / 6e4) : null;
  const rel = ago == null ? '' : ago < 60 ? `${ago} min ago` : ago < 1440 ? `${Math.round(ago / 60)} h ago` : `${Math.round(ago / 1440)} d ago`;
  // No customer name here: the suite identifies the customer.
  $('dFields').innerHTML = [
    ['Received', at ? `${at.toLocaleString([], { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' })} · ${rel}` : ''],
    ['Status', r.status], ['Weight', r.weight || (r.weight_lb ? r.weight_lb + ' lb' : '')], ['Carrier', r.carrier], ['Tracking', r.tracking],
    ['Condition', (r.condition || '').replace('_', ' ') + (r.damage_notes && !/^(none|n\/a|no damage\.?)$/i.test(r.damage_notes.trim()) ? ` — ${r.damage_notes}` : '')], ['Goods', r.customs_description || r.contents],
    ['Size', r.size_class], ['Lithium', r.lithium && r.lithium !== 'none' ? r.lithium.replace('_', ' ') : ''], ['HS-6', r.hs6], ['HTS-10', r.hts10],
    ['Destination', [r.destination, r.destination_verdict].filter(Boolean).join(' · ')], ['Labels', (r.labels || []).join(', ')],
    ['Read by', [r.label_source, r.package_source].filter(Boolean).map(x => x.replace('_', ' ')).join(' / ')],
  ].filter(([, v]) => v).map(([k, v]) => `<dt>${k}</dt><dd>${esc(v)}</dd>`).join('');
  $('dPhoto').hidden = true;
  thumb(rid).then(p => { if (p) { $('dPhoto').src = 'data:image/jpeg;base64,' + p.jpg; $('dPhoto').hidden = false; $('dPhoto').title = p.demo ? p.credit : 'Photo taken at receiving'; } });
  $('detail').hidden = false;
}
document.addEventListener('click', e => {
  const li = e.target.closest('li[data-rid]'); if (li && !e.target.closest('img')) return openDetail(li.dataset.rid);
});
$('dClose').onclick = () => $('detail').hidden = true;
$('detail').onclick = e => { if (e.target.id === 'detail') $('detail').hidden = true; };

// ---------- contents → HS, and packing plan ----------
function renderContents() {
  const p = S.pkg; if (!p) return;
  $('contentsCard').hidden = false;
  const goods = p.customs_description || p.contents || 'unknown';
  $('contentsText').textContent = `${goods}${p.quantity > 1 ? ` × ${p.quantity}` : ''}`;
  const hs6 = String(p.hs6 || '').replace(/\D/g, '').slice(0, 6);
  const hts = S.htsPick?.hts_code;
  $('hsLine').textContent = /^unknown$/i.test(goods) ? 'HS — open the box or ask for the invoice' : `HS ${hs6 ? hs6.slice(0, 4) + '.' + hs6.slice(4) : '—'}${hts ? ` · HTS ${hts}` : ''}`;
  $('hsAgree').className = 'note ' + (S.hts?.agrees ? 'ok' : 'warn');
  $('hsAgree').textContent = S.hts ? (S.hts.agrees ? '✓ rulings agree' : '⚠ check code') : '';
}
function renderPack() {
  const p = S.pkg; if (!p) return;
  S.pack = packingPlan({ pkg: p, weight: S.label?.weight, fragile: S.label?.fragile });
  $('packCard').hidden = false;
  $('packSummary').textContent = S.pack.summary;
  $('packChips').innerHTML = [S.pack.boxLabel, S.pack.voidFill && 'Bubble wrap', S.pack.fragile && 'Fragile'].filter(Boolean).map(t => `<span>${esc(t)}</span>`).join('');
  $('packBattery').hidden = !S.pack.battery; $('packBattery').textContent = S.pack.battery;
  $('packNotes').innerHTML = S.pack.notes.map(n => `<li>${esc(n)}</li>`).join('');
}
