package com.viabox.dock

import androidx.compose.runtime.mutableStateListOf
import com.google.firebase.Firebase
import com.google.firebase.ai.InferenceMode
import com.google.firebase.ai.InferenceSource
import com.google.firebase.ai.OnDeviceConfig
import com.google.firebase.ai.ai
import com.google.firebase.ai.type.GenerativeBackend
import com.google.firebase.appcheck.FirebaseAppCheck
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.Source
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withTimeout
// Firebase self-check: every Firebase product this app uses, called for real on this phone, with the time it took.
// A line says PASS only after the call came back. Launch with --es DOCK_DEMO_FIREBASE_CHECK 1, or the button in Settings;
// adb logcat -s Dock | grep FirebaseCheck
object FirebaseCheck {
    data class Row(val name: String, val ok: Boolean, val detail: String, val ms: Int)
    val rows = mutableStateListOf<Row>()

    private suspend fun step(name: String, f: suspend () -> String) {
        val t0 = System.currentTimeMillis()
        val r = try { Row(name, true, withTimeout(40_000) { f() }, 0) } catch (e: Throwable) { Row(name, false, "${e.javaClass.simpleName}: ${e.message}".take(160), 0) }
        val row = r.copy(ms = (System.currentTimeMillis() - t0).toInt())
        rows.add(row)
        dlog.notice("[FirebaseCheck] ${if (row.ok) "PASS" else "FAIL"} $name · ${row.detail} · ${row.ms} ms")
    }

    suspend fun run() {
        rows.clear()
        if (!Cloud.enabled) { rows.add(Row("Firebase", false, "no google-services.json in this build", 0)); dlog.error("[FirebaseCheck] FAIL no Firebase project in this build"); return }
        step("Authentication (anonymous)") {
            val u = FirebaseAuth.getInstance().currentUser ?: FirebaseAuth.getInstance().signInAnonymously().await().user!!
            "signed in, anonymous=${u.isAnonymous}"
        }
        step("Cloud Firestore (write, read back from the server, delete)") {
            val ref = FirebaseFirestore.getInstance().document("warehouses/${(0 until 26).map { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".random() }.joinToString("")}/meta/check")
            val stamp = System.currentTimeMillis()
            ref.set(mapOf("v" to 1, "check" to stamp)).await()
            val back = ref.get(Source.SERVER).await()
            ref.delete().await()
            if (back.getLong("check") != stamp) error("read back a different value")
            "round trip ok"
        }
        step("App Check") { "token received (${FirebaseAppCheck.getInstance().getAppCheckToken(false).await().token.length} characters)" }
        step("Firebase AI Logic · Gemini in the cloud") {
            val r = Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(Cloud.MODEL).generateContent("Reply with the single word: ok")
            "\"${r.text?.trim()?.take(20)}\" from ${Cloud.MODEL}"
        }
        step("Firebase AI Logic · on-device model (Gemini Nano)") {
            val r = Firebase.ai(backend = GenerativeBackend.googleAI()).generativeModel(modelName = Cloud.MODEL, onDeviceConfig = OnDeviceConfig(InferenceMode.ONLY_ON_DEVICE)).generateContent("Reply with the single word: ok")
            if (r.inferenceSource != InferenceSource.ON_DEVICE) error("not answered on the device")
            "\"${r.text?.trim()?.take(20)}\" on this phone"
        }
        dlog.notice("[FirebaseCheck] done ${rows.count { it.ok }}/${rows.size} pass")
    }
}
