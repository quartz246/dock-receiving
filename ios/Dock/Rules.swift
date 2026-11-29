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

// MARK: - Warehouse layout + put-away rules
// Port of app/src/warehouse.js. Deterministic: the AI describes the parcel, these rules decide where it goes.
// Keep zones, codes, rule order, consolidation, homeBay math and the receipt-id alphabet identical to the web app.

enum Zone: String, CaseIterable, Codable, Hashable, Sendable {
    case shelf, floor, dg, cage, hold
    /// The area's name in the business that is set up (a shop's "Back room" is a forwarder's "Large box floor").
    var name: String { Business.current.area(self).name }
    /// ZONES[zone].color in warehouse.js.
    var hex: UInt32 {
        switch self {
        case .shelf: 0x5aa9ff
        case .floor: 0xffb648
        case .dg: 0xff5d5d
        case .cage: 0xc77dff
        case .hold: 0xff8fa3
        }
    }
    /// Firestore `status` for a parcel stored in this zone.
    var status: String {
        switch self {
        case .shelf, .floor: "stored"
        case .dg: "dg"
        case .cage: "damage"
        case .hold: "hold"
        }
    }
    var symbol: String {
        switch self {
        case .shelf: "square.grid.3x3.fill"
        case .floor: "shippingbox.fill"
        case .dg: "flame.fill"
        case .cage: "exclamationmark.triangle.fill"
        case .hold: "hand.raised.fill"
        }
    }
}

// MARK: - Business profile: the same five kinds of place, named and described for each kind of small business

enum Business: String, CaseIterable, Identifiable, Sendable {
    case seller, shop, cafe, forwarder
    var id: String { rawValue }

    static let key = "dock.business"
    static var chosen: Bool { UserDefaults.standard.string(forKey: key) != nil }
    static var current: Business {
        get { UserDefaults.standard.string(forKey: key).flatMap(Business.init(rawValue:)) ?? .seller }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var title: String {
        switch self {
        case .shop: "Shop"
        case .cafe: "Café or restaurant"
        case .seller: "Small business shipping abroad"
        case .forwarder: "Forwarding warehouse"
        }
    }
    var about: String {
        switch self {
        case .shop: "Stock deliveries for the sales floor and the back room"
        case .cafe: "Food and supplies: dry store, cold storage, returns"
        case .seller: "Customs code, paperwork, packaging and labels for every item you ship"
        case .forwarder: "Customers' parcels by suite, customs, outbound shipments"
        }
    }
    var symbol: String {
        switch self {
        case .shop: "bag.fill"
        case .cafe: "cup.and.saucer.fill"
        case .seller: "shippingbox.fill"
        case .forwarder: "airplane"
        }
    }
    /// Deliveries carry a customer suite to match against the customer file (forwarding only).
    var usesSuites: Bool { self == .forwarder }
    /// Destinations offered when the business itself chooses where an item ships (ISO codes).
    static let destinations = ["CA", "MX", "GB", "DE", "FR", "IN", "AE", "BR", "JP", "AU", "NG", "MA"]
    static var shipTo: String {
        get { UserDefaults.standard.string(forKey: "dock.shipto") ?? "DE" }
        set { UserDefaults.standard.set(newValue, forKey: "dock.shipto") }
    }
    /// Goods cross a border, so a customs code is worked out.
    var customs: Bool { self == .forwarder || self == .seller }

    /// What each kind of place is called here, and what it is for (the text the AI decides from).
    func area(_ z: Zone) -> (name: String, about: String) {
        switch (self, z) {
        case (.shop, .shelf): ("Sales floor", "regular stock that can go straight out for sale")
        case (.shop, .floor): ("Back room", "large, heavy or bulky boxes and overstock")
        case (.shop, .dg): ("Locked cabinet", "hazardous goods: loose lithium batteries, aerosols, perfume")
        case (.shop, .cage): ("Returns shelf", "badly damaged deliveries waiting for a claim or a return")
        case (.shop, .hold): ("Check desk", "anything not understood yet: contents unknown, or a check that is not final")
        case (.cafe, .shelf): ("Dry store", "ambient food and supplies: tins, flour, coffee, packaging")
        case (.cafe, .floor): ("Cold room", "chilled or frozen food, and large or heavy boxes")
        case (.cafe, .dg): ("Chemicals cupboard", "cleaning chemicals, aerosols, gas canisters")
        case (.cafe, .cage): ("Returns", "badly damaged deliveries waiting for a claim or a return")
        case (.cafe, .hold): ("Check desk", "anything not understood yet: contents unknown, or a check that is not final")
        case (.seller, .shelf): ("Pick shelves", "regular stock ready to pick for orders")
        case (.seller, .floor): ("Bulk storage", "large, heavy or oversize boxes and pallets")
        case (.seller, .dg): ("Hazmat cabinet", "dangerous goods: loose lithium batteries, aerosols, perfume")
        case (.seller, .cage): ("Damaged stock", "badly damaged deliveries waiting for a claim or a return")
        case (.seller, .hold): ("Check desk", "contents unknown, prohibited for export, or a check that is not final")
        case (.forwarder, .shelf): ("Customer shelf", "regular parcels of a known customer, on that customer's shelf")
        case (.forwarder, .floor): ("Large box floor", "large, oversize or heavy boxes (50 lb or more) of a known customer")
        case (.forwarder, .dg): ("Dangerous goods", "loose lithium batteries, aerosols, perfume")
        case (.forwarder, .cage): ("Damage cage", "major damage; the customer decides what happens")
        case (.forwarder, .hold): ("Compliance hold", "unknown customer, contents unknown, prohibited at the destination, or a check that is not final")
        }
    }

    /// Instructions for the put-away decision, written from this business's own areas.
    var placerInstructions: String {
        let lines = Zone.allCases.map { z in "\(z.rawValue) = \(area(z).name): \(area(z).about)." }
        return "You decide where a delivery is put away at a small business (\(title.lowercased())). Pick one zone.\n"
            + lines.joined(separator: "\n")
            + "\nUse only the facts given. The reason is at most 8 words, like \"oversize, 80 lb\" or \"major damage\"."
    }
}

enum Warehouse {
    /// DEFAULT_LAYOUT in warehouse.js.
    struct Layout: Sendable {
        var aisles = ["A", "B", "C", "D", "E", "F"]
        var bays = 12
        var levels = 4
        var perBin = 4
        var floorSpots = 24
        var dgSpots = 8
        var cageSpots = 8
        var holdSpots = 8
        var heavyLb: Double = 50
        /// `(layout[zone === 'shelf' ? 'floor' : zone] || layout.floor).spots`
        func spots(_ z: Zone) -> Int {
            switch z {
            case .shelf, .floor: floorSpots
            case .dg: dgSpots
            case .cage: cageSpots
            case .hold: holdSpots
            }
        }
    }
    static let layout = Layout()

    /// The parcel facts the rules read (the `pkg` object on the web).
    struct Pkg: Sendable {
        var condition = ""
        var lithium = ""
        var handling: [String] = []
        var destinationVerdict = ""
        var customsDescription = ""
        var contents = ""
        var sizeClass = ""
        init() {}
        init(_ i: Inspection) {
            condition = i.condition; lithium = i.lithium; handling = i.handling; destinationVerdict = i.destinationVerdict
            customsDescription = i.customsDescription; contents = i.contents; sizeClass = i.sizeClass
        }
    }

    /// One parcel in the building: {suite, location:{zone, code}}.
    struct Stock: Codable, Hashable, Sendable {
        var suite: String
        var zone: String
        var code: String
        var condition: String = ""
        var goods: String? = nil
        // Outbound needs these (optional so phones with an older cached inventory still decode it).
        var status: String? = nil
        var destinationVerdict: String? = nil
        var weightLb: Double? = nil
        var at: String? = nil
        var destination: String? = nil
    }

    struct Decision: Hashable, Sendable {
        let zone: Zone
        let code: String
        let why: [String]
        /// Who chose the zone: Gemini through Firebase AI Logic, the on-device model, or nil = the safety rules alone.
        var by: Source? = nil
        var ms: Int? = nil
    }

    static func pad(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }

    /// Stable shelf bay for a customer suite, so a customer's parcels always meet in the same bay.
    static func homeBay(_ suite: String, _ L: Layout = layout) -> (aisle: String, bay: Int) {
        let digits = suite.filter { $0.isASCII && $0.isNumber }
        let n = digits.isEmpty ? 0 : (Int(String(digits.suffix(5))) ?? 0)
        return (L.aisles[n % L.aisles.count], (n / L.aisles.count) % L.bays + 1)
    }

    /// Zone + reasons. Order matters: identity/compliance problems beat damage, damage beats DG, DG beats size.
    /// `forceHold`: a reason that sends the parcel to compliance hold no matter what (a preliminary on-device check).
    static func decideZone(known: Bool, weightLb: Double?, pkg: Pkg?, forceHold: String? = nil, _ L: Layout = layout) -> (zone: Zone, why: [String]) {
        let h = pkg?.handling ?? []
        var why: [String] = []
        if let forceHold { why.append(forceHold) }
        if !known { why.append("suite not on file") }
        if pkg?.destinationVerdict == "prohibited" { why.append("prohibited at destination") }
        let desc = (pkg?.customsDescription.isEmpty == false ? pkg?.customsDescription : pkg?.contents) ?? ""
        let unknownContents = desc.lowercased() == "unknown"
        // A crushed sealed box goes to the damage cage even if its contents are unknown: it is opened there for the
        // customer's damage photos, which also answers what is inside. Unknown suite or prohibited goods still hold.
        if why.isEmpty, unknownContents, pkg?.condition == "major_damage" {
            return (.cage, ["major damage: customer decides", "contents unknown: open with damage photos"])
        }
        if unknownContents { why.append("contents unknown") }
        if !why.isEmpty { return (.hold, why) }
        if pkg?.condition == "major_damage" { return (.cage, ["major damage: customer decides"]) }
        if pkg?.lithium == "battery_only" { why.append("lithium batteries shipped alone") }
        if h.contains("aerosol") { why.append("aerosol") }
        if h.contains("perfume") { why.append("perfume (flammable)") }
        if !why.isEmpty { return (.dg, why) }
        if let s = pkg?.sizeClass, s == "large" || s == "oversize" { why.append("\(s) box") }
        if let w = weightLb, w >= L.heavyLb { why.append("\(Int(w.rounded())) lb") }
        if h.contains("oversize") { why.append("oversize") }
        if !why.isEmpty { return (.floor, why) }
        return (.shelf, ["regular parcel"])
    }

    /// Safety limits for the AI's choice: the zones a parcel with these facts may go to. The model picks inside them.
    static func allowedZones(known: Bool, pkg: Pkg?, forceHold: Bool) -> Set<Zone> {
        let h = pkg?.handling ?? []
        let desc = (pkg?.customsDescription.isEmpty == false ? pkg?.customsDescription : pkg?.contents) ?? ""
        let unknownContents = desc.lowercased() == "unknown"
        if forceHold || !known || pkg?.destinationVerdict == "prohibited" { return [.hold] }
        if pkg?.condition == "major_damage" { return [.cage, .hold] }
        if unknownContents { return [.hold] }
        if pkg?.lithium == "battery_only" || h.contains("aerosol") || h.contains("perfume") { return [.dg, .hold] }
        return [.shelf, .floor]
    }

    /// Concrete location given what is already in the building (live from Firestore).
    static func assignLocation(suite: String, known: Bool, weightLb: Double?, pkg: Pkg?, inStock: [Stock], forceHold: String? = nil, _ L: Layout = layout) -> Decision {
        let (zone, why) = decideZone(known: known, weightLb: weightLb, pkg: pkg, forceHold: forceHold, L)
        return assign(zone: zone, why: why, suite: suite, inStock: inStock, L)
    }

    /// The free cell in a zone, given what is already in the building.
    static func assign(zone: Zone, why: [String], suite: String, inStock: [Stock], _ L: Layout = layout) -> Decision {
        var used: [String: Int] = [:]
        for r in inStock where !r.code.isEmpty { used[r.code, default: 0] += 1 }

        if zone == .shelf {
            // Consolidate: same customer already on a shelf with room -> same bin.
            let mine = inStock.filter { $0.suite == suite && $0.zone == Zone.shelf.rawValue }
            for r in mine where (used[r.code] ?? 0) < L.perBin {
                return Decision(zone: zone, code: r.code, why: why + ["with \(mine.count) other parcel\(mine.count > 1 ? "s" : "") of \(suite)"])
            }
            let (aisle, bay) = homeBay(suite, L)
            for lv in 1...L.levels {
                let code = "\(aisle)-\(pad(bay))-\(lv)"
                if (used[code] ?? 0) < L.perBin { return Decision(zone: zone, code: code, why: why) }
            }
            // Home bay full: next bay in the same aisle.
            for b in 1...L.bays { for lv in 1...L.levels {
                let code = "\(aisle)-\(pad(b))-\(lv)"
                if (used[code] ?? 0) == 0 { return Decision(zone: zone, code: code, why: why + ["home bay full"]) }
            } }
        }
        let prefix = [Zone.floor: "FL", .dg: "DG", .cage: "DC", .hold: "HD"][zone] ?? "FL"
        for i in 1...L.spots(zone) {
            let code = "\(prefix)-\(pad(i))"
            if (used[code] ?? 0) == 0 { return Decision(zone: zone, code: code, why: why) }
        }
        return Decision(zone: zone, code: "\(prefix)-OVF", why: why + ["zone full: overflow"])
    }

    /// Short receipt id, readable on a label: R-XXXXXXX (Crockford base32).
    static func receiptId() -> String {
        let a = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var g = SystemRandomNumberGenerator()
        return "R-" + String((0..<7).map { _ in a[Int(UInt8.random(in: 0...255, using: &g) & 31)] })
    }

    /// "A-03-2" -> "A-03" (the bay cell on the map); floor/DG/cage/hold codes map to themselves.
    static func cell(_ code: String) -> String {
        let p = code.split(separator: "-")
        return p.count == 3 ? "\(p[0])-\(p[1])" : code
    }
}

// MARK: - Shipping (port of app/src/shipping.js)
// Ready = in the building on a customer shelf or the large box floor, not damaged, not prohibited at the destination.
// Damage cage and compliance hold never ship from here: they need a person's decision first. Dangerous goods ship with
// a dangerous goods sheet drafted at shipment prep.

enum Shipping {
    struct Parcel: Hashable, Identifiable {
        let rid: String
        let stock: Warehouse.Stock
        var id: String { rid }
    }
    struct Shipment: Identifiable {
        let suite: String
        let name: String
        let country: String
        let parcels: [Parcel]     // pick order
        let oldest: String
        let lb: Double
        let held: Int
        var id: String { suite }
        var stops: [Stop] { Shipping.pickStops(parcels) }
    }
    struct Stop: Identifiable {
        let code: String
        let zone: String
        var parcels: [Parcel]
        var id: String { code }
    }

    static let readyZones: Set<String> = ["shelf", "floor"]

    static func isShippable(_ r: Warehouse.Stock) -> Bool {
        // A parcel in the dangerous goods area ships too: shipment prep drafts its dangerous goods sheet for the shipper to confirm.
        ((r.status == "stored" && readyZones.contains(r.zone)) || (r.status == "dg" && r.zone == "dg"))
            && r.condition != "major_damage" && r.condition != "no_parcel"
            && r.destinationVerdict != "prohibited"
    }

    /// Walking order: shelf aisles A→F, bays ascending, levels ascending; then the large box floor by spot.
    static func pickKey(_ code: String) -> [Int] {
        let p = code.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if p.count == 3, p[0].count == 1, let c = p[0].unicodeScalars.first, ("A"..."Z").contains(c),
           let bay = Int(p[1]), let lv = Int(p[2]), p[1].allSatisfy(\.isNumber), p[2].allSatisfy(\.isNumber) {
            return [0, Int(c.value), bay, lv]
        }
        if p.count == 2, p[0] == "FL", let n = Int(p[1]), p[1].allSatisfy(\.isNumber) { return [1, 0, n, 0] }
        return [1, 0, 999, 0]
    }
    static func pickOrder(_ a: Parcel, _ b: Parcel) -> Bool { pickKey(a.stock.code).lexicographicallyPrecedes(pickKey(b.stock.code)) }

    /// Best first: the customer whose oldest ready parcel has waited longest (FIFO), ties broken by more parcels.
    static func readyShipments(_ inStock: [String: Warehouse.Stock], customers: [Rules.Customer] = Rules.customers) -> [Shipment] {
        var bySuite: [String: [Parcel]] = [:]
        for (rid, r) in inStock where isShippable(r) && !r.suite.isEmpty { bySuite[r.suite, default: []].append(Parcel(rid: rid, stock: r)) }
        let names = Dictionary(customers.map { ($0.suite, $0) }, uniquingKeysWith: { a, _ in a })
        return bySuite.map { suite, ps in
            let parcels = ps.sorted { pickOrder($0, $1) || (!pickOrder($1, $0) && $0.rid < $1.rid) }
            let ats = parcels.map { $0.stock.at ?? "undefined" }   // JS String(undefined)
            let lb = parcels.reduce(0) { $0 + ($1.stock.weightLb ?? 0) }
            let held = inStock.values.filter { $0.suite == suite && !isShippable($0) }.count
            return Shipment(suite: suite, name: names[suite]?.name ?? "", country: names[suite]?.country ?? parcels[0].stock.destination ?? "",
                            parcels: parcels, oldest: ats.min() ?? "", lb: lb, held: held)
        }.sorted { a, b in a.oldest != b.oldest ? a.oldest < b.oldest : (a.parcels.count != b.parcels.count ? a.parcels.count > b.parcels.count : a.suite < b.suite) }
    }

    /// Parcels in the same bin are one stop.
    static func pickStops(_ parcels: [Parcel]) -> [Stop] {
        var stops: [Stop] = []
        for r in parcels {
            if let last = stops.last, last.code == r.stock.code { stops[stops.count - 1].parcels.append(r) }
            else { stops.append(Stop(code: r.stock.code, zone: r.stock.zone, parcels: [r])) }
        }
        return stops
    }
}

// MARK: - Packing plan: Gemini proposes, these rules override or add (deterministic, same for every worker)

enum Packing {
    struct Plan: Hashable, Sendable {
        var boxType: String
        var voidFill: Bool
        var fragile: Bool
        var battery: String          // red line on the card; "" if none
        var carrierNotes: String
        var extras: [String]         // "sealed bag", "this side up"
        var doNotShip: Bool
        var summary: String
        var boxName: String { Packing.boxName(boxType) }
    }

    static func boxName(_ t: String) -> String {
        switch t {
        case "single_wall": "Single-wall box"
        case "double_wall": "Double-wall box"
        case "crate": "Wooden crate"
        case "original_box_ok": "Original box"
        default: "Box"
        }
    }

    static let fragileWords = ["glass", "ceramic", "porcelain", "crystal", "mirror", "china", "vase", "wine"]

    static func plan(_ i: Inspection, condition: String, weightLb: Double?, fragileLabel: Bool) -> Plan {
        var p = Plan(boxType: i.boxType.isEmpty ? "single_wall" : i.boxType, voidFill: i.voidFill, fragile: i.fragileHandling,
                     battery: i.batteryHandling, carrierNotes: i.carrierNotes, extras: [], doNotShip: false, summary: "")
        var ruled = false
        let goods = (i.customsDescription + " " + i.contents).lowercased()
        let lithium = i.lithium != "none" && !i.lithium.isEmpty || i.handling.contains("lithium_battery")
        switch i.lithium {
        case "in_equipment", "with_equipment":
            p.battery = "UN3481 lithium mark; terminals protected, device switched off"; ruled = true
        case "battery_only":
            p.battery = "UN3480 lithium mark; cargo aircraft only; ≤30% state of charge"; ruled = true
        default:
            if i.handling.contains("lithium_battery") && p.battery.isEmpty { p.battery = "Lithium battery: check type before labelling"; ruled = true }
        }
        if lithium && condition == "major_damage" {
            p.doNotShip = true; p.battery = "Do not ship: damaged lithium battery. Hold."; ruled = true
        }
        if fragileLabel || i.handling.contains("fragile") || p.fragile || fragileWords.contains(where: goods.contains) {
            if p.boxType != "crate" { p.boxType = "double_wall" }
            p.voidFill = true; p.fragile = true; ruled = true
        }
        if let w = weightLb, w >= 50 {
            if p.boxType != "crate" { p.boxType = w >= 100 ? "crate" : "double_wall" }
            ruled = true
        }
        if i.handling.contains("liquid") { p.extras += ["sealed bag", "this side up"]; ruled = true }

        if p.doNotShip {
            p.summary = "Do not ship: damaged lithium battery. Hold."
        } else if !ruled && !i.packSummary.isEmpty {
            p.summary = i.packSummary
        } else {
            var parts = [p.boxName + (p.voidFill ? " with void fill" : "")]
            if p.fragile { parts.append("fragile, handle with care") }
            if !p.extras.isEmpty { parts.append("liquid in a sealed bag, this side up") }
            if !p.battery.isEmpty { parts.append(p.battery.hasPrefix("UN") ? "apply the " + p.battery : p.battery) }
            p.summary = parts.joined(separator: "; ") + "."
        }
        return p
    }
}
