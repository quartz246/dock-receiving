// Render the demo video: each scene of video/scenes.html screen-recorded at 1920x1080 for the length of its narration,
// muxed with the Gemini Live narration, then concatenated. Output: video/dock_demo.mp4
import puppeteer from 'puppeteer-core';
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';
const V = '/home/user/devpost/hybridai/video/', FF = process.env.FFMPEG, TMP = V + 'build/'; fs.mkdirSync(TMP, { recursive: true });
const PLAN = [['t1', ['v01']], ['t2', ['v02']], ['p1', ['@file:phone/p1_mix.wav']], ['t3', ['v05']], ['t4', ['v06']], ['p2', ['@file:phone/p2.wav']], ['t5', ['v07']], ['t6', ['v08']], ['t7', ['v09']]];
const RATE = 24000, LEAD = 0.4, GAP = 0.35, TAIL = 0.6;
const readPcm = f => { const b = fs.readFileSync(f); return b.subarray(44); };
const silence = s => Buffer.alloc(Math.round(s * RATE) * 2);
const wav = pcm => { const h = Buffer.alloc(44); h.write('RIFF', 0); h.writeUInt32LE(36 + pcm.length, 4); h.write('WAVEfmt ', 8); h.writeUInt32LE(16, 16); h.writeUInt16LE(1, 20); h.writeUInt16LE(1, 22); h.writeUInt32LE(RATE, 24); h.writeUInt32LE(RATE * 2, 28); h.writeUInt16LE(2, 32); h.writeUInt16LE(16, 34); h.write('data', 36); h.writeUInt32LE(pcm.length, 40); return Buffer.concat([h, pcm]); };
// The app's own announcement, chained from the phrase bank exactly as the app does.
const bank = id => readPcm(`/home/user/devpost/hybridai/app/public/voice/${id}.wav`);
const announce = Buffer.concat(['major_damage', 'heavy', 'z_cage', 'c_D', 'c_C', '_p', 'c_0', 'c_2'].flatMap(id => id === '_p' ? [silence(0.12)] : [bank(id), silence(0.06)]));
// The app's real spoken pick list for the recorded shipment (video/clips/ship.json from the recorder).
const shipRec = JSON.parse(fs.readFileSync(V + 'clips/ship.json', 'utf8'));
const code = c => c.toUpperCase().split('').flatMap(ch => /[A-Z0-9]/.test(ch) ? ['c_' + ch] : ch === '-' ? ['_p'] : []);
const shipIds = ['next_shipment', 'suite', ...code(shipRec.suite), 'pick', ...shipRec.stops.flatMap((st, i) => [...(i ? ['then'] : []), ...(st.startsWith('FL') ? ['z_floor'] : []), ...code(st)])];
const shipAudio = Buffer.concat(shipIds.flatMap(id => id === '_p' ? [silence(0.12)] : [bank(id), silence(0.06)]));
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--allow-file-access-from-files', '--autoplay-policy=no-user-gesture-required', '--hide-scrollbars'] });
const parts = [];
const ONLY = process.env.SCENES ? process.env.SCENES.split(',') : null;
for (const [scene, lines] of PLAN) {
  if (ONLY && !ONLY.includes(scene)) { parts.push(`file '${TMP}${scene}.mp4'`); continue; }
  const isPhone = lines.some(l => l.startsWith('@file:'));
  const pcm = [silence(isPhone ? 0 : LEAD)];
  lines.forEach((l, i) => { pcm.push(l.startsWith('@file:') ? readPcm(V + l.slice(6)) : l === '@announce' ? announce : l === '@ship' ? shipAudio : readPcm(`${V}voice3/${l}.wav`)); if (i < lines.length - 1) pcm.push(silence(l === 'n10' || l === 'n13' || l === '@ship' ? 0.6 : GAP)); });
  pcm.push(silence(isPhone ? 0 : TAIL));
  const audio = Buffer.concat(pcm), dur = audio.length / 2 / RATE;
  fs.writeFileSync(`${TMP}${scene}.wav`, wav(audio));
  const page = await browser.newPage(); await page.setViewport({ width: 1920, height: 1080, deviceScaleFactor: 1 });
  await page.goto(`file://${V}scenes_v3.html?s=${scene}&d=${dur.toFixed(2)}`); await page.waitForNetworkIdle({ idleTime: 300 }).catch(() => {});
  await page.reload(); // restart CSS animations and video exactly at record start
  const rec = await page.screencast({ path: `${TMP}${scene}.webm`, ffmpegPath: FF });
  await new Promise(r => setTimeout(r, dur * 1000 + 150)); await rec.stop(); await page.close();
  execFileSync(FF, ['-loglevel', 'error', '-y', '-i', `${TMP}${scene}.webm`, '-i', `${TMP}${scene}.wav`, '-t', dur.toFixed(3), '-r', '30', '-vf', 'scale=1920:1080,format=yuv420p', '-c:v', 'libx264', '-preset', 'medium', '-crf', '20', '-c:a', 'aac', '-b:a', '160k', '-ar', '48000', `${TMP}${scene}.mp4`]);
  parts.push(`file '${TMP}${scene}.mp4'`); console.log(scene, dur.toFixed(1) + 's');
}
await browser.close();
fs.writeFileSync(`${TMP}list.txt`, parts.join('\n'));
execFileSync(FF, ['-loglevel', 'error', '-y', '-f', 'concat', '-safe', '0', '-i', `${TMP}list.txt`, '-c', 'copy', `${V}dock_demo_v3.mp4`]);
console.log('wrote', V + 'dock_demo_v3.mp4');
