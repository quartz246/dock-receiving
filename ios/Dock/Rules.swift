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

    struct Customer: Codable, Hashable { let suite: String; let name: String; var country: String? = nil }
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

    /// Pounds from a label weight like "11.9 LB" or "5.2 KG".
    static func pounds(_ w: String) -> Double? {
        let u = w.uppercased()
        guard let r = u.range(of: "[0-9]+(\\.[0-9]+)?", options: .regularExpression), let v = Double(u[r]) else { return nil }
        return u.contains("KG") ? v * 2.20462 : v
    }

    struct ShipLabel: Hashable { let title: String; let detail: String; let color: String }
    /// Which physical labels go on the box. Deterministic rules, not AI.
    static func labels(weight: String, fragile: Bool, inspection i: Inspection) -> [ShipLabel] {
        var out: [ShipLabel] = []
        if let lb = pounds(weight), lb >= 50 {
            out.append(.init(title: "HEAVY", detail: String(format: "%.0f lb · team lift", lb), color: "orange"))
        } else if i.handling.contains("heavy") { out.append(.init(title: "HEAVY", detail: "team lift", color: "orange")) }
        switch i.lithium {
        case "in_equipment", "with_equipment":
            out.append(.init(title: "LITHIUM BATTERY MARK", detail: "UN3481 · Li-ion " + (i.lithium == "in_equipment" ? "contained in" : "packed with") + " equipment", color: "red"))
        case "battery_only":
            out.append(.init(title: "LITHIUM BATTERY MARK + CAO", detail: "UN3480 · batteries alone: cargo aircraft only", color: "red"))
        default: if i.handling.contains("lithium_battery") { out.append(.init(title: "LITHIUM BATTERY MARK", detail: "UN3481 · check battery type", color: "red")) }
        }
        if fragile || i.handling.contains("fragile") { out.append(.init(title: "FRAGILE", detail: "handle with care", color: "yellow")) }
        if i.handling.contains("liquid") { out.append(.init(title: "THIS SIDE UP", detail: "liquid inside", color: "yellow")) }
        out.append(.init(title: "CONTENTS", detail: "CN23 customs contents label", color: "gray"))
        return out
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
