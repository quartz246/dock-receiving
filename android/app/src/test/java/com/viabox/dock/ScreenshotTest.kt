package com.viabox.dock

import android.app.Application
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File

class TestApp : Application()

/** The real Compose screens rendered on the JVM (no emulator on this box). No Firebase here: stock and the prepared
 *  parcel are put in by the test, so these show layout, not a live run. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi", application = TestApp::class)
class ScreenshotTest {
    @get:Rule val compose = createComposeRule()
    private val out = File("build/screenshots").apply { mkdirs() }

    @Before fun setup() {
        App.ctx = RuntimeEnvironment.getApplication()
        Rules.customers = listOf(Customer("VBX-86008", "Ivan Schmidt", "IN"))
        Cloud.stock.clear()
        Cloud.stock["R-WB205EF"] = Stock("R-WB205EF", "VBX-86008", "shelf", "E-07-1", status = "stored", weightLb = 11.9, at = "2026-11-28T10:00:00Z", prep = "pending")
        Cloud.stock["R-08T9Z1N"] = Stock("R-08T9Z1N", "VBX-73565", "hold", "HD-01", status = "hold", prep = "pending")
    }
    private fun shot(name: String, c: @androidx.compose.runtime.Composable () -> Unit) {
        compose.setContent { MaterialTheme(colorScheme = darkColorScheme(primary = Amber, background = Bg, surface = Bg)) { Box(Modifier.fillMaxSize().background(Bg)) { c() } } }
        compose.waitForIdle()
        compose.onRoot().captureRoboImage(File(out, name).path)
    }
    @Test fun receiving_empty() = shot("1_receiving.png") { ReceivingScreen() }
    @Test fun prep_with_documents() {
        val x = Rules.shipments(Cloud.stock.values).first()
        Station.prep["R-WB205EF"] = Station.Prep("ready", "Cotton T-shirts, knitted", 3, "6109.10", "Gemini's pick, found in the Harmonized System list.", "Poly bag each, single-wall box, no void fill needed.", "allowed", 2140)
        Station.docs[x.suite] = Rules.docs(x, Station.lines(x), "2026-11-28")
        shot("2_ship_prep_documents.png") { PrepScreen() }
    }
    @Test fun stock() = shot("3_stock.png") { StockScreen() }
    @Test fun settings() = shot("4_settings.png") { SettingsScreen() }
}
