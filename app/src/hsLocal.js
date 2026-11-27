// On-device HS classification: BM25 over a packed HS database (HS-6 headings + US HTS-10 lines + CBP ruling subjects),
// then (in the app) the on-device model picks among the top candidates. No network call.
// Pack: /data/hs_pack.json  { "691200": { d: heading text, r: [ruling subjects], l: [[htsno, path, duty]] }, ... }

const STOP = new Set('the a an of and or for with in on to by from other than not whether its their this that these those as at be other than including excluding parts thereof articles article nesoi'.split(' '));
const stem = w => w.length > 4 && w.endsWith('ies') ? w.slice(0, -3) + 'y' : w.length > 3 && w.endsWith('es') && !w.endsWith('ses') ? w.slice(0, -2) : w.length > 3 && w.endsWith('s') && !w.endsWith('ss') ? w.slice(0, -1) : w;
export const tokens = s => String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').split(' ').filter(w => w.length > 1 && !STOP.has(w)).map(stem);

export class HsIndex {
  constructor(pack) {
    this.pack = pack; this.codes = Object.keys(pack);
    this.tf = []; this.len = []; this.df = new Map();
    for (const c of this.codes) {
      const p = pack[c];
      // heading text counts double: it is the legal description
      // heading text weighs 3x (the legal description), ruling subjects 2x (plain words), US line text 1x
      const toks = [...tokens(p.d), ...tokens(p.d), ...tokens(p.d), ...p.r.flatMap(tokens), ...p.r.flatMap(tokens), ...p.l.flatMap(l => tokens(l[1]))];
      const m = new Map(); for (const t of toks) m.set(t, (m.get(t) || 0) + 1);
      this.tf.push(m); this.len.push(toks.length);
      for (const t of m.keys()) this.df.set(t, (this.df.get(t) || 0) + 1);
    }
    this.avg = this.len.reduce((a, b) => a + b, 0) / this.len.length; this.N = this.codes.length;
  }
  /** Top-k HS-6 candidates for a goods description. */
  search(query, k = 8, { chapters = null, boost = 0 } = {}) {
    const q = [...new Set(tokens(query))], k1 = 1.2, b = 0.75, scores = [];
    const ch = chapters && chapters.length ? new Set(chapters.map(c => String(c).padStart(2, '0').slice(0, 2))) : null;
    for (let i = 0; i < this.N; i++) {
      const inCh = ch && ch.has(this.codes[i].slice(0, 2));
      if (ch && !boost && !inCh) continue;
      const m = this.tf[i]; let s = 0;
      for (const t of q) {
        const f = m.get(t); if (!f) continue;
        const idf = Math.log(1 + (this.N - this.df.get(t) + 0.5) / (this.df.get(t) + 0.5));
        s += idf * f * (k1 + 1) / (f + k1 * (1 - b + b * this.len[i] / this.avg));
      }
      if (s > 0) scores.push([inCh && boost ? s * (1 + boost) : s, i]);
    }
    scores.sort((a, b) => b[0] - a[0]);
    return scores.slice(0, k).map(([s, i]) => { const c = this.codes[i]; return { hs6: c, score: +s.toFixed(2), desc: this.pack[c].d, example: this.pack[c].r[0] || '' }; });
  }
  /** Best HTS-10 line under an HS-6 for the description (word overlap), with duty. */
  hts10(hs6, query) {
    const lines = this.pack[hs6]?.l || []; if (!lines.length) return null;
    const q = new Set(tokens(query));
    let best = null, bs = -1;
    for (const [code, path, duty] of lines) {
      if (code.replace(/\D/g, '').length < 10) continue;
      const s = tokens(path).filter(t => q.has(t)).length - (/›\s*other$/i.test(path) ? 0.1 : 0);
      if (s > bs) { bs = s; best = { code, path, duty }; }
    }
    return best || { code: lines[0][0], path: lines[0][1], duty: lines[0][2] };
  }
}
