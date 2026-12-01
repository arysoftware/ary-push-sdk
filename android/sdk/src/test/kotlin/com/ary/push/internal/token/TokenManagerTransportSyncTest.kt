package com.ary.push.internal.token

import com.ary.push.internal.storage.StorageManager
import com.ary.push.model.PushProvider
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/** The start-up check that keeps the stored token in step with the one FCM holds. */
@RunWith(RobolectricTestRunner::class)
class TokenManagerTransportSyncTest {

    private lateinit var storage: StorageManager
    private val changes = mutableListOf<String>()

    private fun manager() = TokenManager(storage) { token, _ -> changes += token }

    @Before
    fun setUp() {
        storage = StorageManager(RuntimeEnvironment.getApplication())
        storage.clearAll()
        changes.clear()
    }

    @After
    fun tearDown() {
        TokenManager.tokenSourceForTesting = null
    }

    private fun store(token: String) {
        storage.putString(StorageManager.KEY_PUSH_TOKEN, token, durable = true)
        storage.putString(StorageManager.KEY_PUSH_PROVIDER, PushProvider.FCM.wireValue)
    }

    @Test
    fun `a stale stored token is replaced by the token FCM holds now`() = runTest {
        store("OLD-EXPIRED")
        TokenManager.tokenSourceForTesting = { "CURRENT" }

        val token = manager().syncWithTransport()

        assertEquals("CURRENT", token)
        assertEquals("CURRENT", storage.getString(StorageManager.KEY_PUSH_TOKEN))
        assertEquals(listOf("CURRENT"), changes)   // the backend is told, exactly once
    }

    @Test
    fun `the same token is not reported as a change`() = runTest {
        store("SAME")
        TokenManager.tokenSourceForTesting = { "SAME" }

        assertEquals("SAME", manager().syncWithTransport())
        assertTrue(changes.isEmpty())
    }

    @Test
    fun `when FCM cannot answer the stored token is kept`() = runTest {
        store("STORED")
        TokenManager.tokenSourceForTesting = { null }

        assertEquals("STORED", manager().syncWithTransport())
        assertTrue(changes.isEmpty())
    }

    @Test
    fun `when FCM never answers the stored token is kept after the timeout`() = runTest {
        store("STORED")
        TokenManager.tokenSourceForTesting = { awaitCancellation() }

        assertEquals("STORED", manager().syncWithTransport())
        assertTrue(changes.isEmpty())
    }

    @Test
    fun `a first token is stored and reported`() = runTest {
        TokenManager.tokenSourceForTesting = { "FIRST" }

        assertEquals("FIRST", manager().syncWithTransport())
        assertEquals(listOf("FIRST"), changes)
    }

    @Test
    fun `the cached read used by getPushToken still answers from storage`() = runTest {
        store("STORED")
        TokenManager.tokenSourceForTesting = { "CURRENT" }

        assertEquals("STORED", manager().fetchToken())
    }
}
