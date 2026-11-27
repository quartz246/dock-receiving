// Probe Firebase AI Logic Live API (Gemini Developer API) with App Check in the header, like the native SDKs do.
import WebSocket from 'ws';
import fs from 'node:fs';
const [plist, ...models] = process.argv.slice(2);
const pl = fs.readFileSync(plist, 'utf8'), get = k => pl.match(new RegExp(`<key>${k}</key>\\s*<string>([^<]+)`))[1];
const KEY = get('API_KEY'), PROJECT = get('PROJECT_ID'), APP = get('GOOGLE_APP_ID'), BID = get('BUNDLE_ID');
const dbg = JSON.parse(fs.readFileSync(process.env.HOME + '/.config/configstore/firebase-appcheck.json', 'utf8')).tokens[APP];
const ex = await fetch(`https://firebaseappcheck.googleapis.com/v1/projects/${PROJECT}/apps/${APP}:exchangeDebugToken?key=${KEY}`, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Ios-Bundle-Identifier': BID }, body: JSON.stringify({ debugToken: dbg }) }).then(r => r.json());
const ac = ex.token; if (!ac) throw new Error('exchange failed');
for (const model of models) {
  const t0 = Date.now();
  const res = await new Promise(resolve => {
    const ws = new WebSocket(`wss://firebasevertexai.googleapis.com/ws/google.firebase.vertexai.v1beta.GenerativeService/BidiGenerateContent?key=${KEY}`,
      { headers: { 'X-Firebase-AppCheck': ac, 'X-Ios-Bundle-Identifier': BID } });
    let setupMs = 0, firstAudio = 0, bytes = 0, text = '';
    const done = r => { try { ws.close(); } catch {} resolve(r); };
    const to = setTimeout(() => done({ model, ok: false, err: 'timeout 60s', setupMs }), 60000);
    ws.on('open', () => ws.send(JSON.stringify({ setup: { model: `projects/${PROJECT}/models/${model}`, generationConfig: { responseModalities: ['AUDIO'] }, outputAudioTranscription: {}, systemInstruction: { parts: [{ text: 'You are Dock, receiving assistant. Use tools for every action.' }] }, tools: [{ functionDeclarations: [{ name: 'confirm_put_away', description: 'Save the current parcel at its assigned location' }, { name: 'warehouse_summary', description: 'Counts per zone', parameters: { type: 'OBJECT', properties: {} } }, { name: 'find_parcels', description: 'Find parcels by suite, name or goods', parameters: { type: 'OBJECT', properties: { query: { type: 'STRING' } }, required: ['query'] } }] }] } })));
    ws.on('message', d => {
      const m = JSON.parse(d.toString());
      if (m.setupComplete) { setupMs = Date.now() - t0; ws.send(JSON.stringify({ clientContent: { turns: [{ role: 'user', parts: [{ text: process.env.Q || 'Say exactly: parcel stored on shelf A zero three.' }] }], turnComplete: true } })); }
      for (const p of m.serverContent?.modelTurn?.parts || []) if (p.inlineData) { firstAudio ||= Date.now() - t0; bytes += p.inlineData.data.length * 0.75; }
      if (m.serverContent?.outputTranscription?.text) text += m.serverContent.outputTranscription.text;
      if (m.toolCall) { console.log('TOOLCALL', JSON.stringify(m.toolCall.functionCalls)); ws.send(JSON.stringify({ toolResponse: { functionResponses: m.toolCall.functionCalls.map(f => ({ id: f.id, name: f.name, response: { ok: true, location: 'FL-07', parcels: [{ suite: 'VBX-26952', where: 'Damage cage DC-01' }] } })) } })); }
      if (m.serverContent?.turnComplete) { clearTimeout(to); done({ model, ok: true, setupMs, firstAudioMs: firstAudio, audioKB: Math.round(bytes / 1024), text }); }
    });
    ws.on('close', (c, r) => { clearTimeout(to); done({ model, ok: false, code: c, reason: String(r).slice(0, 200), setupMs }); });
    ws.on('error', e => { clearTimeout(to); done({ model, ok: false, err: e.message }); });
  });
  console.log(JSON.stringify(res));
}
