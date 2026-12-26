package dev.pam.backgroundtransfer

import android.content.SharedPreferences
import dev.pam.nativeapp.protocol.WireValue
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TransferStoreTest {
    private val preferences = MemoryPreferences()
    private val responses = MemoryResponses()
    private val id = "transfer-0001"
    private val body = """{"token":"LEAK-123"}"""

    @Test
    fun theResponseBodyIsNeverWrittenToThePlainTextRegistry() {
        val store = TransferStore(preferences, responses)
        store.put(TransferRecord(id, kind = 2))
        store.update(id) { it.copy(state = TransferStates.SUCCEEDED, statusCode = 201, responseBody = body) }

        assertFalse(preferences.raw(id).contains("LEAK-123"))
        assertFalse(JSONObject(preferences.raw(id)).has("responseBody"))
        assertEquals(201, JSONObject(preferences.raw(id)).getInt("statusCode"))
        assertEquals(body, responses.bodies[id])
        assertEquals(body, store.get(id)!!.responseBody)
        assertEquals(WireValue.Text(body), store.get(id)!!.toWire()["responseBody"])
    }

    @Test
    fun aRestartedStoreReadsTheBodyOnlyWhenTheRecordIsAskedFor() {
        TransferStore(preferences, responses).apply {
            put(TransferRecord(id, kind = 2, tag = "chat"))
            update(id) { it.copy(state = TransferStates.SUCCEEDED, responseBody = body) }
            put(TransferRecord("transfer-0002", kind = 2, tag = "chat"))
        }
        responses.reads = 0

        val restarted = TransferStore(preferences, responses)
        assertEquals(0, responses.reads)
        assertEquals(body, restarted.get(id)!!.responseBody)
        assertEquals(body, restarted.get(id)!!.responseBody)
        assertEquals(1, responses.reads)
        assertEquals(mapOf(id to body, "transfer-0002" to ""), restarted.all("chat").associate { it.id to it.responseBody })
        assertEquals(2, responses.reads) // transfer-0002 has no body: one miss, then never again
        assertEquals(listOf(id), restarted.finishedBefore(Long.MAX_VALUE))
    }

    @Test
    fun anUpdateAfterARestartKeepsTheStoredBody() {
        TransferStore(preferences, responses).apply {
            put(TransferRecord(id, kind = 2))
            update(id) { it.copy(state = TransferStates.FAILED, responseBody = body) }
        }
        val writes = responses.writes

        val restarted = TransferStore(preferences, responses)
        val updated = restarted.update(id) { it.copy(message = "seen") }
        assertEquals(body, updated!!.responseBody)
        assertEquals(writes, responses.writes)
        assertEquals(body, responses.bodies[id])
    }

    @Test
    fun aPlainTextBodyFromAnOlderVersionMovesToTheEncryptedStore() {
        val legacy = TransferRecord(id, kind = 2, state = TransferStates.SUCCEEDED, statusCode = 200, responseBody = body)
        preferences.edit().putString(id, legacy.toJson().toString()).apply()
        assertTrue(preferences.raw(id).contains("LEAK-123"))

        val store = TransferStore(preferences, responses)
        assertFalse(preferences.raw(id).contains("LEAK-123"))
        assertEquals(body, responses.bodies[id])
        assertEquals(body, store.get(id)!!.responseBody)
        assertEquals(200, store.get(id)!!.statusCode)
    }

    @Test
    fun progressDoesNotRewriteTheBodyAndRetryClearsIt() {
        val store = TransferStore(preferences, responses)
        store.put(TransferRecord(id, kind = 2))
        store.update(id) { it.copy(state = TransferStates.RETRYING, responseBody = body) }
        val writes = responses.writes
        store.update(id) { it.copy(state = TransferStates.RUNNING) }
        store.progress(id, 10, 100)
        assertEquals(writes, responses.writes)

        store.update(id) { it.copy(state = TransferStates.QUEUED, statusCode = 0, responseBody = "") }
        assertNull(responses.bodies[id])
        assertEquals("", store.get(id)!!.responseBody)
    }

    @Test
    fun removeDeletesTheBody() {
        val store = TransferStore(preferences, responses)
        store.put(TransferRecord(id, kind = 2))
        store.update(id) { it.copy(state = TransferStates.SUCCEEDED, responseBody = body) }
        store.remove(id)
        assertNull(responses.bodies[id])
        assertNull(store.get(id))
        assertFalse(preferences.all.containsKey(id))
    }

    @Test
    fun aBodyThatCannotBeEncryptedStaysInMemoryOnly() {
        responses.failWrites = true
        val store = TransferStore(preferences, responses)
        store.put(TransferRecord(id, kind = 2))
        store.update(id) { it.copy(state = TransferStates.SUCCEEDED, responseBody = body) }
        assertFalse(preferences.raw(id).contains("LEAK-123"))
        assertEquals(body, store.get(id)!!.responseBody)
    }

    private class MemoryResponses : ResponseBodies {
        val bodies = mutableMapOf<String, String>()
        var reads = 0
        var writes = 0
        var failWrites = false

        override fun read(id: String): String? {
            reads++
            return bodies[id]
        }

        override fun write(id: String, body: String) {
            check(!failWrites) { "Keystore unavailable" }
            writes++
            bodies[id] = body
        }

        override fun delete(id: String) {
            bodies.remove(id)
        }
    }

    /** `SharedPreferences` is an interface, so the store runs on the JVM without Robolectric. */
    private class MemoryPreferences : SharedPreferences {
        private val values = mutableMapOf<String, Any?>()

        fun raw(key: String): String = values[key] as String

        override fun getAll(): Map<String, *> = values.toMap()
        override fun getString(key: String, defValue: String?): String? = values[key] as String? ?: defValue
        override fun getStringSet(key: String, defValues: Set<String>?): Set<String>? = defValues
        override fun getInt(key: String, defValue: Int): Int = defValue
        override fun getLong(key: String, defValue: Long): Long = defValue
        override fun getFloat(key: String, defValue: Float): Float = defValue
        override fun getBoolean(key: String, defValue: Boolean): Boolean = defValue
        override fun contains(key: String): Boolean = key in values
        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) = Unit

        override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
            private val changes = mutableMapOf<String, Any?>()
            private val removals = mutableSetOf<String>()

            override fun putString(key: String, value: String?) = apply { changes[key] = value }
            override fun putStringSet(key: String, values: Set<String>?) = apply { changes[key] = values }
            override fun putInt(key: String, value: Int) = apply { changes[key] = value }
            override fun putLong(key: String, value: Long) = apply { changes[key] = value }
            override fun putFloat(key: String, value: Float) = apply { changes[key] = value }
            override fun putBoolean(key: String, value: Boolean) = apply { changes[key] = value }
            override fun remove(key: String) = apply { removals += key }
            override fun clear() = apply { removals += values.keys }
            override fun commit(): Boolean {
                apply()
                return true
            }

            override fun apply() {
                removals.forEach { values.remove(it) }
                values.putAll(changes)
            }
        }
    }
}
