// Hands-free dock: Dock speaks each result, the worker answers with push-to-talk.
// Commands are matched here (no model call). Anything else is a question for askDock() (on-device first).

const synth = window.speechSynthesis;
let enabled = localStorage.getItem('dock.voice') !== 'off';

export const voiceEnabled = () => enabled;
export function setVoice(on) { enabled = on; localStorage.setItem('dock.voice', on ? 'on' : 'off'); if (!on) synth?.cancel(); }

let lastSaid = '';
export function say(text, { force = false } = {}) {
  if (!text || !synth || (!enabled && !force)) return;
  lastSaid = text;
  synth.cancel();
  const u = new SpeechSynthesisUtterance(text);
  u.rate = 1.05; u.lang = 'en-US';
  synth.speak(u);
}
export const repeat = () => say(lastSaid, { force: true });

/** Spell codes so they are heard right on a loud dock: "VBX-86008" -> "V B X, 8 6 0 0 8". */
export const spell = code => String(code || '').replace(/-/g, ', ').replace(/([A-Z0-9])(?=[A-Z0-9])/g, '$1 ');

const COMMANDS = [
  ['confirm', /^(confirm|put (it )?away|done|stored?|ok(ay)?|yes)\b/],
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
  return { cmd: 'ask', text: text.trim() };
}

const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
export const canListen = !!SR;

/** One utterance. Prefers on-device recognition where the browser supports it. Resolves with the transcript. */
export function listen({ onPartial } = {}) {
  return new Promise((resolve, reject) => {
    if (!SR) return reject(new Error('Speech recognition not supported in this browser'));
    synth?.cancel();
    const r = new SR();
    r.lang = 'en-US'; r.interimResults = true; r.maxAlternatives = 1; r.continuous = false;
    try { if ('processLocally' in r) r.processLocally = true; } catch { /* not supported */ }
    let final = '';
    r.onresult = e => {
      let s = '';
      for (const res of e.results) { s += res[0].transcript; if (res.isFinal) final = s; }
      onPartial?.(s);
    };
    r.onerror = e => reject(new Error(e.error || 'speech error'));
    r.onend = () => resolve(final.trim());
    r.start();
  });
}
