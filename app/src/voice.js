// Hands-free dock. Dock's voice is Gemini TTS through Firebase AI Logic:
//  - fixed announcements play from a pre-rendered phrase bank (/voice, made by bench/voice_bank.py): instant, offline, no API call;
//  - codes ("FL-07", "VBX-86008") are spoken by chaining letter/digit clips, so every location and suite is covered;
//  - free-form answers (Ask Dock) are synthesized live with Gemini TTS; the browser voice is only the last fallback.
// Customer names are never spoken: the suite identifies the customer on a loud, public dock.
import { getGenerativeModel, ResponseModality } from 'firebase/ai';
import { ai, cloudEnabled } from './firebase.js';

const synth = window.speechSynthesis;
let enabled = localStorage.getItem('dock.voice') !== 'off';
export const voiceEnabled = () => enabled;
export function setVoice(on) { enabled = on; localStorage.setItem('dock.voice', on ? 'on' : 'off'); if (!on) stop(); }

// ---------- phrase bank ----------
let ctx, bank = {}, buffers = new Map(), current = [];
async function audioCtx() { ctx ||= new AudioContext(); if (ctx.state === 'suspended') await ctx.resume().catch(() => {}); return ctx; }
export async function loadBank() {
  try { bank = await (await fetch('/voice/index.json')).json(); } catch { bank = {}; }
  return Object.keys(bank).length;
}
async function clip(id) {
  if (!bank[id]) return null;
  if (!buffers.has(id)) buffers.set(id, fetch(`/voice/${id}.wav`).then(r => r.arrayBuffer()).then(async b => (await audioCtx()).decodeAudioData(b)).catch(() => null));
  return buffers.get(id);
}
function stop() { for (const s of current) try { s.stop(); } catch { /* done */ } current = []; synth?.cancel(); }

/** Clip ids for a code: "FL-07" -> c_F c_L c_0 c_7 (dashes become a short pause). */
export const codeClips = code => String(code || '').toUpperCase().split('').flatMap(ch => /[A-Z0-9]/.test(ch) ? ['c_' + ch] : ch === '-' ? ['_pause'] : []);

let last = null;
/**
 * Speak a sequence of phrase-bank ids. Falls back to the browser voice for the whole line if any clip is missing.
 * @param {string[]} ids  e.g. ['major_damage','heavy','z_cage', ...codeClips('DC-02')]
 * @param {string} text   the same line as text (fallback + captions)
 */
export async function announce(ids, text, { force = false } = {}) {
  return;      // owner: no voice anywhere in FireDock; text and cards only ("force" no longer overrides this)
  last = { ids, text };
  stop();
  const c = await audioCtx();
  const bufs = await Promise.all(ids.map(id => id === '_pause' ? 'pause' : clip(id)));
  if (bufs.some(b => b === null)) return browserSay(text);
  let t = c.currentTime + 0.03;
  for (const b of bufs) {
    if (b === 'pause') { t += 0.12; continue; }
    const s = c.createBufferSource(); s.buffer = b; s.connect(c.destination); s.start(t); current.push(s);
    t += b.duration + 0.06;
  }
}

function browserSay(text) {
  if (!synth || !text) return;
  synth.cancel();
  const u = new SpeechSynthesisUtterance(text); u.rate = 1.05; u.lang = 'en-US'; synth.speak(u);
}

// ---------- live Gemini TTS for free-form answers ----------
let ttsModel;
const TTS_MODEL = 'gemini-3.8-flash-tts', TTS_VOICE = 'Charon';
function pcmToBuffer(c, b64, mime) {
  let bytes = Uint8Array.from(atob(b64), ch => ch.charCodeAt(0));
  let rate = +(mime.match(/rate=(\d+)/)?.[1] || 24000);
  if (bytes[0] === 0x52 && bytes[1] === 0x49) { // RIFF header(s)
    rate = new DataView(bytes.buffer).getUint32(24, true);
    bytes = bytes.subarray(44); if (bytes[0] === 0x52 && bytes[1] === 0x49) bytes = bytes.subarray(44);
  }
  const n = bytes.length >> 1, dv = new DataView(bytes.buffer, bytes.byteOffset, n * 2), buf = c.createBuffer(1, n, rate), ch = buf.getChannelData(0);
  for (let i = 0; i < n; i++) ch[i] = dv.getInt16(i * 2, true) / 32768;
  return buf;
}
/** Speak free text in Dock's Gemini voice; browser voice if offline or slow. Returns 'gemini' | 'browser'. */
export async function speak(text, { force = false } = {}) {
  return null;  // owner: no voice anywhere in FireDock; text and cards only
  last = { ids: null, text };
  stop();
  if (cloudEnabled && navigator.onLine) {
    try {
      ttsModel ||= getGenerativeModel(ai, { model: TTS_MODEL, generationConfig: { responseModalities: [ResponseModality.AUDIO], speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: TTS_VOICE } } } } });
      const res = await Promise.race([ttsModel.generateContent(text), new Promise((_, rej) => setTimeout(() => rej(new Error('tts timeout')), 8000))]);
      const part = res.response.candidates?.[0]?.content?.parts?.find(p => p.inlineData);
      if (part) {
        const c = await audioCtx(), s = c.createBufferSource();
        s.buffer = pcmToBuffer(c, part.inlineData.data, part.inlineData.mimeType || ''); s.connect(c.destination); s.start(); current.push(s);
        return 'gemini';
      }
    } catch (e) { console.warn('gemini tts', e.message); }
  }
  browserSay(text); return 'browser';
}

export function repeat() { if (!last) return; last.ids ? announce(last.ids, last.text, { force: true }) : speak(last.text, { force: true }); }
/** Unlock audio on the first user gesture (browsers block audio until then). */
export const unlockAudio = () => audioCtx();

// ---------- commands ----------
const COMMANDS = [
  ['confirm', /^(confirm|put (it )?away|done|stored?|ok(ay)?|yes)\b/],
  ['show_map', /^(show|find|highlight)( me)?\b|\bon (the )?map\b|^where (do i|should i|to) pick\b|^where (is|are)\b/],
  ['pack', /\b(how (should|do) i pack|packing|pack it)\b/],
  ['next_shipment', /\b(next shipment|ship(ment)? next|what('?s| is) (shipping|next to ship)|let'?s (get|do|pick) (the )?next shipment)\b/],
  ['picked', /^(picked|all picked|got (them|it all)|ready to pack)\b/],
  ['next', /^(next|new parcel|skip)\b/],
  ['repeat', /^(repeat|say (that|it) again|what)\??$/],
  ['print', /^(print|reprint)( the)?( receiving)?( label)?$/],
  ['print_contents', /^print( the)? (contents|customs)( label)?$/],
  ['damaged', /^(damaged?|mark (it )?damaged|it'?s (broken|damaged|crushed))\b/],
  ['cancel', /^(cancel|stop|never ?mind)\b/],
  ['sample', /^(sample|demo)\b/],
];
export function parseCommand(text) {
  const t = String(text || '').toLowerCase().trim().replace(/[.!]$/, '');
  for (const [cmd, re] of COMMANDS) if (re.test(t)) return { cmd };
  return { cmd: 'ask', text: String(text || '').trim() };
}

// ---------- speech input ----------
const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
export const canListen = !!SR;
/** One utterance. Prefers on-device recognition where the browser supports it. Resolves with the transcript. */
export function listen({ onPartial } = {}) {
  return new Promise((resolve, reject) => {
    if (!SR) return reject(new Error('Speech recognition not supported in this browser'));
    stop();
    const r = new SR();
    r.lang = 'en-US'; r.interimResults = true; r.maxAlternatives = 1; r.continuous = false;
    try { if ('processLocally' in r) r.processLocally = true; } catch { /* not supported */ }
    let final = '';
    r.onresult = e => { let s = ''; for (const res of e.results) { s += res[0].transcript; if (res.isFinal) final = s; } onPartial?.(s); };
    r.onerror = e => reject(new Error(e.error || 'speech error'));
    r.onend = () => resolve(final.trim());
    r.start();
  });
}
