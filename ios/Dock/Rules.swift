import Foundation

/// Deterministic checks that decide when the cloud is needed (same rules as the web app's rules.js).
enum Rules {
    static func norm(_ s: String) -> String { s.uppercased().filter { $0.isLetter || $0.isNumber } }

    /// On-device readers confuse the UPS "1Z" prefix with "12".
    static func fixTracking(carrier: String, _ tracking: String) -> String {
        let t = norm(tracking)
        if t.count == 18, t.hasPrefix("12"), t.dropFirst(2).prefix(6).contains(where: { $0.isLetter }) { return "1Z" + t.dropFirst(2) }
        return t
    }

    static func trackingLooksValid(carrier: String, _ t: String) -> Bool {
        let c = norm(carrier)
        func m(_ p: String) -> Bool { t.range(of: p, options: .regularExpression) != nil }
        if c.hasPrefix("UPS") { return m("^1Z[A-Z0-9]{16}$") }
        if c.hasPrefix("FEDEX") { return m("^(\\d{12}|\\d{15}|\\d{20}|\\d{22})$") }
        if c.hasPrefix("USPS") { return m("^(9\\d{21}|9\\d{19}|[A-Z]{2}\\d{9}US)$") }
        if c.hasPrefix("DHL") { return m("^(\\d{10}|JJD\\d+)$") }
        if c.hasPrefix("ONTRAC") { return m("^[CD]\\d{14}$") }
        return t.count >= 10
    }

    static func lev(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }; if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)) }
            prev = cur
        }
        return prev[b.count]
    }

    struct Customer: Codable, Hashable { let suite: String; let name: String }
    enum Match: Equatable { case match(Customer), corrected(Customer, from: String), nameMismatch(Customer), unknown }

    static func matchCustomer(_ list: [Customer], suite: String, name: String) -> Match {
        let s = norm(suite), n = norm(name)
        if let c = list.first(where: { norm($0.suite) == s }) {
            return lev(norm(c.name), n) <= 2 ? .match(c) : .nameMismatch(c)
        }
        if let c = list.first(where: { lev(norm($0.name), n) <= 1 && lev(norm($0.suite), s) <= 2 }) { return .corrected(c, from: suite) }
        return .unknown
    }

    static func escalations(label: LabelRead, match: Match, barcodes: [String]) -> [String] {
        var why: [String] = []
        if match == .unknown { why.append("suite not on file") }
        if case .nameMismatch = match { why.append("name does not match suite") }
        if !trackingLooksValid(carrier: label.carrier, label.tracking) { why.append("tracking fails carrier format") }
        let t = norm(label.tracking)
        if !barcodes.isEmpty, !barcodes.contains(where: { norm($0).contains(t) }) { why.append("barcode disagrees with printed tracking") }
        return why
    }

    static let hs: [String: String] = load("hs6") ?? [:]
    static let customers: [Customer] = load("demo-customers") ?? []
    static func load<T: Decodable>(_ name: String) -> T? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"), let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    static func hsLookup(_ code: String) -> (String, String)? {
        let c = String(code.filter(\.isNumber).prefix(6))
        guard c.count == 6, let d = hs[c] else { return nil }
        return (c, d)
    }
}
