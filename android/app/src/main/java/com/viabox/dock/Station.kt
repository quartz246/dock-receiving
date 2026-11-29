package com.viabox.dock

import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.google.firebase.Firebase
import com.google.firebase.FirebaseApp
import com.google.firebase.ai.InferenceMode
import com.google.firebase.ai.InferenceSource
import com.google.firebase.ai.OnDeviceConfig
import com.google.firebase.ai.OnDeviceModelStatus
import com.google.firebase.ai.ai
import com.google.firebase.ai.type.GenerativeBackend
import com.google.firebase.ai.type.Schema
import com.google.firebase.ai.type.content
import com.google.firebase.ai.type.generationConfig
import com.google.firebase.appcheck.FirebaseAppCheck
import com.google.firebase.appcheck.debug.DebugAppCheckProviderFactory
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.firestoreSettings
import com.google.firebase.firestore.persistentCacheSettings
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.latin.TextRecognizerOptions
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.time.Instant

// FireDock on Android, the industrial flow of ios/Dock/Station.swift. Two stations, two models, one Firebase app.
//
//  RECEIVING (on the device only)
//    1. label frame    -> read by the text reader that ships inside the app, then matched to the customer file
//    2. contents frame -> saved with the receipt. It is NOT analysed here.
//    3. location       -> Gemini Nano picks the zone from the label facts when the phone has it; code keeps the
//                         safety limits and takes the free cell from the live inventory
//    Nothing read at receiving goes to a model in the cloud: the label carries the customer's name and address.
//
//  SHIPMENT PREP (later; cloud)
//    Gemini through Firebase AI Logic looks at each saved contents photo and writes the description, quantity,
//    harmonized code and packing; the app lays out the invoice, packing list and customs declaration and prints them.

object dlog {
    var sink: ((String) -> Unit)? = null
    fun notice(s: String) { try { Log.i("Dock", s) } catch (_: Throwable) { println(s) }; sink?.invoke(s) }
    fun error(s: String) { try { Log.e("Dock", s) } catch (_: Throwable) { println(s) }; sink?.invoke(s) }
}

object App {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    lateinit var ctx: Context
}

class DockApp : Application() {
    override fun onCreate() {
        super.onCreate()
        App.ctx = this
        Rules.customers = try { JSON.decodeFromString(ListSerializer(Customer.serializer()), assets.open("demo-customers.json").bufferedReader().readText()) } catch (e: Exception) { emptyList() }
        Station.name = getSharedPreferences("dock", MODE_PRIVATE).getString("station.name", null) ?: "STATION 01"
        Cloud.configure(this)
        Net.watch(this)
        App.scope.launch { Cloud.checkNano() }
        dlog.notice("[Dock] launch customers=${Rules.customers.size} firebase=${Cloud.enabled} (Android ${android.os.Build.VERSION.RELEASE}, ${android.os.Build.MODEL})")
    }
}

object Net {
    var online by mutableStateOf(false); private set
    fun watch(ctx: Context) {
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return
        cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(n: Network, c: NetworkCapabilities) {
                val up = c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) && c.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                if (up != online) { online = up; dlog.notice("[Dock] network ${if (up) "ONLINE" else "OFFLINE"}") }
            }
            override fun onLost(n: Network) { if (online) { online = false; dlog.notice("[Dock] network OFFLINE") } }
        })
    }
}

object Cloud {
    @Volatile var enabled = false; private set
    const val MODEL = "gemini-3.5-flash-lite"
    var nano by mutableStateOf("checking"); private set
    val stock = mutableStateMapOf<String, Stock>()
    var live by mutableStateOf(false); private set

    fun configure(ctx: Context) {
        if (!BuildConfig.HAS_FIREBASE || FirebaseApp.initializeApp(ctx) == null) { dlog.notice("[Dock] cloud off: no google-services.json (on-premise only build)"); return }
        FirebaseAppCheck.getInstance().installAppCheckProviderFactory(DebugAppCheckProviderFactory.getInstance())
        // Offline persistence: a receipt written with no network is kept on the device and synced when the network is back.
        FirebaseFirestore.getInstance().firestoreSettings = firestoreSettings { setLocalCacheSettings(persistentCacheSettings { }) }
        enabled = true
        warehouse = prefs().getString("warehouse.code", null)?.takeIf { it.length == 26 }
        FirebaseAuth.getInstance().signInAnonymously()
            .addOnSuccessListener { dlog.notice("[Dock] anon auth ok"); listen() }
            .addOnFailureListener { dlog.error("[Dock] anon auth failed: ${it.message}"); listen() }
    }

    // Warehouse code (no login): a device with a code works in warehouses/<code>/…, one without in the shared demo
    // warehouse. Same scheme as ios/Dock/WarehouseLink.swift, so an iPhone and an Android device can share a warehouse.
    private const val ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    var warehouse by mutableStateOf<String?>(null); private set
    var warehouseNote by mutableStateOf<String?>(null); private set
    fun cleanCode(raw: String): String = raw.uppercase().substringAfter("FIREDOCK:").mapNotNull { when (it) { 'O' -> '0'; 'I', 'L' -> '1'; 'U' -> 'V'; else -> if (it in ALPHABET) it else null } }.joinToString("")
    fun grouped(c: String) = c.chunked(5).joinToString("-")
    private fun prefs() = App.ctx.getSharedPreferences("dock", Context.MODE_PRIVATE)
    fun col(name: String) = warehouse?.let { FirebaseFirestore.getInstance().collection("warehouses").document(it).collection(name) } ?: FirebaseFirestore.getInstance().collection(name)
    private fun use(c: String?) {
        warehouse = c
        prefs().edit().apply { if (c == null) remove("warehouse.code") else putString("warehouse.code", c) }.apply()
        registration?.remove(); stock.clear(); live = false; listen()
    }
    /** Join the warehouse this code names; checked on the server, so a mistyped code is refused. */
    suspend fun join(raw: String): Boolean {
        val c = cleanCode(raw)
        if (c.length != 26) { warehouseNote = "A warehouse code has 26 letters and digits. This one has ${c.length}."; return false }
        if (!enabled) { warehouseNote = "No Firebase project in this build."; return false }
        return try {
            val snap = FirebaseFirestore.getInstance().document("warehouses/$c/meta/info").get(com.google.firebase.firestore.Source.SERVER).await()
            if (!snap.exists()) { warehouseNote = "No warehouse has this code. It may have been replaced."; false }
            else { val before = warehouse?.take(4) ?: "demo"; use(c); warehouseNote = "This device is now in that warehouse."; dlog.notice("[Dock] warehouse joined before=$before after=${c.take(4)}…"); true }
        } catch (e: Exception) { warehouseNote = "Could not join: a connection is needed once."; dlog.error("[Dock] warehouse join failed: ${e.message}"); false }
    }
    suspend fun createWarehouse() {
        if (!enabled) { warehouseNote = "No Firebase project in this build."; return }
        val rnd = java.security.SecureRandom(); val c = (0 until 26).map { ALPHABET[rnd.nextInt(32)] }.joinToString("")
        try {
            FirebaseFirestore.getInstance().document("warehouses/$c/meta/info").set(mapOf("v" to 1, "created" to Instant.now().toString())).await()
            use(c); warehouseNote = "This device started a new warehouse. Show the code to add another device."; dlog.notice("[Dock] warehouse created id=${c.take(4)}… code_length=${c.length}")
        } catch (e: Exception) { warehouseNote = "Could not start a warehouse: a connection is needed once."; dlog.error("[Dock] warehouse create failed: ${e.message}") }
    }
    fun leaveWarehouse() { use(null); warehouseNote = "This device left the warehouse."; dlog.notice("[Dock] warehouse left, back on demo") }
    private var registration: com.google.firebase.firestore.ListenerRegistration? = null

    /** Live inventory: everything in the building (served from the device's cache when offline). */
    private fun listen() {
        registration = col("receipts").whereIn("status", listOf("stored", "hold", "damage", "dg"))
            .addSnapshotListener { snap, err ->
                if (err != null || snap == null) { dlog.error("[Dock] inventory listener: ${err?.message}"); return@addSnapshotListener }
                val now = HashMap<String, Stock>()
                for (d in snap.documents) {
                    val loc = d.get("location") as? Map<*, *>
                    now[d.id] = Stock(d.id, d.getString("suite") ?: "", loc?.get("zone") as? String ?: "", loc?.get("code") as? String ?: "", d.getString("condition") ?: "",
                        d.getString("customs_description")?.takeIf { it.isNotEmpty() }, d.getString("status"), d.getString("destination_verdict"),
                        (d.get("weight_lb") as? Number)?.toDouble(), d.getString("at"), d.getString("destination"), d.getBoolean("has_photo") == true, d.getString("prep"),
                        d.getString("lithium"), d.getString("hs6"), (d.get("quantity") as? Number)?.toInt() ?: 1)
                }
                stock.clear(); stock.putAll(now); live = true
                dlog.notice("[Dock] inventory ${now.size} parcels from_cache=${snap.metadata.isFromCache} pending_writes=${snap.metadata.hasPendingWrites()}")
            }
    }

    fun save(id: String, doc: Map<String, Any?>) {
        if (!enabled) return
        col("receipts").document(id).set(doc)
            .addOnSuccessListener { dlog.notice("[Dock] receipt $id saved on the server") }
            .addOnFailureListener { dlog.error("[Dock] receipt $id not saved: ${it.message}") }
    }
    fun update(id: String, f: Map<String, Any?>) { if (enabled) col("receipts").document(id).update(f).addOnFailureListener { dlog.error("[Dock] receipt $id update failed: ${it.message}") } }

    private fun nanoModel() = Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(modelName = MODEL, onDeviceConfig = OnDeviceConfig(InferenceMode.ONLY_ON_DEVICE))
    suspend fun checkNano() {
        if (!enabled) { nano = "unavailable"; return }
        val st = try { nanoModel().onDeviceExtension?.checkStatus() } catch (e: Throwable) { null }
        nano = if (st == OnDeviceModelStatus.AVAILABLE) "available" else if (st == OnDeviceModelStatus.DOWNLOADABLE || st == OnDeviceModelStatus.DOWNLOADING) "downloading" else "unavailable"
        dlog.notice("[Dock] on-device model (Gemini Nano via Firebase AI Logic) status=$nano")
    }
    /** Text in, text out, on the device only. null when the phone has no on-device model. */
    suspend fun onDevice(prompt: String): String? {
        if (nano != "available") return null
        return try { val r = nanoModel().generateContent(prompt); if (r.inferenceSource == InferenceSource.ON_DEVICE) r.text else null } catch (e: Throwable) { dlog.error("[Dock] on-device model failed: ${e.message}"); null }
    }

    /** Gemini looks at one contents photo. Typed answer (JSON schema). */
    suspend fun inspect(photo: Bitmap, country: String): JsonObject = withTimeout(40_000) {
        val model = Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(modelName = MODEL,
            generationConfig = generationConfig {
                responseMimeType = "application/json"
                responseSchema = Schema.obj(mapOf(
                    "contents" to Schema.string("What is in the parcel, plain words"),
                    "customs_description" to Schema.string("Customs description: what it is, what it is made of, what it is for. 'unknown' if it cannot be seen."),
                    "quantity" to Schema.integer("Number of items"),
                    "hs6" to Schema.string("Harmonized System code, 6 digits, no dots"),
                    "condition" to Schema.enumeration(listOf("ok", "minor_damage", "major_damage"), "Condition of the goods"),
                    "destination_verdict" to Schema.enumeration(listOf("allowed", "restricted", "prohibited", "unknown"), "May this be imported into the destination country"),
                    "lithium" to Schema.enumeration(listOf("none", "in_equipment", "with_equipment", "battery_only"), "Lithium batteries visible or certainly inside"),
                    "packing" to Schema.string("How to pack it for international shipping, one sentence")))
            },
            systemInstruction = content("system") { text("You prepare export paperwork at a freight forwarder. You look at a photo of an opened parcel's contents. Describe only what is visible. Never guess a brand or a value.") })
        val text = model.generateContent(content { image(photo); text("Destination country: $country. Describe the contents for the customs declaration.") }).text ?: throw IllegalStateException("empty answer")
        JSON.parseToJsonElement(text.substring(text.indexOf('{'), text.lastIndexOf('}') + 1)) as JsonObject
    }
}

/** The official 6-digit Harmonized System list (same file as the iPhone app): a code Gemini gives is checked against it. */
object Hs {
    private val list: Map<String, String> by lazy {
        try { JSON.decodeFromString(MapSerializer(String.serializer(), String.serializer()), App.ctx.assets.open("hs6.json").bufferedReader().readText()) } catch (e: Exception) { emptyMap() }
    }
    fun title(code: String): String? = list[code.filter { it.isDigit() }.take(6)]
}

object Station {
    enum class Phase { waiting, label, contents, placing, stored }
    data class Prep(val state: String = "waiting", val goods: String = "", val qty: Int = 1, val hs6: String = "", val hsNote: String = "", val packing: String = "", val verdict: String = "", val ms: Int = 0, val error: String = "")

    var name by mutableStateOf("STATION 01")
    var phase by mutableStateOf(Phase.waiting); private set
    var labelPhoto by mutableStateOf<Bitmap?>(null); private set
    var contentsPhoto by mutableStateOf<Bitmap?>(null); private set
    var label by mutableStateOf<LabelRead?>(null); private set
    var labelMs by mutableStateOf(0); private set
    var customer by mutableStateOf<Customer?>(null); private set
    var damaged by mutableStateOf(false); private set
    /** What the device read on the box itself: a lithium battery mark or UN number sends it to dangerous goods. */
    var battery by mutableStateOf(false); private set
    var un by mutableStateOf(""); private set
    var decision by mutableStateOf<Decision?>(null); private set
    var busy by mutableStateOf<String?>(null); private set
    var error by mutableStateOf<String?>(null); private set
    var saved by mutableStateOf<String?>(null); private set
    var savedCount by mutableStateOf(0); private set
    /** Model calls made at receiving that went to the cloud. Stays 0 by construction; shown on the screen. */
    const val cloudCallsAtReceiving = 0
    private var rid = ""
    private var started = 0L
    private var gen = 0

    val prep = mutableStateMapOf<String, Prep>()
    val docs = mutableStateMapOf<String, List<Rules.Doc>>()
    val printNote = mutableStateMapOf<String, String>()
    var prepping by mutableStateOf(false); private set
    var shipped by mutableStateOf<String?>(null)

    fun rename(v: String) { name = v.uppercase(); App.ctx.getSharedPreferences("dock", Context.MODE_PRIVATE).edit().putString("station.name", name.ifEmpty { "STATION 01" }).apply() }

    fun reset() { gen++; phase = Phase.waiting; labelPhoto = null; contentsPhoto = null; label = null; customer = null; damaged = false; battery = false; un = ""; decision = null; busy = null; error = null; rid = "" }

    /** The camera delivered a frame: the first is the label, the second the contents. */
    fun frame(img: Bitmap) {
        when (phase) {
            Phase.waiting, Phase.stored -> { reset(); started = System.currentTimeMillis(); labelPhoto = img; phase = Phase.label; readLabel(img) }
            Phase.label -> if (label != null) { contentsPhoto = img; phase = Phase.contents; look(img) } else { labelPhoto = img; readLabel(img) }
            else -> contentsPhoto = img
        }
    }

    private fun readLabel(img: Bitmap) {
        val g = gen
        busy = "Reading the label on this device…"; error = null
        App.scope.launch {
            val t0 = System.currentTimeMillis()
            try {
                // ML Kit's text reader, bundled in the app: runs on the device, works with no network.
                val text = TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS).process(InputImage.fromBitmap(img, 0)).await().text
                if (g != gen) return@launch
                var read = Rules.parseLabel(text)
                val c = Rules.match(read.suite, read.recipient)
                if (c != null && c.suite != read.suite) read = read.copy(suite = c.suite)
                customer = c; label = read; labelMs = (System.currentTimeMillis() - t0).toInt()
                dlog.notice("[Dock] station label source=on_device ms=$labelMs chars=${text.length} suite_found=${read.suite.isNotEmpty()} carrier=${read.carrier} customer_on_file=${c != null}")
                if (read.suite.isEmpty() && read.tracking.isEmpty()) error = "No suite or tracking number found on this frame. Take the label again, closer."
            } catch (e: Throwable) {
                if (g == gen) error = "Label not read: ${e.message}"
                dlog.error("[Dock] station label failed: ${e.javaClass.simpleName} ${e.message}")
            } finally { if (g == gen) busy = null }
        }
    }

    /** The device looks at the parcel itself: the text printed on the box is read on the device (ML Kit), and a lithium
     *  battery mark (UN3480, UN3481, UN3090, UN3091, or the words) sends the parcel to dangerous goods. The photo never
     *  leaves the phone at receiving. Visible damage stays the worker's call on a phone with no on-device image model. */
    private fun look(img: Bitmap) {
        val g = gen
        busy = "Looking at the parcel on this device…"
        App.scope.launch {
            val t0 = System.currentTimeMillis()
            val printed = try { TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS).process(InputImage.fromBitmap(img, 0)).await().text.uppercase() } catch (e: Throwable) { "" }
            if (g != gen) return@launch
            val squeezed = printed.replace(" ", "")
            un = listOf("UN3480", "UN3481", "UN3090", "UN3091").firstOrNull { squeezed.contains(it) } ?: ""
            battery = un.isNotEmpty() || printed.contains("LITHIUM")
            dlog.notice("[Dock] station look source=text read on device class=${if (battery) "lithium_battery" else "ordinary"} un=${un.ifEmpty { "-" }} chars=${printed.length} ms=${System.currentTimeMillis() - t0}")
            place()
        }
    }

    /** The on-device model picks the zone from the label facts; code keeps the limits and finds the free cell. */
    fun place() {
        val l = label ?: return
        val g = gen
        phase = Phase.placing; busy = "Choosing the location on this device…"
        if (rid.isEmpty()) rid = Rules.receiptId()
        val lb = Rules.pounds(l.weight); val known = customer != null
        App.scope.launch {
            val t0 = System.currentTimeMillis()
            var zone: Zone? = null; var reason = ""
            val facts = "Customer on file: ${if (known) "yes" else "no"}\nCarrier: ${l.carrier.ifEmpty { "unknown" }}\nWeight: ${lb?.let { "${Math.round(it)} lb" } ?: "not on the label"}\nLabel says fragile: ${if (l.fragile) "yes" else "no"}\nMarked damaged by the worker: ${if (damaged) "yes" else "no"}"
            Cloud.onDevice("You assign a storage zone to a parcel at the receiving station of a forwarding warehouse, from its label facts only.\nshelf: a normal parcel for a customer on file.\nfloor: a parcel of 50 lb or more.\ncage: the worker marked it damaged.\nhold: the customer is not on file.\nAnswer with one line: the zone word, a colon, then a reason under 10 words.\n\n$facts")?.let { a ->
                zone = Zone.entries.firstOrNull { a.trim().lowercase().startsWith(it.name) }; reason = a.substringAfter(":", "").trim().take(80)
            }
            if (g != gen) return@launch
            val ok = Rules.allowed(known, damaged, lb)
            if (zone != null && zone !in ok) { dlog.error("[Dock] station placement outside the limits: zone=${zone!!.name}"); zone = null }
            // limits the model cannot move: a lithium battery mark means dangerous goods (damage, to the cage, comes first)
            val dgHere = battery && !damaged
            val z = if (dgHere) Zone.dg else zone ?: Rules.limitZone(known, damaged, lb)
            if (dgHere) zone = null
            val d = Rules.assign(z, listOf(if (dgHere) "lithium battery mark${if (un.isNotEmpty()) " $un" else ""} read on the box" else if (zone == null) Rules.limitReason(z) else reason.ifEmpty { Rules.limitReason(z) }), l.suite, Cloud.stock.values)
            decision = d.copy(by = if (zone == null) null else "on_device", ms = (System.currentTimeMillis() - t0).toInt())
            busy = null
            dlog.notice("[Dock] station placement source=${if (zone == null) "limits" else "on-device"} zone=${d.zone.name} cell=${d.code} ms=${System.currentTimeMillis() - t0}")
        }
    }

    fun toggleDamaged() { damaged = !damaged; if (phase == Phase.placing || phase == Phase.contents) { decision = null; place() } }

    /** Put away: the receipt and the contents photo are saved. The contents wait for shipment prep. */
    fun store() {
        val l = label ?: return; val loc = decision ?: return
        val at = Instant.now().toString()
        val lb = Rules.pounds(l.weight)?.let { Math.round(it * 10) / 10.0 }
        val country = customer?.country ?: "unknown"
        val doc = hashMapOf<String, Any?>("rid" to rid, "suite" to l.suite, "carrier" to l.carrier, "tracking" to l.tracking, "weight_lb" to lb,
            "label_source" to "on_device", "package_source" to "", "condition" to if (damaged) "major_damage" else "not_inspected", "contents" to "", "customs_description" to "",
            "prep" to "pending", "destination" to country, "destination_verdict" to "", "location" to mapOf("zone" to loc.zone.name, "code" to loc.code),
            "status" to loc.zone.status, "platform" to "android", "placed_by" to (loc.by ?: "limits"), "station" to name, "at" to at, "day" to at.take(10), "has_photo" to (contentsPhoto != null))
        if (battery) { doc["seen"] = mapOf("class" to "lithium_battery", "battery" to "lithium", "un" to un, "source" to "text read on device"); doc["lithium"] = "seen_on_box" }
        Cloud.save(rid, doc)
        contentsPhoto?.let { Contents.save(rid, it) }
        Cloud.stock[rid] = Stock(rid, l.suite, loc.zone.name, loc.code, if (damaged) "major_damage" else "", null, loc.zone.status, null, lb, at, country, contentsPhoto != null, "pending")
        val secs = (System.currentTimeMillis() - started) / 1000.0
        saved = "$rid → ${loc.code}"; savedCount++; phase = Phase.stored
        dlog.notice("[Dock] station stored $rid -> ${loc.code} in ${"%.1f".format(secs)} s online=${Net.online} cloud_calls_at_receiving=$cloudCallsAtReceiving")
    }

    // MARK: Shipment prep (cloud)

    fun prepState(p: Stock): Prep = prep[p.rid] ?: if (!p.goods.isNullOrEmpty() && p.goods.lowercase() != "unknown")
        Prep("ready", p.goods, p.qty, p.hs6?.filter { it.isDigit() }?.takeIf { it.length == 6 }?.let { it.take(4) + "." + it.drop(4) } ?: "", verdict = p.verdict ?: "") else Prep()

    fun lines(x: Rules.Shipment) = x.parcels.filter { prepState(it).state == "ready" }.map { p -> val s = prepState(p); Rules.Line(p.rid, p.code, s.goods, s.qty, s.hs6, p.weightLb, s.packing, s.hsNote) }

    /** Gemini looks at every saved contents photo of this shipment and prepares the paperwork. */
    suspend fun prepare(x: Rules.Shipment) {
        if (prepping) return
        prepping = true
        try {
            val country = Rules.country(x.country)
            dlog.notice("[Dock] prep start suite=${x.suite} parcels=${x.parcels.size} country=$country")
            for (p in x.parcels) {
                if (prepState(p).state == "ready") continue
                if (!Cloud.enabled || !Net.online) { prep[p.rid] = Prep("failed", error = "Shipment prep needs the connection: it is the cloud half."); continue }
                val photo = Contents.load(p.rid)
                if (photo == null) { prep[p.rid] = Prep("failed", error = "no contents photo on this device"); continue }
                prep[p.rid] = Prep("working")
                val t0 = System.currentTimeMillis()
                try {
                    val r = Cloud.inspect(photo, country)
                    fun s(k: String) = r[k]?.jsonPrimitive?.contentOrNull?.trim() ?: ""
                    val goods = s("customs_description").takeIf { it.isNotEmpty() && it.lowercase() != "unknown" } ?: s("contents")
                    if (goods.isEmpty() || goods.lowercase() == "unknown") throw IllegalStateException("Gemini could not tell what is in the photo: open the parcel and take the contents again")
                    val code = s("hs6").filter { it.isDigit() }.take(6)
                    val official = Hs.title(code)
                    // The code is Gemini's; the app checks that it exists in the official list and prints that heading.
                    val hs = if (official != null) code.take(4) + "." + code.drop(4) else ""
                    val note = if (official != null) "Gemini's pick, found in the Harmonized System list: \"$official\"." else "Gemini's code \"${s("hs6")}\" is not in the Harmonized System list: to confirm by hand."
                    val st = Prep("ready", goods, r["quantity"]?.jsonPrimitive?.intOrNull?.coerceAtLeast(1) ?: 1, hs, note, s("packing"), s("destination_verdict"), (System.currentTimeMillis() - t0).toInt())
                    prep[p.rid] = st
                    Cloud.update(p.rid, mapOf("prep" to "ready", "package_source" to "in_cloud", "condition" to s("condition"), "contents" to s("contents"), "customs_description" to goods,
                        "quantity" to st.qty, "hs6" to code, "destination_verdict" to st.verdict, "pack_summary" to st.packing, "lithium" to s("lithium").ifEmpty { "none" }.let { if (it == "none" && p.lithium == "seen_on_box") "seen_on_box" else it }))
                    dlog.notice("[Dock] prep ${p.rid} goods=$goods qty=${st.qty} hs6=$hs in_official_list=${official != null} verdict=${st.verdict} ms=${st.ms}")
                } catch (e: Throwable) {
                    prep[p.rid] = Prep("failed", error = e.message ?: e.javaClass.simpleName)
                    dlog.error("[Dock] prep ${p.rid} failed: ${e.javaClass.simpleName} ${e.message}")
                }
            }
            val l = lines(x)
            if (l.isNotEmpty()) { docs[x.suite] = Rules.docs(x, l, java.time.LocalDate.now().toString()); dlog.notice("[Dock] prep documents suite=${x.suite} n=${docs[x.suite]?.size}") }
        } finally { prepping = false }
    }

    /** Print station: the documents are queued in Firestore on the parcels' receipts, without the consignee's name. */
    fun queuePrint(x: Rules.Shipment) {
        val l = lines(x); if (l.isEmpty()) return
        val queued = Rules.docs(x, l, java.time.LocalDate.now().toString(), named = false)
        val at = Instant.now().toString()
        x.parcels.forEachIndexed { i, p ->
            val f = hashMapOf<String, Any?>("print_status" to "queued", "print_queued_at" to at, "print_docs" to queued.map { it.title })
            if (i == 0) f["shipment_docs"] = queued.map { mapOf("title" to it.title, "text" to Rules.text(it)) }
            Cloud.update(p.rid, f)
        }
        val line = Rules.text(queued[0]).lines().firstOrNull { it.startsWith("Consignee") } ?: "-"
        dlog.notice("[Dock] print queued consignee line as written to Firestore: $line (customer name present: ${Rules.text(queued[0]).contains(x.name)})")
        printNote[x.suite] = if (Cloud.enabled) "Queued in Firestore for the print station · ${queued.size} documents" else "Not queued: no Firebase project in this build"
    }

    fun ship(x: Rules.Shipment) {
        val at = Instant.now().toString()
        for (p in x.parcels) { Cloud.update(p.rid, mapOf("status" to "shipped", "shipped_at" to at, "shipment" to "S-${x.suite}")); Cloud.stock.remove(p.rid) }
        shipped = "${x.suite} → ${Rules.country(x.country)} · ${x.parcels.size} parcel${if (x.parcels.size == 1) "" else "s"}"
        dlog.notice("[Dock] shipment ${x.suite} shipped, ${x.parcels.size} parcels")
    }
}

/** The contents frames wait on this device for shipment prep (the photo is what Gemini looks at later). */
object Contents {
    private fun file(rid: String) = File(File(App.ctx.filesDir, "contents").apply { mkdirs() }, "$rid.jpg")
    fun save(rid: String, b: Bitmap) { try { file(rid).outputStream().use { b.compress(Bitmap.CompressFormat.JPEG, 85, it) } } catch (e: Exception) { dlog.error("[Dock] contents photo not saved: ${e.message}") } }
    fun load(rid: String): Bitmap? = file(rid).takeIf { it.exists() }?.let { BitmapFactory.decodeFile(it.path) }
    fun has(rid: String) = file(rid).exists()
}
