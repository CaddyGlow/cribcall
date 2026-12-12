package com.cribcall.cribcall

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

/**
 * Android 15 stops dataSync and mediaProcessing services after 6 hours a day
 * and crashes the app if they keep running. The monitor and listener run all
 * night, so none of their services may declare a time-limited type.
 */
class ForegroundServiceTypesTest {
    private val androidNs = "http://schemas.android.com/apk/res/android"

    private fun serviceTypes(): Map<String, Set<String>> {
        val manifest = File("src/main/AndroidManifest.xml")
        val factory = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
        val services = factory.newDocumentBuilder().parse(manifest).getElementsByTagName("service")
        return (0 until services.length).associate { index ->
            val service = services.item(index) as Element
            service.getAttributeNS(androidNs, "name") to
                service.getAttributeNS(androidNs, "foregroundServiceType")
                    .split('|').filter { it.isNotBlank() }.toSet()
        }
    }

    @Test
    fun longRunningServicesAvoidTimeLimitedTypes() {
        val types = serviceTypes()
        for (name in listOf(".MonitorService", ".AudioCaptureService", ".ListenerService")) {
            val declared = types[name] ?: error("$name is not declared")
            assertTrue("$name declares $declared", declared.none { it in setOf("dataSync", "mediaProcessing") })
        }
    }

    @Test
    fun servicesDeclareEveryTypeTheyStartWith() {
        val types = serviceTypes()
        assertEquals(setOf("connectedDevice", "camera"), types[".MonitorService"])
        assertEquals(setOf("microphone", "connectedDevice"), types[".AudioCaptureService"])
        assertEquals(setOf("connectedDevice"), types[".ListenerService"])
    }
}
