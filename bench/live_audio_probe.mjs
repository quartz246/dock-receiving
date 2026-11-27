// End-to-end audio test without a phone: Live speaks a worker question (24 kHz), we resample to 16 kHz PCM and stream it back
// as realtime mic input (like the iOS app), then check the model hears it (input transcription) and calls the right tool.
import WebSocket from 'ws';
import fs from 'node:fs';
const plist = process.argv[2], QUESTION = process.argv[3] || 'Where are the parcels for suite V B X 2 6 9 5 2?';
const pl = fs.readFileSync(plist, 'utf8'), get = k => pl.match(new RegExp(`<key>${k}</key>\\s*<string>([^<]+)`))[1];
const KEY = get('API_KEY'), PROJECT = get('PROJECT_ID'), APP = get('GOOGLE_APP_ID'), BID = get('BUNDLE_ID');
const dbg = JSON.parse(fs.readFileSync(process.env.HOME + '/.config/configstore/firebase-appcheck.json', 'utf8')).tokens[APP];
const ac = (await fetch(`https://firebaseappcheck.googleapis.com/v1/projects/${PROJECT}/apps/${APP}:exchangeDebugToken?key=${KEY}`, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Ios-Bundle-Identifier': BID }, body: JSON.stringify({ debugToken: dbg }) }).then(r => r.json())).token;
const MODEL = 'gemini-3.1-flash-live-preview';
const open = setup => new Promise((res, rej) => {
  const ws = new WebSocket(`wss://firebasevertexai.googleapis.com/ws/google.firebase.vertexai.v1beta.GenerativeService/BidiGenerateContent?key=${KEY}`, { headers: { 'X-Firebase-AppCheck': ac, 'X-Ios-Bundle-Identifier': BID } });
  ws.on('open', () => ws.send(JSON.stringify({ setup: { model: `projects/${PROJECT}/models/${MODEL}`, ...setup } })));
  ws.on('message', function first(d) { const m = JSON.parse(d.toString()); if (m.setupComplete) { ws.off('message', first); res(ws); } });
  ws.on('close', (c, r) => rej(new Error(`closed ${c} ${r}`)));
});
// 1) synthesize the worker's voice
let ws = await open({ generationConfig: { responseModalities: ['AUDIO'] } });
const pcm24 = [];
await new Promise(r => { ws.on('message', d => { const m = JSON.parse(d.toString()); for (const p of m.serverContent?.modelTurn?.parts || []) if (p.inlineData) pcm24.push(Buffer.from(p.inlineData.data, 'base64')); if (m.serverContent?.turnComplete) r(); });
  ws.send(JSON.stringify({ clientContent: { turns: [{ role: 'user', parts: [{ text: `Repeat exactly, nothing else: "${QUESTION}"` }] }], turnComplete: true } })); });
ws.close();
const a24 = new Int16Array(Buffer.concat(pcm24).buffer.slice(0)), n16 = Math.floor(a24.length * 2 / 3), a16 = new Int16Array(n16);
for (let i = 0; i < n16; i++) { const x = i * 1.5, j = Math.floor(x), f = x - j; a16[i] = (a24[j] || 0) * (1 - f) + (a24[j + 1] || 0) * f; }
console.log(`speech ${(n16 / 16000).toFixed(1)} s`);
// 2) stream it as mic audio (100 ms chunks, real time), then 1.5 s of silence for end-of-speech detection
ws = await open({ generationConfig: { responseModalities: ['AUDIO'] }, inputAudioTranscription: {}, outputAudioTranscription: {},
  systemInstruction: { parts: [{ text: 'You are Dock, receiving assistant at a package forwarding warehouse. Use tools for every lookup.' }] },
  tools: [{ functionDeclarations: [{ name: 'current_parcel', description: 'The parcel being received now' }, { name: 'find_parcels', description: 'Find parcels by suite, customer name or goods', parameters: { type: 'OBJECT', properties: { query: { type: 'STRING' } }, required: ['query'] } }] }] });
const t0 = Date.now(); let heard = '', said = '', firstAudio = 0, tool = '';
const done = new Promise(r => ws.on('message', d => { const m = JSON.parse(d.toString());
  if (m.serverContent?.inputTranscription?.text) heard += m.serverContent.inputTranscription.text;
  if (m.serverContent?.outputTranscription?.text) said += m.serverContent.outputTranscription.text;
  for (const p of m.serverContent?.modelTurn?.parts || []) if (p.inlineData) firstAudio ||= Date.now() - t0;
  if (m.toolCall) { tool = JSON.stringify(m.toolCall.functionCalls.map(f => [f.name, f.args])); ws.send(JSON.stringify({ toolResponse: { functionResponses: m.toolCall.functionCalls.map(f => ({ id: f.id, name: f.name, response: { parcels: [{ suite: 'VBX-26952', where: 'Damage cage DC-01' }] } })) } })); }
  if (m.serverContent?.turnComplete) r(); }));
const send = async buf => { for (let i = 0; i < buf.length; i += 1600) { ws.send(JSON.stringify({ realtimeInput: { audio: { mimeType: 'audio/pcm', data: Buffer.from(buf.slice(i, i + 1600).buffer).toString('base64') } } })); await new Promise(r => setTimeout(r, 100)); } };
await send(a16); await send(new Int16Array(24000));
const speechEnd = Date.now() - t0;
await Promise.race([done, new Promise(r => setTimeout(r, 30000))]);
console.log(JSON.stringify({ heard, tool, said, speechEndMs: speechEnd, firstAudioMs: firstAudio, replyAfterSpeechMs: firstAudio ? firstAudio - speechEnd + 1500 : null }));
ws.close();
