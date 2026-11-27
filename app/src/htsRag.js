// HTS RAG, retrieval half: an exact port of the Viabox HTS classifier (hts-service classify/core.py + web/app.py
// /api/lines) that runs in the browser over a bundled pack (/data/hts_rag.json, built by bench/hts/build_pack.py from
// the service's own data: 22,729 CBP CROSS rulings (TRAIN split) + 29,860 US HTS lines). No server, no network.
//   classify(q)    = /api/classify : BM25 over ruling subjects (x4) -> HTS codes cited by the hits, + 0.25 x BM25 over
//                    the HTS schedule text; candidates must exist in the schedule; chapters 98/99 dropped.
//   lines(hs6, q)  = /api/lines    : HTS lines under an HS-6, ranked by word overlap, catch-all "Other" first on ties.
// Float operations follow the Python order so scores and tie order match the service (bench/hts/parity.mjs).

const STOP = new Set(`a an the of for and or to in on with from by is are was were be been being
this that these those it its as at not no any all such other than which who whom whose what when where
including include includes included under per into over after before between during without within
subject tariff classification ruling Customs Border Protection U.S. US United States dated request
whether article articles merchandise product products item items imported import entry`.split(/\s+/));

export const tokenize = t => (String(t || '').toLowerCase().match(/[a-z0-9]+/g) || []).filter(w => w.length > 1 && !STOP.has(w));
export const normCode = c => String(c || '').replace(/\D/g, '');

class BM25 {
  // docs: array of Map(term -> tf); postings are built in doc order, like build_index.py.
  constructor(docs, k1 = 1.2, b = 0.75) {
    this.terms = new Map(); this.len = new Int32Array(docs.length);
    let sum = 0;
    docs.forEach((m, d) => {
      let n = 0;
      for (const [t, f] of m) {
        let p = this.terms.get(t); if (!p) this.terms.set(t, p = [[], []]);
        p[0].push(d); p[1].push(f); n += f;
      }
      this.len[d] = n; sum += n;
    });
    this.n = docs.length; this.avgdl = this.n ? sum / this.n : 1.0; this.k1 = k1; this.b = b; this.idf = new Map();
  }
  _idf(t) {
    let v = this.idf.get(t);
    if (v === undefined) { const df = this.terms.has(t) ? this.terms.get(t)[0].length : 0; v = Math.log(1.0 + (this.n - df + 0.5) / (df + 0.5)); this.idf.set(t, v); }
    return v;
  }
  search(query, topk = 60) {
    const terms = tokenize(query); if (!terms.length) return [];
    const scores = new Map(); // insertion order = Python dict order
    for (const t of terms) {
      const p = this.terms.get(t); if (!p) continue;
      const [docs, tfs] = p, idf = this._idf(t);
      for (let i = 0; i < docs.length; i++) {
        const d = docs[i], tf = tfs[i], dl = this.len[d];
        const denom = tf + this.k1 * (1 - this.b + this.b * dl / this.avgdl);
        scores.set(d, (scores.get(d) || 0) + idf * tf * (this.k1 + 1) / denom);
      }
    }
    return [...scores].sort((x, y) => y[1] - x[1]).slice(0, topk); // stable, like sorted(reverse=True)
  }
}

export class HtsRag {
  constructor(pack) {
    const w = pack.subject_weight || 4;
    this.revision = pack.revision;
    this.rulings = pack.rulings.map(([num, coll, date, subject, codes]) => ({ num, coll, date, subject, codes: codes ? codes.split(',') : [] }));
    this.bm25 = new BM25(this.rulings.map(r => { const m = new Map(); for (const t of tokenize(r.subject)) m.set(t, (m.get(t) || 0) + w); return m; }));
    this.lines = pack.lines.map(([id, htsno, digits, description, unit, general, special, column2, chapter]) => ({ id, htsno, digits, description, unit, general, special, column2, chapter }));
    this.byId = new Map(this.lines.map(l => [l.id, l]));
    this.byDigits = new Map(); for (const l of this.lines) if (!this.byDigits.has(l.digits)) this.byDigits.set(l.digits, l);
    const sched = this.lines.map(l => [l, tokenize(l.description)]).filter(([, t]) => t.length);
    this.schedIds = sched.map(([l]) => l.id);
    this.sched = new BM25(sched.map(([, t]) => { const m = new Map(); for (const x of t) m.set(x, (m.get(x) || 0) + 1); return m; }));
  }

  mapCode(digits) {
    if (!digits) return null;
    const c = [digits];
    if (digits.length < 8) c.push(digits + '0'.repeat(8 - digits.length));
    if (digits.length < 10) c.push((digits + '0'.repeat(10 - digits.length)).slice(0, 10));
    for (const x of c) { const l = this.byDigits.get(x); if (l) return l; }
    for (const l of this.lines) if (l.digits.length >= 10 && l.digits.startsWith(digits)) return l;
    return null;
  }

  static ref(r) { return { ruling_number: r.num, collection: r.coll, date: r.date, subject: r.subject.slice(0, 220) }; }

  /** Port of Classifier.classify: same fields as /api/classify (candidates[], retrieved_rulings[]). */
  classify(query, topk = 8, pool = 60) {
    const t0 = performance.now();
    const rows = this.bm25.search(query, pool).map(([i, s]) => [this.rulings[i], s]);
    const maxR = Math.max(0, ...rows.map(r => r[1])) || 1.0;
    const schedHits = this.sched.search(query, 40);
    const schedScore = new Map(); let maxS = 0.0;
    for (const [i, s] of schedHits) { schedScore.set(this.schedIds[i], s); maxS = Math.max(maxS, s); }
    maxS = maxS || 1.0;
    const agg = new Map();
    for (const [r, score] of rows) for (const code of r.codes) {
      let a = agg.get(code); if (!a) agg.set(code, a = { rule: 0.0, cites: [] });
      a.rule += score / Math.max(1, r.codes.length) ** 0.5; a.cites.push([r, score]);
    }
    const out = { query, method: 'bm25(keyword) over CROSS rulings + HTS schedule text (on device)', revision: this.revision, candidates: [], pool: rows };
    if (!agg.size) return { ...out, took_ms: Math.round(performance.now() - t0) };
    const ranked = [];
    for (const [code, a] of agg) {
      if (code.slice(0, 2) === '98' || code.slice(0, 2) === '99') continue;
      const line = this.mapCode(code); if (!line) continue;
      const sNorm = (schedScore.get(line.id) || 0.0) / maxS;
      ranked.push([0.75 * (a.rule / maxR) + 0.25 * sNorm, code, a, line]);
    }
    ranked.sort((x, y) => y[0] - x[0]);
    for (const [i, s] of schedHits) {
      if (ranked.length >= topk) break;
      const lid = this.schedIds[i];
      if (ranked.some(r => r[3].id === lid)) continue;
      const line = this.byId.get(lid), dig = line.digits;
      const hit = rows.find(([r]) => r.codes.some(c => c.slice(0, 4) === dig.slice(0, 4)));
      if (!hit) continue;
      ranked.push([0.2 * s / maxS, dig, { rule: 0.0, cites: [[hit[0], s]] }, line]);
    }
    const top = ranked.slice(0, topk);
    const topSum = top.slice(0, 5).reduce((x, t) => x + t[0], 0) || 1.0;
    out.candidates = top.map(([total, , a, line], k) => {
      const cites = [...a.cites].sort((x, y) => y[1] - x[1]).slice(0, 5), share = total / topSum;
      const confidence = k === 0 && share >= 0.40 && cites.length >= 2 ? 'high' : share >= 0.18 ? 'medium' : 'low';
      return { rank: k + 1, hts_code: line.htsno, hts_digits: line.digits, description: line.description, unit: line.unit,
        general_rate: line.general, special_rate: line.special, column2_rate: line.column2, duty_rate: line.general, chapter: line.chapter,
        score: +total.toFixed(4), confidence, in_schedule: true, rulings: cites.map(([r]) => HtsRag.ref(r)) };
    });
    out.retrieved_rulings = rows.slice(0, 15).map(([r, s]) => ({ ...HtsRag.ref(r), codes: r.codes.slice(0, 6), score: +s.toFixed(4) }));
    out.took_ms = Math.round(performance.now() - t0);
    return out;
  }

  /** Port of /api/lines: HTS lines under an HS-6, ranked by word overlap with the goods description. */
  linesUnder(hs6, q = '') {
    hs6 = normCode(hs6).slice(0, 6); if (hs6.length !== 6) return [];
    const rows = this.lines.filter(l => l.digits.startsWith(hs6) && l.digits.length >= 8)
      .map((l, k) => [l, k]).sort((x, y) => x[0].digits < y[0].digits ? -1 : x[0].digits > y[0].digits ? 1 : x[1] - y[1]).map(x => x[0]);
    const stop = new Set(['for', 'and', 'the', 'with', 'other', 'use', 'used', 'from', 'into', 'than', 'not', 'its', 'parts', 'thereof']);
    const toks = t => new Set((String(t).toLowerCase().match(/[a-z]{3,}/g) || []).filter(w => !stop.has(w)).map(w => w.replace(/s+$/, '')));
    const words = toks(q);
    const score = r => { let n = 0; for (const w of toks(r.description)) if (words.has(w)) n++; return n; };
    const isOther = r => r.description.trim().toLowerCase().startsWith('other');
    const byLen = rows.map((o, k) => [o, k]).sort((x, y) => (y[0].digits.length - x[0].digits.length) || (x[1] - y[1])).map(x => x[0]);
    const leaf = rows.filter(r => !rows.some(o => o.digits !== r.digits && o.digits.startsWith(r.digits)));
    const keyed = leaf.map(r => [-score(r), isOther(r) ? 0 : 1, r.digits, r]);
    keyed.sort((x, y) => (x[0] - y[0]) || (x[1] - y[1]) || (x[2] < y[2] ? -1 : x[2] > y[2] ? 1 : 0));
    return keyed.slice(0, 8).map(([negScore, , , r]) => {
      const par = byLen.find(o => o.digits !== r.digits && r.digits.startsWith(o.digits) && isOther(r))?.description || '';
      const duty = r.general || byLen.find(o => o.general && r.digits.startsWith(o.digits))?.general || '';
      return { hts_code: r.htsno, hts_digits: r.digits, description: (par ? par + ' › ' : '') + r.description, duty_rate: duty, confidence: 'hs6-match', match: -negScore };
    });
  }

  /**
   * RAG retrieve step: candidates (lines under the inspector's HS-6 first, then the rulings classifier's picks),
   * each with its schedule text, duty and the CBP rulings that cite it. Returns { passages[], agrees, ms }.
   */
  retrieve(description, hs6, headings = {}, n = 10) {
    const t0 = performance.now();
    const g = normCode(hs6).slice(0, 6);
    const unknown = !description || /^unknown$/i.test(description);
    const lines = g.length === 6 ? this.linesUnder(g, description || '') : [];
    const cls = unknown ? { candidates: [], pool: [] } : this.classify(description);
    const indep = cls.candidates;
    const agrees = g.length === 6 && indep.slice(0, 3).some(c => c.hts_digits.startsWith(g));
    const citing = digits => cls.pool.filter(([r]) => r.codes.some(c => c.startsWith(digits.slice(0, 6)))).slice(0, 3).map(([r]) => HtsRag.ref(r));
    const seen = new Set(), passages = [];
    const add = (c, from) => {
      if (seen.has(c.hts_digits) || passages.length >= n) return; seen.add(c.hts_digits);
      const rulings = (c.rulings?.length ? c.rulings : citing(c.hts_digits)).slice(0, 3);
      passages.push({ id: passages.length + 1, hts_code: c.hts_code, hts_digits: c.hts_digits, hs6: c.hts_digits.slice(0, 6),
        heading: headings[c.hts_digits.slice(0, 6)] || '', description: c.description, duty_rate: c.duty_rate || '',
        confidence: c.confidence, from, rulings });
    };
    lines.slice(0, 3).forEach(c => add(c, 'hs6'));
    indep.forEach(c => add(c, 'rulings'));
    return { passages, agrees, indepTop: indep[0] || null, ms: Math.round(performance.now() - t0) };
  }
}

/** The text the model sees: only the retrieved passages. */
export function ragContext(passages) {
  return passages.map(p => [`[P${p.id}] HTS ${p.hts_code} (HS ${p.hs6}) · duty ${p.duty_rate || 'see heading'}`,
    p.heading && `  HS-6 heading: ${p.heading}`, `  US line: ${p.description}`,
    ...p.rulings.map(r => `  CBP ruling ${r.ruling_number} (${r.date}): ${r.subject}`)].filter(Boolean).join('\n')).join('\n');
}

export const RAG_PROMPT = `You classify goods for a US customs entry. Pick the one HTS line that fits the goods best,
using ONLY the numbered passages below (US HTS schedule lines and CBP rulings). Never use a code that is not in a passage.
Cite the CBP ruling numbers from the passages that support the pick (none if no ruling fits). reason: one short sentence.`;

/** Accept the model's answer only if its code is one of the retrieved passages; keep only rulings that were in the context. */
export function validatePick(pick, passages) {
  if (!pick || !passages.length) return null;
  const d = normCode(pick.hts_code);
  const p = passages.find(x => d && x.hts_digits === d) || passages.find(x => d && d.length >= 8 && x.hts_digits.startsWith(d))
    || (Number.isInteger(pick.passage) ? passages.find(x => x.id === pick.passage) : null);
  if (!p) return null;
  const inCtx = new Set(passages.flatMap(x => x.rulings.map(r => r.ruling_number.toUpperCase())));
  const cited = [...new Set((pick.rulings || []).map(r => String(r).trim().toUpperCase()).filter(r => inCtx.has(r)))];
  return { passage: p, cited, reason: String(pick.reason || '').slice(0, 240) };
}
