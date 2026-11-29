package com.viabox.dock

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Bundle
import android.print.PrintAttributes
import android.print.PrintManager
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Inventory2
import androidx.compose.material.icons.filled.LocalShipping
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File

val Bg = Color(0xFF0B0D10); val CardBg = Color(0xFF171A1F); val Amber = Color(0xFFFFB648); val Green = Color(0xFF30D158)
val Gray = Color(0xFF8E8E93); val Blue = Color(0xFF5AA9FF); val Red = Color(0xFFFF5D5D)

object UI { var tab by mutableStateOf(0) }

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        Demo.run(intent)
        setContent { MaterialTheme(colorScheme = darkColorScheme(primary = Amber, background = Bg, surface = Bg)) { Root() } }
    }
    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); Demo.run(intent) }
}

/** Launch extras for hands-free runs, as on the iPhone: adb shell am start -n com.viabox.dock/.MainActivity --es DOCK_DEMO_SHIFT_AUTO 1 */
object Demo {
    fun asset(name: String): Bitmap? = try { App.ctx.assets.open(name).use { BitmapFactory.decodeStream(it) } } catch (e: Exception) { dlog.error("[Dock] demo photo $name missing"); null }
    fun run(i: Intent?) {
        val ex = i?.extras ?: return
        fun s(k: String) = ex.get(k)?.toString()?.takeIf { it.isNotEmpty() }
        if (ex.keySet().none { it.startsWith("DOCK_DEMO_") }) return
        App.scope.launch {
            mapOf("receive" to 0, "ship" to 1, "stock" to 2, "settings" to 3)[s("DOCK_DEMO_TAB")]?.let { UI.tab = it }
            if (s("DOCK_DEMO_FIREBASE_CHECK") == "1") { UI.tab = 3; delay(3000); FirebaseCheck.run() }
            s("DOCK_DEMO_STATION_NAME")?.let { Station.rename(it); dlog.notice("[Dock] settings demo: station name set to $it") }
            s("DOCK_DEMO_WAREHOUSE_JOIN")?.let { val ok = Cloud.join(it); dlog.notice("[Dock] settings demo: warehouse join ok=$ok") }
            if (s("DOCK_DEMO_SHIFT_AUTO") == "1") {
                // label frame, contents frame, put away: the same calls the buttons make, with the photos bundled in the app
                delay(2000)
                val plan = (s("DOCK_DEMO_PLAN") ?: "L03.jpg+pkg1.jpg|L05.jpg+pkg2.jpg").split("|")
                for (step in plan) {
                    val (label, contents) = step.split("+").let { it[0] to it.getOrNull(1) }
                    asset(label)?.let { Station.frame(it) } ?: continue
                    for (k in 0 until 100) { if (Station.label != null || Station.error != null) break; delay(100) }
                    delay(2500)
                    if (Station.label == null) { dlog.error("[Dock] demo: label $label not read"); Station.reset(); continue }
                    (contents?.let { asset(it) } ?: asset("pkg1.jpg"))?.let { Station.frame(it) }
                    for (k in 0 until 100) { if (Station.decision != null) break; delay(100) }
                    delay(2500); Station.store(); delay(3000)
                }
                dlog.notice("[Dock] demo shift done stored=${Station.savedCount}")
                if (s("DOCK_DEMO_OUTBOUND") == "1") {
                    UI.tab = 1; delay(1500)
                    Rules.shipments(Cloud.stock.values).firstOrNull()?.let { x -> Station.prepare(x); delay(3000); Station.queuePrint(x) }
                }
            }
        }
    }
}

@Composable
fun Root() {
    Column(Modifier.fillMaxSize().background(Bg).safeDrawingPadding()) {
        Row(Modifier.fillMaxWidth().background(if (Net.online) Color(0xFF1B2A1E) else Color(0xFF3A2E12)).padding(horizontal = 16.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("FIREDOCK", color = Amber, fontWeight = FontWeight.Black, fontSize = 15.sp, modifier = Modifier.weight(1f))
            Text(if (Net.online) "ONLINE" else "OFFLINE · receiving works, receipts sync later", color = if (Net.online) Green else Amber, fontSize = 12.sp, fontWeight = FontWeight.Bold)
        }
        Box(Modifier.weight(1f)) { when (UI.tab) { 0 -> ReceivingScreen(); 1 -> PrepScreen(); 2 -> StockScreen(); else -> SettingsScreen() } }
        NavigationBar(containerColor = Color(0xFF111317)) {
            listOf("Receiving" to Icons.Filled.PhotoCamera, "Ship prep" to Icons.Filled.LocalShipping, "Stock" to Icons.Filled.Inventory2, "Settings" to Icons.Filled.Settings).forEachIndexed { i, (label, icon) ->
                NavigationBarItem(selected = UI.tab == i, onClick = { UI.tab = i }, icon = { Icon(icon, label) }, label = { Text(label) },
                    colors = NavigationBarItemDefaults.colors(selectedIconColor = Color.Black, indicatorColor = Amber))
            }
        }
    }
}

@Composable
fun Card(title: String? = null, tint: Color = Gray, content: @Composable () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(bottom = 10.dp).background(CardBg, RoundedCornerShape(12.dp)).padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        title?.let { Text(it.uppercase(), color = tint, fontSize = 11.sp, fontWeight = FontWeight.Black) }
        content()
    }
}
@Composable fun Fact(k: String, v: String, c: Color = Color.White) = Row(Modifier.fillMaxWidth()) {
    Text(k, color = Gray, fontSize = 14.sp, modifier = Modifier.weight(1f)); Text(v, color = c, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
}

/** Takes one camera frame at full size (the label needs the pixels). */
@Composable
fun rememberCamera(onFrame: (Bitmap) -> Unit): () -> Unit {
    val ctx = LocalContext.current
    var uri by remember { mutableStateOf<Uri?>(null) }
    var file by remember { mutableStateOf<File?>(null) }
    val take = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
        if (ok) file?.let { f -> App.scope.launch {
            val o = BitmapFactory.Options().apply { inSampleSize = 2 }
            BitmapFactory.decodeFile(f.path, o)?.let { onFrame(it) }; f.delete()
        } }
    }
    return {
        val f = File(File(ctx.filesDir, "frames").apply { mkdirs() }, "frame.jpg"); file = f
        uri = FileProvider.getUriForFile(ctx, "com.viabox.dock.frames", f); take.launch(uri!!)
    }
}

@Composable
fun ReceivingScreen() {
    val st = Station
    val camera = rememberCamera { st.frame(it) }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(14.dp)) {
        Text("${st.name} · RECEIVING", color = Amber, fontSize = 13.sp, fontWeight = FontWeight.Black)
        Text("On this device only", color = Color.White, fontSize = 24.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 10.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.padding(bottom = 10.dp)) {
            for ((b, t) in listOf(st.labelPhoto to "1 · LABEL", st.contentsPhoto to "2 · CONTENTS")) {
                Box(Modifier.weight(1f).height(150.dp).background(CardBg, RoundedCornerShape(12.dp)), contentAlignment = Alignment.Center) {
                    if (b != null) Image(b.asImageBitmap(), t, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) else Text(t, color = Gray, fontWeight = FontWeight.Bold)
                }
            }
        }
        st.busy?.let { Text(it, color = Amber, fontSize = 14.sp, modifier = Modifier.padding(bottom = 8.dp)) }
        st.error?.let { Text(it, color = Red, fontSize = 14.sp, modifier = Modifier.padding(bottom = 8.dp)) }
        st.label?.let { l ->
            Card("Label · read on this device in ${st.labelMs} ms", Green) {
                Fact("Customer", st.customer?.let { c -> c.name.split(" ").let { p -> p.first() + (p.getOrNull(1)?.let { " ${it.first()}." } ?: "") } + " · " + c.suite } ?: (l.suite.ifEmpty { "no suite found" } + " · not on file"), if (st.customer != null) Color.White else Red)
                Fact("Carrier", l.carrier.ifEmpty { "not found" }); Fact("Tracking", l.tracking.takeLast(8).let { if (it.isEmpty()) "not found" else "…$it" }); Fact("Weight", l.weight.ifEmpty { "not on the label" })
            }
        }
        st.decision?.let { d ->
            Card("Location · " + if (d.by == null) "safety limits in code" else "Gemini Nano on this phone, inside the limits", Blue) {
                Text(d.code, color = Color.White, fontSize = 40.sp, fontWeight = FontWeight.Black, fontFamily = FontFamily.Monospace)
                Text("${d.zone.title} · ${d.why.joinToString(", ")}", color = Gray, fontSize = 14.sp)
            }
        }
        if (st.phase == Station.Phase.stored) Card("Stored", Green) {
            Text(st.saved ?: "", color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Text(if (Net.online) "Receipt saved to Firestore. The contents photo waits for shipment prep." else "No connection: the receipt is kept on this device and syncs by itself when the connection is back.", color = Gray, fontSize = 13.sp)
        }
        val next = when (st.phase) { Station.Phase.waiting, Station.Phase.stored -> "Take the label"; Station.Phase.label -> if (st.label != null) "Take the contents" else "Take the label again"; else -> "Retake the contents" }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Button(onClick = camera, enabled = st.busy == null) { Text(next, color = Color.Black, fontWeight = FontWeight.Bold) }
            if (st.decision != null && st.phase == Station.Phase.placing) Button(onClick = { st.store() }, colors = ButtonDefaults.buttonColors(containerColor = Green)) { Text("Put away", color = Color.Black, fontWeight = FontWeight.Bold) }
        }
        if (st.phase == Station.Phase.placing || st.phase == Station.Phase.contents) OutlinedButton(onClick = { st.toggleDamaged() }) { Text(if (st.damaged) "Marked damaged · undo" else "Mark damaged", color = if (st.damaged) Red else Color.White) }
        Text("Sent to the cloud at receiving: ${Station.cloudCallsAtReceiving}. The label has a name and an address, so no cloud model sees it; the text reader is inside the app. Stored this session: ${st.savedCount}.",
            color = Gray, fontSize = 12.sp, modifier = Modifier.padding(top = 12.dp))
    }
}

fun printDocs(ctx: Context, title: String, html: String) {
    val activity = ctx as? Activity ?: return
    val web = WebView(activity)
    web.webViewClient = object : WebViewClient() {
        override fun onPageFinished(view: WebView, url: String?) {
            // Android's own print service: any printer on the warehouse network, or Save as PDF. No internet needed.
            (activity.getSystemService(Context.PRINT_SERVICE) as PrintManager).print(title, view.createPrintDocumentAdapter(title), PrintAttributes.Builder().build())
            dlog.notice("[Dock] print dialog opened title=$title")
        }
    }
    web.loadDataWithBaseURL(null, html, "text/html", "utf-8", null)
}

@Composable
fun DocView(d: Rules.Doc) {
    Column(Modifier.fillMaxWidth().background(Color.White, RoundedCornerShape(6.dp)).padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(d.title, color = Color.Black, fontSize = 18.sp, fontWeight = FontWeight.Bold)
        for ((k, v) in d.boxes) { Text(k.uppercase(), color = Color.DarkGray, fontSize = 9.sp, fontWeight = FontWeight.Bold); Text(v, color = Color.Black, fontSize = 12.sp) }
        Text(d.columns.joinToString("  |  "), color = Color.Black, fontSize = 10.sp, fontWeight = FontWeight.Bold, modifier = Modifier.fillMaxWidth().background(Color(0xFFEEEEEE)).padding(4.dp))
        for (r in d.rows) Text(r.filter { it.isNotEmpty() }.joinToString("  |  "), color = Color.Black, fontSize = 11.sp)
        if (d.remarks.isNotEmpty()) { Text(d.remarksTitle, color = Color.DarkGray, fontSize = 9.sp, fontWeight = FontWeight.Bold); d.remarks.forEach { Text(it, color = Color.Black, fontSize = 11.sp) } }
    }
}

@Composable
fun PrepScreen() {
    val ctx = LocalContext.current
    val ships = Rules.shipments(Cloud.stock.values)
    var viewing by remember { mutableStateOf<Rules.Doc?>(null) }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(14.dp)) {
        Text("SHIPMENT PREP · CLOUD", color = Amber, fontSize = 13.sp, fontWeight = FontWeight.Black)
        Text("Gemini writes the paperwork", color = Color.White, fontSize = 24.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 10.dp))
        Station.shipped?.let { Card("Shipped", Green) { Text(it, color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.Bold) } }
        val x = ships.firstOrNull()
        if (x == null) { Text(if (Cloud.enabled) "No shipment is ready. Receive a parcel for a customer on file first." else "This build has no Firebase project: receiving works, shipment prep is the cloud half.", color = Gray); return@Column }
        Card("Next shipment · ${ships.size} waiting") {
            Text("Suite ${x.suite} → ${Rules.country(x.country)}", color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Text("${x.parcels.size} parcel${if (x.parcels.size == 1) "" else "s"} · ${"%.1f".format(x.lb)} lb", color = Gray, fontSize = 14.sp)
        }
        for (p in x.parcels) {
            val s = Station.prepState(p)
            Card("${p.rid} · pick from ${p.code}", when (s.state) { "ready" -> Green; "failed" -> Red; "working" -> Amber; else -> Gray }) {
                when (s.state) {
                    "ready" -> { Text(s.goods + if (s.qty > 1) " × ${s.qty}" else "", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                        if (s.hs6.isNotEmpty()) Fact("HS code", s.hs6); if (s.packing.isNotEmpty()) Text(s.packing, color = Gray, fontSize = 13.sp)
                        if (s.ms > 0) Text("Gemini · Firebase AI Logic · ${s.ms} ms", color = Blue, fontSize = 11.sp, fontWeight = FontWeight.Bold) }
                    "working" -> Text("Gemini is looking at the contents photo…", color = Amber)
                    "failed" -> Text(s.error, color = Red, fontSize = 14.sp)
                    else -> Text(if (Contents.has(p.rid)) "Contents photo on file, not analysed yet" else "Contents photo is on the device that received it", color = Gray, fontSize = 14.sp)
                }
            }
        }
        Button(onClick = { App.scope.launch { Station.prepare(x) } }, enabled = !Station.prepping) { Text(if (Station.prepping) "Preparing…" else "Prepare the shipment", color = Color.Black, fontWeight = FontWeight.Bold) }
        // Checklist, dangerous goods sheet and export filing: built by themselves once every parcel is prepared,
        // and again when a declared value changes (same as the iPhone and the web app).
        val allReady = x.parcels.all { Station.prepState(it).state == "ready" }
        val valueKey = x.parcels.joinToString(",") { "${it.rid}=${(Paperwork.values[it.rid] ?: 0.0).toInt()}" }
        LaunchedEffect(x.suite, allReady, valueKey) { if (allReady) { kotlinx.coroutines.delay(900); Paperwork.run(x) } }      // waits for the typing to stop
        if (allReady) {
            Card("Declared value · a line over USD 2,500 needs an export filing (rule in the app)") {
                x.parcels.forEachIndexed { i, p ->
                    var t by remember(p.rid) { mutableStateOf(Paperwork.values[p.rid]?.toInt()?.toString() ?: "") }
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(vertical = 2.dp)) {
                        Text("Line ${i + 1} · ${Station.prepState(p).goods}", color = Color.White, fontSize = 14.sp, modifier = Modifier.weight(1f))
                        androidx.compose.material3.OutlinedTextField(t, { v -> t = v.filter { it.isDigit() }.take(7); val n = t.toDoubleOrNull(); if (n != null && n > 0) Paperwork.values[p.rid] = n else Paperwork.values.remove(p.rid) },
                            label = { Text("USD") }, singleLine = true, modifier = Modifier.padding(start = 8.dp).then(Modifier.fillMaxWidth(0.34f)),
                            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = androidx.compose.ui.text.input.KeyboardType.Number))
                    }
                    if ((Paperwork.values[p.rid] ?: 0.0) > Paperwork.EEI_THRESHOLD) Text("over $2,500 · export filing", color = Red, fontSize = 12.sp, fontWeight = FontWeight.Bold)
                }
                val e = Paperwork.eei[x.suite]
                when {
                    Paperwork.over(x).isEmpty() -> Text("No line is over USD 2,500: no export filing is needed for value.", color = Gray, fontSize = 13.sp)
                    e?.prepared == true -> { Text("Export filing needed for line ${e.lines.joinToString(", ")} · prepared, ready to file", color = Green, fontSize = 14.sp, fontWeight = FontWeight.Bold)
                        Text("Licence ${e.license}, code ${e.code}, origin ${e.origin}. ${e.note}", color = Color.White, fontSize = 13.sp)
                        Text("${Paperwork.BY} · ${e.ms} ms", color = Blue, fontSize = 11.sp, fontWeight = FontWeight.Bold) }
                    Paperwork.busy[x.suite] == true -> Text("Export filing needed · Gemini is preparing it…", color = Amber, fontSize = 14.sp)
                    else -> Text("Export filing needed · could not prepare yet", color = Red, fontSize = 14.sp)
                }
            }
            for (p in x.parcels) Paperwork.dg[p.rid]?.let { d ->
                Card("Dangerous goods sheet · ${p.rid}", if (d.error.isEmpty()) Amber else Red) {
                    if (d.error.isNotEmpty()) Text(d.error, color = Red, fontSize = 13.sp) else {
                        Fact("UN number", d.un); Fact("Shipped as", d.configuration)
                        Text(d.packing, color = Color.White, fontSize = 13.sp)
                        for (m in d.marks) Text("Mark: $m", color = Color.White, fontSize = 13.sp)
                        if (d.limits.isNotEmpty()) Text("Limits: ${d.limits}", color = Gray, fontSize = 13.sp)
                        if (d.citations.isNotEmpty()) Text(d.citations.joinToString(" · "), color = Gray, fontSize = 12.sp)
                        Text("${Paperwork.BY} · ${d.ms} ms · draft, a person confirms", color = Blue, fontSize = 11.sp, fontWeight = FontWeight.Bold)
                    }
                }
            }
            Card("Shipment checklist · built by Firebase AI" + if (Paperwork.busy[x.suite] == true) " · working…" else "", Amber) {
                val list = Paperwork.checklist[x.suite] ?: emptyList()
                if (list.isEmpty()) Text(if (Paperwork.busy[x.suite] == true) "Gemini is writing the checklist…" else "No checklist yet.", color = Gray, fontSize = 14.sp)
                list.forEachIndexed { i, c ->
                    Row(verticalAlignment = Alignment.Top, modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp)) {
                        androidx.compose.material3.Checkbox(c.done, { Paperwork.tick(x, i) })
                        Column(Modifier.weight(1f).padding(top = 10.dp)) {
                            Text(c.task, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                            Text("${c.why} · ${c.kind} · ${c.by}", color = Gray, fontSize = 12.sp)
                        }
                    }
                }
            }
        }
        (Station.docs[x.suite] ?: if (allReady) Rules.docs(x, Station.lines(x), java.time.LocalDate.now().toString()) else null)?.let { base ->
            val docs = base + Paperwork.docs(x, java.time.LocalDate.now().toString())
            Card("Documents · filled in from what Gemini found", Green) {
                for (d in docs) Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(d.title, color = Color.White, fontSize = 15.sp, modifier = Modifier.weight(1f))
                    OutlinedButton(onClick = { viewing = if (viewing?.id == d.id) null else d }) { Text(if (viewing?.id == d.id) "Hide" else "View") }
                    OutlinedButton(onClick = { printDocs(ctx, d.title, Rules.html(listOf(d))) }, modifier = Modifier.padding(start = 6.dp)) { Text("Print") }
                }
                viewing?.let { DocView(it) }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = { printDocs(ctx, "Shipment ${x.suite}", Rules.html(docs)) }) { Text("Print all", color = Color.Black, fontWeight = FontWeight.Bold) }
                    OutlinedButton(onClick = { Station.queuePrint(x) }) { Text("Print station") }
                }
                Station.printNote[x.suite]?.let { Text(it, color = Gray, fontSize = 12.sp) }
                Text("Print uses Android's print service: a printer on the warehouse network, no internet. Print station queues the documents in Firestore without the consignee's name.", color = Gray, fontSize = 12.sp)
            }
            Button(onClick = { Station.ship(x) }, colors = ButtonDefaults.buttonColors(containerColor = Green)) { Text("Picked and shipped", color = Color.Black, fontWeight = FontWeight.Bold) }
        }
    }
}

@Composable
fun StockScreen() {
    val all = Cloud.stock.values.sortedBy { it.code }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(14.dp)) {
        Text("STOCK · LIVE FROM FIRESTORE", color = Amber, fontSize = 13.sp, fontWeight = FontWeight.Black)
        Text("${all.size} parcels in the building", color = Color.White, fontSize = 24.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 10.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(bottom = 10.dp)) {
            for (z in Zone.entries) Column(Modifier.weight(1f).background(CardBg, RoundedCornerShape(10.dp)).padding(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text("${all.count { it.zone == z.name }}", color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Black); Text(z.name, color = Gray, fontSize = 11.sp)
            }
        }
        if (!Cloud.live) Text(if (Cloud.enabled) "Waiting for the inventory…" else "No Firebase project in this build: stock is this session only.", color = Gray, fontSize = 13.sp)
        for (s in all.take(80)) Row(Modifier.fillMaxWidth().padding(vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(s.code, color = Color.White, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold, fontSize = 15.sp, modifier = Modifier.weight(0.28f))
            Column(Modifier.weight(0.72f)) { Text("${s.suite} · ${s.rid}", color = Color.White, fontSize = 13.sp); Text(s.goods ?: if (s.prep == "pending") "contents not analysed yet" else s.status ?: "", color = Gray, fontSize = 12.sp) }
        }
    }
}

@Composable
fun SettingsScreen() {
    val ctx = LocalContext.current
    var code by remember { mutableStateOf("") }
    var show by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(14.dp)) {
        Text("Settings", color = Color.White, fontSize = 26.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 10.dp))
        Card("Warehouse · no login") {
            val w = Cloud.warehouse
            if (w != null) {
                Fact("This device", "in a warehouse with a code")
                OutlinedButton(onClick = { show = !show }) { Text(if (show) "Hide the code" else "Add a device to this warehouse") }
                if (show) Text(Cloud.grouped(w), color = Color.White, fontFamily = FontFamily.Monospace, fontSize = 14.sp)
                OutlinedButton(onClick = { Cloud.leaveWarehouse(); show = false }) { Text("Leave this warehouse", color = Red) }
            } else {
                Fact("This device", "demo warehouse")
                Button(onClick = { App.scope.launch { Cloud.createWarehouse(); show = Cloud.warehouse != null } }) { Text("Start a warehouse and get a code", color = Color.Black) }
                OutlinedTextField(code, { code = it.uppercase() }, label = { Text("Code from another device") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedButton(onClick = { App.scope.launch { if (Cloud.join(code)) code = "" } }, enabled = Cloud.cleanCode(code).length == 26) { Text("Join with this code") }
            }
            Cloud.warehouseNote?.let { Text(it, color = Amber, fontSize = 13.sp) }
            Text("A second device joins with the code and sees the same stock, receipts and print queue. Joining needs a connection once. The code from the iPhone app works here.", color = Gray, fontSize = 12.sp)
        }
        Card("Printer on the warehouse network") {
            Button(onClick = { printDocs(ctx, "FireDock test page", "<html><body><h1>FireDock test page</h1><p>${Station.name}</p></body></html>") }) { Text("Choose a printer and print a test page", color = Color.Black) }
            Text("Android's print service finds printers on the local network; no internet needed. The printer you pick there is remembered by Android.", color = Gray, fontSize = 12.sp)
        }
        Card("Firebase on this phone") {
            Button(onClick = { App.scope.launch { FirebaseCheck.run() } }) { Text("Run the Firebase check", color = Color.Black) }
            for (r in FirebaseCheck.rows) Text("${if (r.ok) "PASS" else "FAIL"} · ${r.name} · ${r.detail} · ${r.ms} ms", color = if (r.ok) Green else Amber, fontSize = 13.sp)
        }
        Card("Receiving station") {
            OutlinedTextField(Station.name, { Station.rename(it) }, label = { Text("Station name") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            Fact("Sent to the cloud at receiving", "${Station.cloudCallsAtReceiving}")
            Fact("Label reader", "inside the app, on device")
            Fact("Gemini Nano on this phone", Cloud.nano)
            Fact("Firebase", if (Cloud.enabled) "connected · anonymous device user" else "not in this build")
        }
    }
}
