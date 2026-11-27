// Dock's voice via Gemini Live through Firebase AI Logic (free tier; same voice as Talk to Dock on iOS).
// Usage: node live_voice.mjs <GoogleService-Info.plist> bank <outDir>          -> phrase bank (app/public/voice)
//        node live_voice.mjs <plist> lines <lines.json> <outDir> [style]       -> narration lines [{id,text}]
// Every clip is verified against the model's own output transcription; mismatches are retried.
import WebSocket from 'ws';
import fs from 'node:fs';
import path from 'node:path';
const [plist, mode, a3, a4, a5] = process.argv.slice(2);
const pl = fs.readFileSync(plist, 'utf8'), get = k => pl.match(new RegExp(`<key>${k}</key>\\s*<string>([^<]+)`))[1];
const KEY = get('API_KEY'), PROJECT = get('PROJECT_ID'), APP = get('GOOGLE_APP_ID'), BID = get('BUNDLE_ID');
const dbg = JSON.parse(fs.readFileSync(process.env.HOME + '/.config/configstore/firebase-appcheck.json', 'utf8')).tokens[APP];
const MODEL = process.env.LIVE_MODEL || 'gemini-3.1-flash-live-preview', VOICE = process.env.VOICE || 'Charon';
const token = async () => (await fetch(`https://firebaseappcheck.googleapis.com/v1/projects/${PROJECT}/apps/${APP}:exchangeDebugToken?key=${KEY}`, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Ios-Bundle-Identifier': BID }, body: JSON.stringify({ debugToken: dbg }) }).then(r => r.json())).token;

const DIG = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine'];
const BANK = {
  suite: 'Suite', on_file: 'Customer on file.', not_on_file: 'Suite not on file. Check the label.', name_mismatch: 'Name does not match the suite.',
  check_label: 'Check the label.', unreadable: 'Label unreadable. Try again.', show_parcel: 'Show me the parcel.',
  intact: 'Intact.', minor_damage: 'Minor damage.', major_damage: 'Major damage.', no_parcel: 'No parcel in the photo.',
  heavy: 'Heavy.', lithium: 'Lithium battery.', fragile: 'Fragile.', this_side_up: 'This side up.',
  z_shelf: 'Customer shelf,', z_floor: 'Large box floor,', z_dg: 'Dangerous goods,', z_cage: 'Damage cage,', z_hold: 'Compliance hold,',
  stored: 'Stored.', next: 'Next parcel.', marked_damaged: 'Marked damaged.', nothing_to_put: 'Nothing to put away yet.',
  inspect_failed: 'Could not inspect. Try another photo.', hs: 'H S code', next_shipment: 'Next shipment.', parcels: 'parcels.', pick: 'Pick', then: 'then', picked: 'Picked. Ready to pack.', no_shipments: 'No shipments ready.', offline: 'Offline. Checking on this device.', printing: 'Printing.', ready: 'Dock is ready.', cancel: 'Okay.',
  ...Object.fromEntries([...'ABCDEFGHIJKLMNOPQRSTUVWXYZ'].map(c => ['c_' + c, c])),
  ...Object.fromEntries(DIG.map((w, i) => ['c_' + i, w])),
};
const norm = s => String(s).toLowerCase().replace(/[^a-z0-9]/g, '');
const same = (want, got) => { const w = norm(want), g = norm(got); return w === g || (w.length === 1 && g === w) || DIG.indexOf(w) >= 0 && g === String(DIG.indexOf(w)); };

function wav(pcm, rate = 24000) {
  const h = Buffer.alloc(44); h.write('RIFF', 0); h.writeUInt32LE(36 + pcm.length, 4); h.write('WAVEfmt ', 8); h.writeUInt32LE(16, 16); h.writeUInt16LE(1, 20); h.writeUInt16LE(1, 22);
  h.writeUInt32LE(rate, 24); h.writeUInt32LE(rate * 2, 28); h.writeUInt16LE(2, 32); h.writeUInt16LE(16, 34); h.write('data', 36); h.writeUInt32LE(pcm.length, 40); return Buffer.concat([h, pcm]);
}
function trim(pcm, rate = 24000, th = 500) {
  const a = new Int16Array(pcm.buffer, pcm.byteOffset, pcm.length >> 1);
  let s = 0, e = a.length; while (s < e && Math.abs(a[s]) < th) s++; while (e > s && Math.abs(a[e - 1]) < th) e--;
  s = Math.max(0, s - rate * 0.02 | 0); e = Math.min(a.length, e + rate * 0.06 | 0);
  return Buffer.from(a.slice(s, e).buffer);
}

async function session(system) {
  const ac = await token();
  const ws = new WebSocket(`wss://firebasevertexai.googleapis.com/ws/google.firebase.vertexai.v1beta.GenerativeService/BidiGenerateContent?key=${KEY}`, { headers: { 'X-Firebase-AppCheck': ac, 'X-Ios-Bundle-Identifier': BID } });
  await new Promise((res, rej) => {
    ws.on('open', () => ws.send(JSON.stringify({ setup: { model: `projects/${PROJECT}/models/${MODEL}`, generationConfig: { responseModalities: ['AUDIO'], speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: VOICE } } } }, outputAudioTranscription: {}, systemInstruction: { parts: [{ text: system }] } } })));
    ws.once('message', d => JSON.parse(d.toString()).setupComplete ? res() : rej(new Error('no setup')));
    ws.on('close', (c, r) => rej(new Error(`closed ${c} ${r}`)));
  });
  const say = text => new Promise((res, rej) => {
    const chunks = []; let tr = '';
    const on = d => { const m = JSON.parse(d.toString());
      for (const p of m.serverContent?.modelTurn?.parts || []) if (p.inlineData) chunks.push(Buffer.from(p.inlineData.data, 'base64'));
      if (m.serverContent?.outputTranscription?.text) tr += m.serverContent.outputTranscription.text;
      if (m.serverContent?.turnComplete) { ws.off('message', on); res({ pcm: Buffer.concat(chunks), text: tr.trim() }); } };
    ws.on('message', on); setTimeout(() => { ws.off('message', on); rej(new Error('turn timeout')); }, 60000);
    ws.send(JSON.stringify({ clientContent: { turns: [{ role: 'user', parts: [{ text }] }], turnComplete: true } }));
  });
  return { say, close: () => ws.close() };
}

const SYS_BANK = 'You are the recorded voice of Dock, a warehouse receiving assistant. Each message is one line of script. Say exactly that line, in a calm, clear, brisk voice. Never add, drop or change words. No greeting, no commentary. A single letter is spoken as the letter name; a number word as the number.';
async function run(lines, outDir, system, indexFile) {
  fs.mkdirSync(outDir, { recursive: true });
  const idxPath = indexFile && path.join(outDir, indexFile); const idx = idxPath && fs.existsSync(idxPath) ? JSON.parse(fs.readFileSync(idxPath)) : {};
  let s = await session(system), n = 0;
  for (const [id, text] of lines) {
    if (idx[id] && fs.existsSync(path.join(outDir, id + '.wav'))) continue;
    let ok = false;
    for (let attempt = 0; attempt < 4 && !ok; attempt++) {
      try {
        if (++n > 1) { s.close(); s = await session(system); } // fresh session per clip: long sessions start dropping audio
        const r = await s.say(attempt === 0 ? text : `Read aloud exactly, word for word, nothing else: "${text}"`);
        if (!r.pcm.length) throw new Error('no audio');
        const good = same(text, r.text) || norm(r.text).includes(norm(text)) && norm(r.text).length <= norm(text).length + 2;
        if (!good) { console.log(`retry ${id}: wanted "${text}" got "${r.text}"`); continue; }
        const clip = trim(r.pcm);
        if (clip.length < 24000 * 2 * 0.15) { console.log(`retry ${id}: clip too short (${clip.length} bytes)`); continue; }
        fs.writeFileSync(path.join(outDir, id + '.wav'), wav(clip));
        if (idxPath) { idx[id] = { text, ms: Math.round(clip.length / 48) }; fs.writeFileSync(idxPath, JSON.stringify(idx)); }
        console.log(id, Math.round(clip.length / 48), 'ms', JSON.stringify(r.text)); ok = true;
      } catch (e) { console.log(`err ${id}: ${e.message}`); try { s.close(); } catch {} await new Promise(r => setTimeout(r, 3000)); s = await session(system); }
    }
    if (!ok) console.log('FAILED', id);
  }
  s.close();
}
if (mode === 'bank') await run(Object.entries(BANK), a3, SYS_BANK, 'index.json');
else if (mode === 'lines') {
  const lines = JSON.parse(fs.readFileSync(a3, 'utf8')).map(l => [l.id, l.text]);
  await run(lines, a4, a5 || 'You are the narrator of a product demo video. Each message is one line of the script. Say exactly that line, warm, confident and clear, at a natural pace. Never add or change words. No greeting, no commentary.', 'index.json');
}
process.exit(0);
