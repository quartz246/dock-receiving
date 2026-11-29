package com.viabox.dock

import androidx.compose.runtime.mutableStateMapOf
import com.google.firebase.Firebase
import com.google.firebase.ai.ai
import com.google.firebase.ai.type.GenerativeBackend
import com.google.firebase.ai.type.Schema
import com.google.firebase.ai.type.content
import com.google.firebase.ai.type.generationConfig
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

// Shipment paperwork beyond the three standard documents, the same as the iPhone app (ios/Dock/Station.swift) and the
// web app (app/src/paperwork.js):
//  - the shipment checklist: Gemini, through Firebase AI Logic, lists what has to be done before the shipment leaves;
//    items the facts make mandatory are added by a rule if the model left them out;
//  - the dangerous goods sheet for a parcel with lithium batteries (drafted from fixed lists of marks and rules);
//  - the export filing: a rule in the code decides whether one is needed (a line worth more than USD 2,500);
//    Gemini only prepares it. Nothing is filed from here, and no ITN is ever made up.
object Paperwork {
    const val EEI_THRESHOLD = 2500.0
    const val BY = "Gemini · Firebase AI Logic"
    val dgMarks = listOf("Lithium battery mark with the UN number and a phone number", "Class 9A lithium battery hazard label", "Cargo Aircraft Only label")
    val dgCitations = listOf("49 CFR 173.185", "IATA DGR Packing Instruction 965", "IATA DGR Packing Instruction 966", "IATA DGR Packing Instruction 967",
        "IATA DGR Packing Instruction 968", "IATA DGR Packing Instruction 969", "IATA DGR Packing Instruction 970")

    data class Check(val task: String, val why: String, val kind: String, val done: Boolean = false, val by: String = BY)
    data class Eei(val lines: List<Int>, val prepared: Boolean = false, val citation: String = "", val license: String = "", val code: String = "", val origin: String = "", val note: String = "", val ms: Int = 0)
    data class Dg(val un: String = "", val configuration: String = "", val packing: String = "", val marks: List<String> = emptyList(), val limits: String = "", val citations: List<String> = emptyList(), val ms: Int = 0, val error: String = "")

    /** Declared value in USD per receipt, typed at shipment prep. */
    val values = mutableStateMapOf<String, Double>()
    val checklist = mutableStateMapOf<String, List<Check>>()     // suite ->
    val eei = mutableStateMapOf<String, Eei>()                    // suite ->
    val dg = mutableStateMapOf<String, Dg>()                      // rid ->
    val busy = mutableStateMapOf<String, Boolean>()               // suite ->
    private val asked = HashMap<String, String>()

    fun lithium(p: Stock) = !p.lithium.isNullOrEmpty() && p.lithium != "none"
    fun over(x: Rules.Shipment) = x.parcels.withIndex().filter { (values[it.value.rid] ?: 0.0) > EEI_THRESHOLD }

    /** One typed call to Gemini through Firebase AI Logic; up to three tries on a busy or dropped answer. */
    private suspend fun ask(schema: Schema, system: String, prompt: String, what: String): JsonObject {
        var last: Throwable? = null
        for (n in 1..3) {
            try {
                return withTimeout(30_000) {
                    val model = Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(modelName = Cloud.MODEL,
                        generationConfig = generationConfig { responseMimeType = "application/json"; responseSchema = schema; temperature = 0f },
                        systemInstruction = content("system") { text(system) })
                    val t = model.generateContent(prompt).text ?: throw IllegalStateException("empty answer")
                    JSON.parseToJsonElement(t.substring(t.indexOf('{'), t.lastIndexOf('}') + 1)) as JsonObject
                }
            } catch (e: Throwable) { last = e; dlog.error("[Dock] $what: try $n failed: ${e.javaClass.simpleName} ${e.message?.take(120)}"); delay(800L * n) }
        }
        throw last ?: IllegalStateException(what)
    }
    private fun JsonObject.s(k: String) = this[k]?.jsonPrimitive?.contentOrNull?.trim() ?: ""
    private fun JsonObject.list(k: String) = try { this[k]?.jsonArray?.mapNotNull { it.jsonPrimitive.contentOrNull } ?: emptyList() } catch (_: Exception) { emptyList() }

    /** Runs once every parcel of the shipment is prepared, and again when a declared value changes. */
    suspend fun run(x: Rules.Shipment) {
        val key = x.parcels.joinToString(",") { "${it.rid}=${(values[it.rid] ?: 0.0).toInt()}:${Station.prepState(it).goods}" }
        if (asked[x.suite] == key || busy[x.suite] == true) return
        if (!Cloud.enabled || !Net.online) return
        asked[x.suite] = key; busy[x.suite] = true
        val country = Rules.country(x.country)
        try {
            // 1. export filing: the rule decides, Gemini prepares
            val ov = over(x)
            if (ov.isEmpty()) { eei.remove(x.suite); dlog.notice("[Dock] EEI needed=false (no line over USD 2,500, rule in code)") }
            else {
                val t0 = System.currentTimeMillis()
                var d = Eei(ov.map { it.index + 1 })
                val lines = ov.joinToString("\n") { (i, p) -> val s = Station.prepState(p); "Line ${i + 1}: ${s.goods}, quantity ${s.qty}, tariff number ${s.hs6.ifEmpty { "unknown" }}, declared value USD ${(values[p.rid] ?: 0.0).toInt()}" }
                try {
                    val r = ask(Schema.obj(mapOf(
                        "citation" to Schema.enumeration(listOf("15 CFR 30.2(a)(1)", "15 CFR 30.2(a)(1)(iv)", "to confirm"), "The section of 15 CFR Part 30 that requires this filing"),
                        "licenseCode" to Schema.enumeration(listOf("C33", "to confirm"), "AES licence code. C33 means no licence required."),
                        "exportInfoCode" to Schema.enumeration(listOf("OS", "GS", "to confirm"), "AES export information code"),
                        "origin" to Schema.enumeration(listOf("D", "F", "?"), "D if made in the United States, F if foreign-made, ? if unknown"),
                        "note" to Schema.string("One short sentence on what the filer must check before filing. No invented numbers."))),
                        "You help a small US freight forwarder prepare Electronic Export Information (EEI) for the Automated Export System. You suggest the codes; a person confirms them before filing. Never invent an ITN, an EIN or a licence number.",
                        "Shipment from the United States to $country. These lines are each worth more than USD 2,500, so Electronic Export Information must be filed in the Automated Export System:\n$lines\nPrepare the filing: the codes, the origin, the rule, and what the filer must check.", "EEI filing")
                    d = d.copy(prepared = true, citation = r.s("citation"), license = r.s("licenseCode"), code = r.s("exportInfoCode"), origin = r.s("origin"), note = r.s("note"), ms = (System.currentTimeMillis() - t0).toInt())
                } catch (_: Throwable) {}
                eei[x.suite] = d
                dlog.notice("[Dock] EEI needed=true (rule in code: line over USD 2,500) lines=${d.lines.joinToString(",")} prepared_by=${if (d.prepared) BY else "nobody: could not prepare, retry"} ms=${d.ms}")
            }
            // 2. dangerous goods sheet for each lithium parcel
            for (p in x.parcels.filter { lithium(it) && dg[it.rid]?.error.isNullOrEmpty() && dg[it.rid]?.un.isNullOrEmpty() }) {
                val t0 = System.currentTimeMillis()
                dg[p.rid] = try {
                    val r = ask(Schema.obj(mapOf(
                        "unNumber" to Schema.enumeration(listOf("UN3480", "UN3481", "UN3090", "UN3091", "to confirm"), "UN number for the lithium cells or batteries in this parcel"),
                        "configuration" to Schema.enumeration(listOf("batteries alone", "packed with equipment", "contained in equipment", "to confirm"), "How the batteries are shipped"),
                        "packing" to Schema.string("How to pack it, at most 35 words"),
                        "marks" to Schema.array(Schema.string(), "Marks and labels needed, each copied exactly from the list in the prompt"),
                        "limits" to Schema.string("Limits that apply, at most 30 words; write to confirm where the watt-hour rating is not known"),
                        "citations" to Schema.array(Schema.string(), "The rules relied on, each copied exactly from the list in the prompt"))),
                        "You prepare a draft dangerous goods sheet for a parcel that contains lithium cells or batteries, for a small US shipper. Use only the marks and rules listed in the prompt, copied exactly. Do not invent section numbers, watt-hour ratings or phone numbers. Where a fact is not known, write 'to confirm'. A person confirms every item before shipping.",
                        "Parcel leaving the United States for $country by air or ground. Goods: ${Station.prepState(p).goods}. Lithium battery status seen on the photo: ${p.lithium?.replace('_', ' ')}.\nMarks you may choose from:\n${dgMarks.joinToString("\n") { "- $it" }}\nRules you may cite:\n${dgCitations.joinToString("\n") { "- $it" }}\nPrepare the dangerous goods sheet for this parcel.", "dangerous goods sheet")
                    fun keep(got: List<String>, allowed: List<String>) = allowed.filter { a -> got.any { it.trim().equals(a, ignoreCase = true) } }
                    Dg(r.s("unNumber"), r.s("configuration"), r.s("packing"), keep(r.list("marks"), dgMarks), r.s("limits"), keep(r.list("citations"), dgCitations), (System.currentTimeMillis() - t0).toInt())
                } catch (e: Throwable) { Dg(error = e.message ?: e.javaClass.simpleName) }
                dlog.notice("[Dock] DG sheet ${p.rid} un=${dg[p.rid]?.un} marks=${dg[p.rid]?.marks?.size} rules=${dg[p.rid]?.citations?.size} ms=${dg[p.rid]?.ms} error=${dg[p.rid]?.error}")
            }
            // 3. the checklist
            val need = eei[x.suite] != null
            val hasDg = x.parcels.any { lithium(it) }
            val facts = x.parcels.withIndex().joinToString("\n") { (i, p) ->
                val s = Station.prepState(p)
                buildList {
                    add("Parcel ${i + 1}: ${s.goods}, quantity ${s.qty}")
                    p.weightLb?.let { add("%.1f lb".format(it)) }
                    if (s.hs6.isNotEmpty()) add("HS ${s.hs6}")
                    values[p.rid]?.let { add("declared value USD ${it.toInt()}") }
                    if (p.condition.isNotEmpty() && p.condition != "ok") add("condition ${p.condition.replace('_', ' ')}")
                    if (lithium(p)) add("lithium batteries: ${p.lithium?.replace('_', ' ')}")
                    if (s.packing.isNotEmpty()) add("packing note: ${s.packing}")
                    if (s.verdict.isNotEmpty()) add("destination check: ${s.verdict}")
                }.joinToString("; ")
            }
            val t0 = System.currentTimeMillis()
            var items = try {
                val r = ask(Schema.obj(mapOf("items" to Schema.array(Schema.obj(mapOf(
                    "task" to Schema.string("What to do, as a short instruction, at most 12 words"),
                    "why" to Schema.string("Why, from the facts given, at most 16 words"),
                    "kind" to Schema.enumeration(listOf("packing", "label", "document", "filing", "check"), "The kind of task"))), "The checklist, in the order the work is done, 4 to 9 items"))),
                    "You write the pre-shipment checklist for a small US shipper: packing, marks and labels, documents, filings and checks, from the facts given only. Each item is one action a worker can tick off. Do not invent regulations, numbers or fees. A person confirms everything.",
                    "Shipment from the United States to $country, ${x.parcels.size} parcel${if (x.parcels.size == 1) "" else "s"}:\n$facts\nExport filing (EEI) in AES: ${if (need) "needed, a line is over USD 2,500" else "not needed for value"}.\nDocuments the app has drafted: commercial invoice, packing list, customs declaration${if (need) ", AES export filing" else ""}${if (hasDg) ", dangerous goods sheet" else ""}.\nWrite the checklist for this shipment.", "shipment checklist")
                r["items"]!!.jsonArray.take(10).map { it.jsonObject.let { o -> Check(o.s("task"), o.s("why"), o.s("kind")) } }.filter { it.task.isNotEmpty() }
            } catch (_: Throwable) { emptyList() }
            val fromModel = items.size
            fun has(vararg w: String) = items.any { i -> w.any { i.task.lowercase().contains(it) } }
            if (hasDg && !has("lithium", "battery")) items = items + Check("Apply the lithium battery mark and check the dangerous goods sheet", "a parcel holds lithium batteries", "label", by = "rule")
            if (need && !has("eei", "aes", "export filing", "electronic export")) items = items + Check("File the export filing (EEI) in AES and write the ITN on the invoice", "a line is worth more than USD 2,500", "filing", by = "rule")
            if (x.parcels.any { Station.prepState(it).verdict == "restricted" } && !has("restrict", "destination")) items = items + Check("Check the destination restriction before shipping", "a parcel is restricted at the destination", "check", by = "rule")
            val was = (checklist[x.suite] ?: emptyList()).associate { it.task to it.done }
            checklist[x.suite] = items.map { it.copy(done = was[it.task] ?: false) }
            save(x)
            dlog.notice("[Dock] checklist suite=${x.suite} items=${items.size} from_gemini=$fromModel added_by_rule=${items.size - fromModel} ms=${System.currentTimeMillis() - t0}: ${items.joinToString(" | ") { "[${it.kind}] ${it.task}" }}")
            if (items.isEmpty()) asked.remove(x.suite)
        } finally { busy[x.suite] = false }
    }

    fun tick(x: Rules.Shipment, i: Int) {
        val l = checklist[x.suite] ?: return
        checklist[x.suite] = l.mapIndexed { n, c -> if (n == i) c.copy(done = !c.done) else c }
        save(x)
    }
    /** Ticks are kept on the shipment's first receipt in Firestore, where the iPhone and the web app read them. */
    private fun save(x: Rules.Shipment) {
        val l = checklist[x.suite] ?: return
        if (l.isNotEmpty()) Cloud.update(x.parcels.first().rid, mapOf("checklist" to l.map { mapOf("task" to it.task, "why" to it.why, "kind" to it.kind, "done" to it.done, "by" to it.by) }))
    }

    /** The extra documents in the same shape as the standard three. */
    fun docs(x: Rules.Shipment, date: String): List<Rules.Doc> = buildList {
        val dest = Rules.country(x.country)
        for (p in x.parcels) dg[p.rid]?.takeIf { it.error.isEmpty() && it.un.isNotEmpty() }?.let { d ->
            add(Rules.Doc("S-${x.suite}-dg-${p.rid}", "Dangerous goods sheet · lithium batteries",
                listOf("Reference" to "S-${x.suite}", "Date" to date, "Receipt" to p.rid, "Country of destination" to dest, "UN number" to d.un, "How the batteries are shipped" to d.configuration),
                listOf("Goods", "Packing"), listOf(listOf(Station.prepState(p).goods, d.packing)),
                "MARKS, LIMITS AND RULES", (if (d.marks.isEmpty()) listOf("Marks: to confirm") else d.marks.map { "Mark: $it" }) + listOf("Limits: ${d.limits.ifEmpty { "to confirm" }}", "Rules relied on: ${d.citations.joinToString("; ").ifEmpty { "to confirm" }}", "Draft. A person confirms every item before shipping."),
                listOf("Checked by", "Emergency phone number on the mark")))
        }
        eei[x.suite]?.let { d ->
            add(Rules.Doc("S-${x.suite}-aes", "AES export filing (EEI) · prepared, not filed",
                listOf("Reference" to "S-${x.suite}", "Date" to date, "U.S. principal party in interest" to Rules.SHIPPER, "Country of ultimate destination" to dest,
                    "Why it is needed" to "A line is worth more than USD 2,500 (${d.citation.ifEmpty { "15 CFR Part 30, to confirm" }})", "Licence code" to d.license.ifEmpty { "to confirm" }, "Export information code" to d.code.ifEmpty { "to confirm" }, "ITN" to "issued by AES when the filing is accepted"),
                listOf("Line", "Description of goods", "Qty", "Schedule B / HTS", "Value USD", "Origin (D/F)"),
                over(x).map { (i, p) -> val s = Station.prepState(p); listOf("${i + 1}", s.goods, "${s.qty}", s.hs6.ifEmpty { "to confirm" }, "${(values[p.rid] ?: 0.0).toInt()}", d.origin.ifEmpty { "?" }) },
                "BEFORE FILING", listOf(d.note.ifEmpty { "Prepared by rule; the codes could not be suggested. Retry, or fill them in by hand." }, "Codes are suggestions. A person confirms each one before filing in AES."),
                listOf("EIN of the exporter", "Filed by and date")))
        }
    }
}
