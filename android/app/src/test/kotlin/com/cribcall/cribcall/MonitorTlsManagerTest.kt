package com.cribcall.cribcall

import java.io.IOException
import java.net.InetAddress
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLException
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import org.junit.Assert.assertEquals
import org.junit.Test

class MonitorTlsManagerTest {
    @Test
    fun pairingAndRevocationApplyToTheSameListeningSocket() {
        val ids = MtlsTestHelper.generateTestIdentities()
        val tls = MonitorTlsManager(ids.monitor.certificateDer, ids.monitor.privateKeyPkcs8, emptyList())
        tls.createServerSocket(0).use { server ->
            assertEquals(null, handshake(server, tls, ids))
            tls.addTrustedCert(ids.trusted.certificateDer)
            assertEquals(ids.trusted.fingerprint, handshake(server, tls, ids))
            tls.removeTrustedCert(ids.trusted.fingerprint)
            assertEquals(null, handshake(server, tls, ids))
        }
    }

    private fun handshake(server: SSLServerSocket, tls: MonitorTlsManager, ids: MtlsTestIdentities): String? {
        val result = CompletableFuture.supplyAsync {
            (server.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 5000
                try {
                    socket.startHandshake()
                    tls.validateClientCert(socket)
                } catch (_: SSLException) {
                    null
                }
            }
        }
        val client = MtlsTestHelper.createClientSslContext(ids.trusted, ids.monitor)
        (client.socketFactory.createSocket(InetAddress.getLoopbackAddress(), server.localPort) as SSLSocket).use {
            it.soTimeout = 5000
            try {
                it.startHandshake()
            } catch (_: IOException) {
                // The server-side result records whether the viewer was admitted.
            }
        }
        return result.get(5, TimeUnit.SECONDS)
    }
}
