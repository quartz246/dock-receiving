package com.viabox.dock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class RulesTest {
    @Before fun setup() { Rules.customers = listOf(Customer("VBX-86008", "Ivan Schmidt", "IN"), Customer("VBX-61750", "Marco Okafor", "GB")) }

    @Test fun label_text_to_facts() {
        // text as a text reader gives it: lines, tracking with spaces
        val r = Rules.parseLabel("UPS GROUND\nSHIP TO:\nIvan Schmidt\nVBX-86008\n4500 Demo Pkwy STE 100\nDOVER DE 19901\n11.9 LBS\nTRACKING #: 1Z 999 AA1 01 2345 6784")
        assertEquals("VBX-86008", r.suite); assertEquals("Ivan Schmidt", r.recipient); assertEquals("UPS", r.carrier)
        assertEquals("1Z999AA10123456784", r.tracking); assertEquals(11.9, Rules.pounds(r.weight)!!, 0.001)
        assertEquals("Ivan Schmidt", Rules.match(r.suite, r.recipient)!!.name)
        assertNull(Rules.match("VBX-00001", "Nobody Here"))
        // one digit misread in the suite, name right: corrected to the customer on file
        assertEquals("VBX-86008", Rules.match("VBX-86003", "Ivan Schmidt")!!.suite)
    }

    @Test fun limits_decide_the_zone() {
        assertEquals(setOf(Zone.hold), Rules.allowed(known = false, damaged = false, lb = 5.0))
        assertEquals(setOf(Zone.shelf), Rules.allowed(true, false, 11.9))     // a light parcel can never go to the floor
        assertEquals(setOf(Zone.floor), Rules.allowed(true, false, 50.0))
        assertEquals(setOf(Zone.cage, Zone.hold), Rules.allowed(true, true, 5.0))
        assertEquals(Zone.cage, Rules.limitZone(true, true, 80.0))
    }

    @Test fun cells_match_the_iphone_app() {
        // 86008 % 6 = 4 -> aisle E; 86008 / 6 = 14334, % 12 = 6 -> bay 07
        assertEquals("E-07-1", Rules.assign(Zone.shelf, listOf("x"), "VBX-86008", emptyList()).code)
        val one = Stock("R-1", "VBX-86008", "shelf", "E-07-1")
        assertEquals("E-07-1", Rules.assign(Zone.shelf, listOf("x"), "VBX-86008", listOf(one)).code)   // same customer, same bin
        assertEquals("FL-02", Rules.assign(Zone.floor, listOf("x"), "VBX-86008", listOf(Stock("R-2", "VBX-1", "floor", "FL-01"))).code)
        assertEquals("HD-01", Rules.assign(Zone.hold, listOf("x"), "", emptyList()).code)
        assertTrue(Regex("R-[0-9A-Z]{7}").matches(Rules.receiptId()))
    }

    @Test fun documents_and_the_queued_copy_without_the_name() {
        val stock = listOf(Stock("R-AAAAAAA", "VBX-86008", "shelf", "E-07-1", status = "stored", weightLb = 11.9, at = "2026-11-28T10:00:00Z"),
            Stock("R-BBBBBBB", "VBX-86008", "cage", "DC-01", condition = "major_damage", status = "damage"))
        val ships = Rules.shipments(stock)
        assertEquals(1, ships.size); assertEquals(1, ships[0].parcels.size)                 // the damaged parcel does not ship
        val lines = listOf(Rules.Line("R-AAAAAAA", "E-07-1", "Cotton T-shirts", 3, "6109.10", 11.9, "poly bag, single-wall box", "note"))
        val named = Rules.docs(ships[0], lines, "2026-11-28"); val queued = Rules.docs(ships[0], lines, "2026-11-28", named = false)
        assertEquals(listOf("Commercial invoice", "Packing list", "Customs declaration"), named.map { it.title })
        assertTrue(Rules.text(named[0]).contains("Ivan Schmidt")); assertFalse(queued.any { Rules.text(it).contains("Ivan Schmidt") })
        assertTrue(Rules.text(queued[0]).contains("(name on file)"))
        val html = Rules.html(named); assertTrue(html.contains("6109.10") && html.contains("Cotton T-shirts") && html.contains("United") .not() && html.contains("India"))
    }
}
