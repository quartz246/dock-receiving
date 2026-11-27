import Foundation
import Darwin

/// HTS RAG, retrieval half, on the phone: an exact port of the Viabox HTS classifier (hts-service classify/core.py and
/// web/app.py /api/lines) over the bundled pack hts_rag.json (bench/hts/build_pack.py: 22,729 CBP CROSS rulings, TRAIN
/// split, + 29,860 US HTS lines; public-domain US government data). No server, no network.
/// Same algorithm and float order as app/src/htsRag.js, which matches the service on 525/525 parity queries.
final class HtsRag: @unchecked Sendable {
    struct Ruling: Sendable, Hashable { let number, collection, date, subject: String; let codes: [String] }
    struct Line: Sendable, Decodable {
        let id: Int; let htsno, digits, description, unit, general, special, column2: String; let chapter: Int
        init(from d: Decoder) throws {
            var c = try d.unkeyedContainer()
            id = try c.decode(Int.self); htsno = try c.decode(String.self); digits = try c.decode(String.self)
            description = try c.decode(String.self); unit = try c.decode(String.self); general = try c.decode(String.self)
            special = try c.decode(String.self); column2 = try c.decode(String.self); chapter = (try? c.decode(Int.self)) ?? 0
        }
    }
    private struct Pack: Decodable { let revision: String?; let subject_weight: Int?; let rulings: [[String]]; let lines: [Line] }

    struct Candidate: Sendable {
        let line: Line; let score: Double; let confidence: String; let rulings: [Ruling]
    }
    struct LineHit: Sendable { let htsno, digits, description, duty: String; let match: Int }
    struct Passage: Sendable, Hashable {
        let id: Int; let htsno, digits, heading, description, duty, from: String; let rulings: [Ruling]
        var hs6: String { String(digits.prefix(6)) }
    }
    struct Retrieval: Sendable { let passages: [Passage]; let agrees: Bool; let ms: Int }

    // MARK: BM25 (classify/core.py BM25)

    final class BM25: @unchecked Sendable {
        var postings: [String: ([Int32], [Int32])] = [:]
        var len: [Int32]
        let n: Int, avgdl: Double, k1 = 1.2, b = 0.75
        init(_ docs: [[(String, Int)]]) {
            var l = [Int32](repeating: 0, count: docs.count); var sum = 0
            var p: [String: ([Int32], [Int32])] = [:]
            for (d, terms) in docs.enumerated() {
                var tot = 0
                for (t, f) in terms {
                    p[t, default: ([], [])].0.append(Int32(d)); p[t, default: ([], [])].1.append(Int32(f)); tot += f
                }
                l[d] = Int32(tot); sum += tot
            }
            postings = p; len = l; n = docs.count; avgdl = docs.isEmpty ? 1.0 : Double(sum) / Double(docs.count)
        }
        func idf(_ t: String) -> Double {
            let df = Double(postings[t]?.0.count ?? 0)
            return Darwin.log(1.0 + (Double(n) - df + 0.5) / (df + 0.5))
        }
        /// Top hits, best first; ties keep the order in which docs were first scored (Python dict order).
        func search(_ query: String, topk: Int) -> [(doc: Int, score: Double)] {
            let terms = HtsRag.tokenize(query)
            guard !terms.isEmpty else { return [] }
            var score = [Double](repeating: 0, count: n), seen = [Bool](repeating: false, count: n), order: [Int] = []
            for t in terms {
                guard let p = postings[t] else { continue }
                let docs = p.0, tfs = p.1
                let w = idf(t)
                for i in 0..<docs.count {
                    let d = Int(docs[i]); let tf = Double(tfs[i]); let dl = Double(len[d])
                    let denom = tf + k1 * (1 - b + b * dl / avgdl)
                    score[d] += w * tf * (k1 + 1) / denom
                    if !seen[d] { seen[d] = true; order.append(d) }
                }
            }
            let ranked = order.enumerated().sorted { x, y in
                score[x.element] != score[y.element] ? score[x.element] > score[y.element] : x.offset < y.offset
            }
            return ranked.prefix(topk).map { (doc: $0.element, score: score[$0.element]) }
        }
    }

    // MARK: tokenizers

    static let stop: Set<String> = Set("""
    a an the of for and or to in on with from by is are was were be been being
    this that these those it its as at not no any all such other than which who whom whose what when where
    including include includes included under per into over after before between during without within
    subject tariff classification ruling Customs Border Protection U.S. US United States dated request
    whether article articles merchandise product products item items imported import entry
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))

    /// Runs of ASCII letters/digits in the lowercased text (re [a-z0-9]+), minus stopwords and 1-letter tokens.
    static func tokenize(_ text: String) -> [String] {
        runs(text.lowercased(), digits: true).filter { $0.count > 1 && !stop.contains($0) }
    }
    static func runs(_ s: String, digits: Bool) -> [String] {
        var out: [String] = [], cur = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            let v = u.value
            if (v >= 97 && v <= 122) || (digits && v >= 48 && v <= 57) { cur.append(u) }
            else if !cur.isEmpty { out.append(String(cur)); cur = String.UnicodeScalarView() }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
    static func norm(_ c: String) -> String { c.filter(\.isASCII).filter(\.isNumber) }

    // MARK: index

    let revision: String
    let rulings: [Ruling]
    let lines: [Line]
    private let bm25: BM25
    private let sched: BM25
    private let schedIds: [Int]
    private let byId: [Int: Int]          // line id -> index in lines
    private let byDigits: [String: Int]   // digits -> first line index

    /// Built once, off the main thread (about 0.3 s in node for the same data; first use on the phone: not measured here).
    static let shared: HtsRag? = {
        let t0 = Date()
        guard let url = Bundle.main.url(forResource: "hts_rag", withExtension: "json"),
              let data = try? Data(contentsOf: url), let p = try? JSONDecoder().decode(Pack.self, from: data) else {
            log.error("[Dock] rag pack missing or unreadable"); return nil
        }
        let r = HtsRag(p)
        log.notice("[Dock] rag index built rulings=\(r.rulings.count) lines=\(r.lines.count) ms=\(Engine.ms(since: t0))")
        return r
    }()

    private init(_ p: Pack) {
        revision = p.revision ?? ""
        let w = p.subject_weight ?? 4
        rulings = p.rulings.map { a in
            Ruling(number: a.count > 0 ? a[0] : "", collection: a.count > 1 ? a[1] : "", date: a.count > 2 ? a[2] : "",
                   subject: a.count > 3 ? a[3] : "", codes: a.count > 4 && !a[4].isEmpty ? a[4].split(separator: ",").map(String.init) : [])
        }
        bm25 = BM25(rulings.map { Self.counts(Self.tokenize($0.subject), weight: w) })
        lines = p.lines
        var bi: [Int: Int] = [:], bd: [String: Int] = [:]
        for (k, l) in p.lines.enumerated() { bi[l.id] = k; if bd[l.digits] == nil { bd[l.digits] = k } }
        byId = bi; byDigits = bd
        var ids: [Int] = [], docs: [[(String, Int)]] = []
        for l in p.lines { let t = Self.tokenize(l.description); if !t.isEmpty { ids.append(l.id); docs.append(Self.counts(t, weight: 1)) } }
        schedIds = ids; sched = BM25(docs)
    }

    /// Term counts in first-seen order (posting order does not depend on it; doc length does not either).
    static func counts(_ toks: [String], weight: Int) -> [(String, Int)] {
        var idx: [String: Int] = [:], out: [(String, Int)] = []
        for t in toks {
            if let i = idx[t] { out[i].1 += weight } else { idx[t] = out.count; out.append((t, weight)) }
        }
        return out
    }

    func mapCode(_ digits: String) -> Line? {
        guard !digits.isEmpty else { return nil }
        var c = [digits]
        if digits.count < 8 { c.append(digits + String(repeating: "0", count: 8 - digits.count)) }
        if digits.count < 10 { c.append(String((digits + String(repeating: "0", count: 10 - digits.count)).prefix(10))) }
        for x in c { if let k = byDigits[x] { return lines[k] } }
        return lines.first { $0.digits.count >= 10 && $0.digits.hasPrefix(digits) }
    }

    // MARK: /api/classify

    func classify(_ query: String, topk: Int = 8, pool: Int = 60) -> (candidates: [Candidate], pool: [(Ruling, Double)]) {
        let rows: [(Ruling, Double)] = bm25.search(query, topk: pool).map { (rulings[$0.doc], $0.score) }
        var maxR = rows.map { r in r.1 }.max() ?? 0.0
        if maxR == 0 { maxR = 1.0 }
        let schedHits = sched.search(query, topk: 40)
        var schedScore: [Int: Double] = [:], maxS = 0.0
        for h in schedHits { schedScore[schedIds[h.doc]] = h.score; maxS = max(maxS, h.score) }
        if maxS == 0 { maxS = 1.0 }

        var aggCodes: [String] = [], aggIdx: [String: Int] = [:], aggRule: [Double] = [], aggCites: [[(Ruling, Double)]] = []
        for (r, s) in rows {
            for code in r.codes {
                let k: Int
                if let i = aggIdx[code] { k = i } else { k = aggCodes.count; aggIdx[code] = k; aggCodes.append(code); aggRule.append(0.0); aggCites.append([]) }
                aggRule[k] += s / Double(max(1, r.codes.count)).squareRoot()  // == Python ** 0.5 (both correctly rounded)
                aggCites[k].append((r, s))
            }
        }
        guard !aggCodes.isEmpty else { return ([], rows) }

        var ranked: [(total: Double, line: Line, cites: [(Ruling, Double)])] = []
        for (k, code) in aggCodes.enumerated() {
            let ch = code.prefix(2)
            if ch == "98" || ch == "99" { continue }
            guard let line = mapCode(code) else { continue }
            let sNorm = (schedScore[line.id] ?? 0.0) / maxS
            ranked.append((0.75 * (aggRule[k] / maxR) + 0.25 * sNorm, line, aggCites[k]))
        }
        ranked = ranked.enumerated().sorted { x, y in x.element.total != y.element.total ? x.element.total > y.element.total : x.offset < y.offset }.map { x in x.element }
        for h in schedHits {
            if ranked.count >= topk { break }
            let lid = schedIds[h.doc]
            if ranked.contains(where: { $0.line.id == lid }) { continue }
            guard let li = byId[lid] else { continue }
            let line = lines[li], d4 = line.digits.prefix(4)
            guard let hit = rows.first(where: { r in r.0.codes.contains { c in c.prefix(4) == d4 } }) else { continue }
            ranked.append((0.2 * h.score / maxS, line, [(hit.0, h.score)]))
        }
        let top = Array(ranked.prefix(topk))
        var topSum = top.prefix(5).reduce(0.0) { $0 + $1.total }
        if topSum == 0 { topSum = 1.0 }
        var out: [Candidate] = []
        for (rank, t) in top.enumerated() {
            let cites = t.cites.enumerated().sorted { x, y in x.element.1 != y.element.1 ? x.element.1 > y.element.1 : x.offset < y.offset }.prefix(5).map { x in x.element.0 }
            let share = t.total / topSum
            let conf = rank == 0 && share >= 0.40 && cites.count >= 2 ? "high" : share >= 0.18 ? "medium" : "low"
            out.append(Candidate(line: t.line, score: t.total, confidence: conf, rulings: cites))
        }
        return (out, rows)
    }

    // MARK: /api/lines

    func linesUnder(_ hs6In: String, q: String) -> [LineHit] {
        let hs6 = String(Self.norm(hs6In).prefix(6))
        guard hs6.count == 6 else { return [] }
        let rows = lines.enumerated().filter { $0.element.digits.hasPrefix(hs6) && $0.element.digits.count >= 8 }
            .sorted { x, y in x.element.digits != y.element.digits ? x.element.digits < y.element.digits : x.offset < y.offset }.map { x in x.element }
        let stopL: Set<String> = ["for", "and", "the", "with", "other", "use", "used", "from", "into", "than", "not", "its", "parts", "thereof"]
        func toks(_ t: String) -> Set<String> {
            Set(Self.runs(t.lowercased(), digits: false).filter { w in w.count >= 3 && !stopL.contains(w) }.map { (w: String) -> String in
                var s = Substring(w); while s.hasSuffix("s") { s = s.dropLast() }; return String(s)
            })
        }
        let words = toks(q)
        func score(_ r: Line) -> Int { toks(r.description).intersection(words).count }
        func isOther(_ r: Line) -> Bool { r.description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("other") }
        let byLen = rows.enumerated().sorted { x, y in x.element.digits.count != y.element.digits.count ? x.element.digits.count > y.element.digits.count : x.offset < y.offset }.map { x in x.element }
        let leaf = rows.filter { r in !rows.contains { o in o.digits != r.digits && o.digits.hasPrefix(r.digits) } }
        let keyed = leaf.map { r in (s: score(r), o: isOther(r) ? 0 : 1, r: r) }.sorted { x, y in
            if x.s != y.s { return x.s > y.s }
            if x.o != y.o { return x.o < y.o }
            return x.r.digits < y.r.digits
        }
        return keyed.prefix(8).map { k in
            let r = k.r
            let par = byLen.first(where: { o in o.digits != r.digits && r.digits.hasPrefix(o.digits) && isOther(r) })?.description ?? ""
            let duty = !r.general.isEmpty ? r.general : (byLen.first(where: { o in !o.general.isEmpty && r.digits.hasPrefix(o.digits) })?.general ?? "")
            return LineHit(htsno: r.htsno, digits: r.digits, description: (par.isEmpty ? "" : par + " › ") + r.description, duty: duty, match: k.s)
        }
    }

    // MARK: RAG retrieve

    /// Lines under the inspector's HS-6 first (top 3), then the rulings classifier's candidates; each passage carries
    /// its schedule text, duty and up to 3 CBP rulings that cite it.
    func retrieve(_ description: String, hs6: String, headings: [String: String], n: Int = 10) -> Retrieval {
        let t0 = Date()
        let g = String(Self.norm(hs6).prefix(6))
        let unknown = description.isEmpty || description.lowercased() == "unknown"
        let under = g.count == 6 ? linesUnder(g, q: description) : []
        let cls = unknown ? (candidates: [Candidate](), pool: [(Ruling, Double)]()) : classify(description)
        let agrees = g.count == 6 && cls.candidates.prefix(3).contains { c in c.line.digits.hasPrefix(g) }
        var seen = Set<String>(), out: [Passage] = []
        func citing(_ d: String) -> [Ruling] {
            let six = d.prefix(6)
            return Array(cls.pool.filter { r in r.0.codes.contains { c in c.hasPrefix(six) } }.prefix(3).map { r in r.0 })
        }
        func add(htsno: String, digits: String, description: String, duty: String, from: String, rulings: [Ruling]) {
            guard out.count < n, !seen.contains(digits) else { return }
            seen.insert(digits)
            let six = String(digits.prefix(6))
            out.append(Passage(id: out.count + 1, htsno: htsno, digits: digits, heading: headings[six] ?? "", description: description,
                               duty: duty, from: from, rulings: Array((rulings.isEmpty ? citing(digits) : rulings).prefix(3))))
        }
        for l in under.prefix(3) { add(htsno: l.htsno, digits: l.digits, description: l.description, duty: l.duty, from: "hs6", rulings: []) }
        for c in cls.candidates { add(htsno: c.line.htsno, digits: c.line.digits, description: c.line.description, duty: c.line.general, from: "rulings", rulings: c.rulings) }
        return Retrieval(passages: out, agrees: agrees, ms: Engine.ms(since: t0))
    }

    /// What the model sees: only these passages (same text as app/src/htsRag.js ragContext).
    static func context(_ ps: [Passage]) -> String {
        ps.map { p in
            var s = ["[P\(p.id)] HTS \(p.htsno) (HS \(p.hs6)) · duty \(p.duty.isEmpty ? "see heading" : p.duty)"]
            if !p.heading.isEmpty { s.append("  HS-6 heading: \(p.heading)") }
            s.append("  US line: \(p.description)")
            for r in p.rulings { s.append("  CBP ruling \(r.number) (\(r.date)): \(String(r.subject.prefix(220)))") }
            return s.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static let instructions = """
    You classify goods for a US customs entry. Pick the one HTS line that fits the goods best,
    using ONLY the numbered passages below (US HTS schedule lines and CBP rulings). Never use a code that is not in a passage.
    Cite the CBP ruling numbers from the passages that support the pick (none if no ruling fits). reason: one short sentence.
    """

    /// The model's answer counts only if its code is one of the retrieved passages; rulings not in the context are dropped.
    static func validate(htsCode: String, passage: Int, rulings: [String], in ps: [Passage]) -> (Passage, [String])? {
        let d = norm(htsCode)
        let p = ps.first(where: { !d.isEmpty && $0.digits == d })
            ?? ps.first(where: { d.count >= 8 && $0.digits.hasPrefix(d) })
            ?? ps.first(where: { $0.id == passage })
        guard let p else { return nil }
        let inCtx = Set(ps.flatMap { p in p.rulings.map { r in r.number.uppercased() } })
        var cited: [String] = []
        for r in rulings {
            let u = r.trimmingCharacters(in: .whitespaces).uppercased()
            if inCtx.contains(u), !cited.contains(u) { cited.append(u) }
        }
        // The model cited nothing: show the CBP rulings that cite the picked line itself (from the retrieved passage).
        if cited.isEmpty { cited = Array(p.rulings.prefix(2).map { r in r.number.uppercased() }) }
        return (p, cited)
    }
}
