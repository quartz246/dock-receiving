package com.viabox.dock

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlin.math.roundToInt

// FireDock warehouse rules. Port of ios/Dock/Rules.swift (the parts the industrial flow uses): same layout,
// same cell codes, same safety limits, same shipping readiness. Plain Kotlin, so the JVM tests run the real thing.

val JSON = Json { ignoreUnknownKeys = true; explicitNulls = false; isLenient = true; encodeDefaults = true }

@Serializable data class Customer(val suite: String, val name: String, val country: String = "")

enum class Zone(val title: String, val status: String, val prefix: String) {
    shelf("Customer shelves", "stored", ""), floor("Large box floor", "stored", "FL"), dg("Dangerous goods", "dg", "DG"),
    cage("Damage cage", "damage", "DC"), hold("Compliance hold", "hold", "HD")
}

/** One parcel in the building (a Firestore `receipts` document, the fields the app needs). */
data class Stock(val rid: String, val suite: String, val zone: String, val code: String, val condition: String = "", val goods: String? = null,
                 val status: String? = null, val verdict: String? = null, val weightLb: Double? = null, val at: String? = null,
                 val destination: String? = null, val hasPhoto: Boolean = false, val prep: String? = null,
                 /** none | in_equipment | with_equipment | battery_only, from Gemini's look at the contents photo. */
                 val lithium: String? = null, val hs6: String? = null, val qty: Int = 1)

data class Decision(val zone: Zone, val code: String, val why: List<String>, val by: String? = null, val ms: Int = 0)

/** What the label says, read on the device. */
data class LabelRead(val suite: String = "", val recipient: String = "", val carrier: String = "", val tracking: String = "", val weight: String = "", val fragile: Boolean = false)

object Rules {
    var customers: List<Customer> = emptyList()

    fun norm(s: String) = s.uppercase().filter { it.isLetterOrDigit() }
    fun pounds(w: String): Double? {
        val u = w.uppercase()
        val v = Regex("[0-9]+(\\.[0-9]+)?").find(u)?.value?.toDoubleOrNull() ?: return null
        return if (u.contains("KG")) v * 2.20462 else v
    }
    fun lev(a: String, b: String): Int {
        if (a == b) return 0
        var prev = IntArray(b.length + 1) { it }
        for (i in 1..a.length) {
            val cur = IntArray(b.length + 1); cur[0] = i
            for (j in 1..b.length) cur[j] = minOf(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1)
            prev = cur
        }
        return prev[b.length]
    }

    /** The customer on file for this label: by suite, or by name with a suite one or two characters off (then the suite is corrected). */
    fun match(suite: String, name: String): Customer? {
        val s = norm(suite); val n = norm(name)
        customers.firstOrNull { norm(it.suite) == s }?.let { return it }
        if (n.isEmpty()) return null
        return customers.firstOrNull { lev(norm(it.name), n) <= 1 && lev(norm(it.suite), s) <= 2 }
    }

    /** Label text (from the on-device text reader) -> the facts. Patterns only; nothing is guessed. */
    fun parseLabel(text: String): LabelRead {
        val lines = text.lines().map { it.trim() }.filter { it.isNotEmpty() }
        val up = text.uppercase()
        val suite = Regex("""\bVBX[\s-]?(\d{4,6})\b""").find(up)?.let { "VBX-" + it.groupValues[1] } ?: ""
        val compact = up.replace(Regex("""(?<=[A-Z0-9])[ ](?=[A-Z0-9])"""), "")
        val (carrier, tracking) = when {
            Regex("""1Z[A-Z0-9]{16}""").containsMatchIn(compact) -> "UPS" to Regex("""1Z[A-Z0-9]{16}""").find(compact)!!.value
            Regex("""\b(9[2345]\d{20}|9\d{21})\b""").containsMatchIn(compact) -> "USPS" to Regex("""\b(9[2345]\d{20}|9\d{21})\b""").find(compact)!!.value
            up.contains("FEDEX") || up.contains("FED EX") -> "FedEx" to (Regex("""\b(\d{12}|\d{15}|\d{20})\b""").find(compact)?.value ?: "")
            up.contains("DHL") -> "DHL" to (Regex("""\b(JJD\d{10,}|\d{10})\b""").find(compact)?.value ?: "")
            up.contains("UPS") -> "UPS" to ""
            up.contains("USPS") || up.contains("PRIORITY MAIL") -> "USPS" to ""
            up.contains("AMAZON") -> "Amazon" to (Regex("""\bTBA\d{9,}\b""").find(compact)?.value ?: "")
            else -> "" to ""
        }
        val weight = Regex("""(\d+(\.\d+)?)\s?(LBS?|KGS?)\b""").find(up)?.let { it.groupValues[1] + " " + it.groupValues[3].take(2) } ?: ""
        // The recipient is the line above the suite line (labels put the name over the address).
        val si = lines.indexOfFirst { it.uppercase().contains("VBX") }
        var name = ""
        if (si > 0) for (k in si - 1 downTo maxOf(0, si - 3)) {
            val l = lines[k].replace(Regex("""^(SHIP\s*TO|TO|DELIVER TO)\s*:?\s*""", RegexOption.IGNORE_CASE), "")
            if (Regex("""^[A-Za-z][A-Za-z.' -]{3,40}$""").matches(l) && l.split(" ").size in 2..4) { name = l; break }
        }
        return LabelRead(suite, name, carrier, tracking, weight, up.contains("FRAGILE"))
    }

    // MARK: Layout and cells (aisles A to F, 12 bays, 4 levels, 4 parcels per bin; floor 24, cage 8, hold 8)
    private val aisles = listOf("A", "B", "C", "D", "E", "F")
    private const val BAYS = 12; private const val LEVELS = 4; private const val PER_BIN = 4
    fun pad(n: Int) = if (n < 10) "0$n" else "$n"
    fun homeBay(suite: String): Pair<String, Int> {
        val n = suite.filter { it in '0'..'9' }.takeLast(5).toIntOrNull() ?: 0
        return aisles[n % aisles.size] to (n / aisles.size) % BAYS + 1
    }

    /** The zones the safety limits allow, whatever a model answers. Weight is a limit, not a judgment. */
    fun allowed(known: Boolean, damaged: Boolean, lb: Double?): Set<Zone> = when {
        !known -> setOf(Zone.hold)
        damaged -> setOf(Zone.cage, Zone.hold)
        lb == null -> setOf(Zone.shelf, Zone.floor)
        lb >= 50 -> setOf(Zone.floor)
        else -> setOf(Zone.shelf)
    }
    fun limitZone(known: Boolean, damaged: Boolean, lb: Double?): Zone = if (!known) Zone.hold else if (damaged) Zone.cage else if ((lb ?: 0.0) >= 50) Zone.floor else Zone.shelf
    fun limitReason(z: Zone) = when (z) { Zone.hold -> "customer not on file"; Zone.cage -> "marked damaged"; Zone.floor -> "50 lb or more"; else -> "customer on file" }

    /** The free cell in a zone, given what is already in the building. */
    fun assign(zone: Zone, why: List<String>, suite: String, inStock: Collection<Stock>): Decision {
        val used = HashMap<String, Int>()
        for (r in inStock) if (r.code.isNotEmpty()) used[r.code] = (used[r.code] ?: 0) + 1
        if (zone == Zone.shelf) {
            val mine = inStock.filter { it.suite == suite && it.zone == "shelf" }
            for (r in mine) if ((used[r.code] ?: 0) < PER_BIN) return Decision(zone, r.code, why + "with ${mine.size} other parcel${if (mine.size > 1) "s" else ""} of $suite")
            val (aisle, bay) = homeBay(suite)
            for (lv in 1..LEVELS) { val c = "$aisle-${pad(bay)}-$lv"; if ((used[c] ?: 0) < PER_BIN) return Decision(zone, c, why) }
            for (b in 1..BAYS) for (lv in 1..LEVELS) { val c = "$aisle-${pad(b)}-$lv"; if ((used[c] ?: 0) == 0) return Decision(zone, c, why + "home bay full") }
        }
        val prefix = zone.prefix.ifEmpty { "FL" }
        val spots = if (zone == Zone.shelf || zone == Zone.floor) 24 else 8
        for (i in 1..spots) { val c = "$prefix-${pad(i)}"; if ((used[c] ?: 0) == 0) return Decision(zone, c, why) }
        return Decision(zone, "$prefix-OVF", why + "zone full: overflow")
    }

    fun receiptId(): String = "R-" + (0 until 7).map { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".random() }.joinToString("")

    // MARK: Shipping. Ready = on a customer shelf or the large box floor, not damaged, not prohibited at the destination.
    fun shippable(r: Stock) = r.status == "stored" && (r.zone == "shelf" || r.zone == "floor") && r.condition != "major_damage" && r.verdict != "prohibited"

    data class Shipment(val suite: String, val name: String, val country: String, val parcels: List<Stock>) {
        val lb: Double get() = parcels.sumOf { it.weightLb ?: 0.0 }
    }
    /** One shipment per customer with parcels ready, the one waiting longest first; parcels in walking order. */
    fun shipments(stock: Collection<Stock>): List<Shipment> =
        stock.filter { shippable(it) && customers.any { c -> c.suite == it.suite } }.groupBy { it.suite }.map { (suite, list) ->
            val c = customers.first { it.suite == suite }
            Shipment(suite, c.name, c.country, list.sortedBy { it.code })
        }.sortedBy { s -> s.parcels.minOf { it.at ?: "" } }

    val countries = mapOf("GB" to "United Kingdom", "DE" to "Germany", "AU" to "Australia", "IN" to "India", "AE" to "United Arab Emirates", "BR" to "Brazil",
        "CA" to "Canada", "MX" to "Mexico", "FR" to "France", "JP" to "Japan", "NG" to "Nigeria", "ZA" to "South Africa", "SG" to "Singapore", "ES" to "Spain", "IT" to "Italy")
    fun country(code: String) = countries[code.uppercase()] ?: code

    // MARK: Documents
    data class Line(val rid: String, val code: String, val goods: String, val qty: Int, val hs6: String, val lb: Double?, val packing: String, val hsNote: String)
    data class Doc(val id: String, val title: String, val boxes: List<Pair<String, String>>, val columns: List<String>, val rows: List<List<String>>,
                   val remarksTitle: String = "", val remarks: List<String> = emptyList(), val fields: List<String> = emptyList())
    const val SHIPPER = "FireDock Demo Forwarding\n(demo data, not a real company)"
    private fun lb(v: Double?) = v?.let { "${(it * 10).roundToInt() / 10.0} lb" } ?: "to weigh"

    /** Commercial invoice, packing list and customs declaration for one shipment. `named` = with the consignee's name
     *  (the printed copy in the building); false for the copy queued in Firestore, which says "(name on file)". */
    fun docs(x: Shipment, lines: List<Line>, date: String, named: Boolean = true): List<Doc> {
        val country = country(x.country)
        val consignee = (if (named) x.name else "(name on file)") + "\nSuite ${x.suite}\n$country"
        val ref = "S-${x.suite}"
        val total = lb(lines.sumOf { it.lb ?: 0.0 })
        fun hs(l: Line) = l.hs6.ifEmpty { "to confirm" }
        val head = listOf("Reference" to ref, "Date" to date)
        return listOf(
            Doc("$ref-invoice", "Commercial invoice", head + listOf("Shipper / exporter" to SHIPPER, "Consignee" to consignee, "Country of destination" to country, "Total gross weight" to total),
                listOf("No", "Description of goods", "Qty", "HS code", "Weight", "Unit value", "Total"),
                lines.mapIndexed { n, l -> listOf("${n + 1}", l.goods, "${l.qty}", hs(l), lb(l.lb), "", "") },
                fields = listOf("Currency and total value", "Country of origin", "Reason for export", "Terms of sale (Incoterms)", "Signature and date")),
            Doc("$ref-packing", "Packing list", head + listOf("Consignee" to consignee, "Parcels" to "${lines.size}", "Total gross weight" to total, "Shipper" to SHIPPER),
                listOf("Parcel", "Receipt", "Pick from", "Contents", "Qty", "Weight"),
                lines.mapIndexed { n, l -> listOf("${n + 1} of ${lines.size}", l.rid, l.code, l.goods, "${l.qty}", lb(l.lb)) },
                "HOW TO PACK", lines.mapIndexed { n, l -> "Parcel ${n + 1}: " + l.packing.ifEmpty { "standard single-wall box" } }, listOf("Packed by", "Checked by")),
            Doc("$ref-customs", "Customs declaration", head + listOf("Sender" to SHIPPER, "Addressee" to consignee, "Country of destination" to country, "Category of item" to "Sale of goods  /  Gift  /  Other: ______"),
                listOf("No", "Detailed description of contents", "Qty", "Net weight", "Value", "HS tariff no.", "Origin"),
                lines.mapIndexed { n, l -> listOf("${n + 1}", l.goods, "${l.qty}", lb(l.lb), "", hs(l), "") },
                "HOW THE HS CODES WERE CHOSEN", lines.mapIndexed { n, l -> "Line ${n + 1}: HS ${hs(l)}. ${l.hsNote}" }, listOf("Total value and currency", "Signature of sender and date")),
        )
    }

    private fun esc(s: String) = s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\n", "<br>")
    /** The documents as one printable page set (Android's print service lays it out for any paper size). */
    fun html(docs: List<Doc>): String = buildString {
        append("<html><head><meta charset='utf-8'><style>body{font-family:sans-serif;font-size:11pt;color:#000}h1{font-size:18pt;margin:0 0 8pt}table{width:100%;border-collapse:collapse;margin:8pt 0}")
        append("td,th{border:1px solid #000;padding:4pt 5pt;vertical-align:top;font-size:10pt}th{background:#eee;text-align:left}.b td{width:50%}.k{font-size:8pt;color:#444;text-transform:uppercase}")
        append(".f{border-bottom:1px solid #000;height:22pt;margin-top:10pt;font-size:8pt;color:#444}.doc{page-break-after:always}.doc:last-child{page-break-after:auto}</style></head><body>")
        for (d in docs) {
            append("<div class='doc'><h1>${esc(d.title)}</h1><table class='b'>")
            d.boxes.chunked(2).forEach { r -> append("<tr>"); r.forEach { append("<td><div class='k'>${esc(it.first)}</div>${esc(it.second)}</td>") }; if (r.size == 1) append("<td></td>"); append("</tr>") }
            append("</table><table><tr>"); d.columns.forEach { append("<th>${esc(it)}</th>") }; append("</tr>")
            d.rows.forEach { r -> append("<tr>"); r.forEach { append("<td>${esc(it)}</td>") }; append("</tr>") }
            append("</table>")
            if (d.remarks.isNotEmpty()) { append("<div class='k'>${esc(d.remarksTitle)}</div>"); d.remarks.forEach { append("<div>${esc(it)}</div>") } }
            d.fields.forEach { append("<div class='f'>${esc(it)}</div>") }
            append("</div>")
        }
        append("</body></html>")
    }
    fun text(d: Doc): String = (listOf(d.title.uppercase(), "") + d.boxes.map { "${it.first}: ${it.second.replace("\n", ", ")}" } + listOf("", d.columns.joinToString(" | ")) +
        d.rows.map { it.joinToString(" | ") } + d.remarks).joinToString("\n")
}
