package dev.pam.backgroundtransfer

import android.content.Context
import android.content.SharedPreferences
import dev.pam.nativeapp.protocol.WireValue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import org.json.JSONArray
import org.json.JSONObject

internal object TransferStates {
    const val QUEUED = 1
    const val RUNNING = 2
    const val SUCCEEDED = 3
    const val FAILED = 4
    const val CANCELLED = 5
    const val RETRYING = 6

    fun finished(state: Int) = state == SUCCEEDED || state == FAILED || state == CANCELLED
}

internal object TransferStages {
    const val WAITING = 1
    const val TRANSCODING = 2
    const val UPLOADING = 3
    const val REQUESTING = 4
    const val DOWNLOADING = 5
    const val DONE = 6
}

/**
 * Public state of one transfer. Secrets and request bodies live only in the
 * encrypted payload; the last response body is kept in [ResponseBodies], never
 * in the plain-text record.
 */
internal data class TransferRecord(
    val id: String,
    val kind: Int,
    val state: Int = TransferStates.QUEUED,
    val stage: Int = TransferStages.WAITING,
    val step: Int = 0,
    val steps: Int = 1,
    val transferred: Long = 0,
    val total: Long = 0,
    val attempt: Int = 0,
    val message: String = "",
    val tag: String? = null,
    val unique: String? = null,
    val statusCode: Int = 0,
    val responseBody: String = "",
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = createdAt,
) {
    /** Snapshot for PHP (`list`), response body included. */
    fun toJson(): JSONObject = JSONObject()
        .put("identifier", id).put("kind", kind).put("state", state).put("stage", stage)
        .put("step", step).put("steps", steps).put("bytesTransferred", transferred).put("bytesTotal", total)
        .put("attempt", attempt).put("message", message).put("tag", tag ?: "").put("unique", unique ?: "")
        .put("statusCode", statusCode).put("responseBody", responseBody)
        .put("createdAt", createdAt).put("updatedAt", updatedAt)

    /** What the plain-text registry keeps: everything but the response body. */
    fun toStoredJson(): JSONObject = toJson().apply { remove("responseBody") }

    fun toWire(): Map<String, WireValue> = mapOf(
        "identifier" to WireValue.Text(id),
        "kind" to WireValue.Integer(kind.toLong()),
        "state" to WireValue.Integer(state.toLong()),
        "stage" to WireValue.Integer(stage.toLong()),
        "step" to WireValue.Integer(step.toLong()),
        "steps" to WireValue.Integer(steps.toLong()),
        "bytesTransferred" to WireValue.Integer(transferred),
        "bytesTotal" to WireValue.Integer(total),
        "attempt" to WireValue.Integer(attempt.toLong()),
        "message" to WireValue.Text(message),
        "tag" to WireValue.Text(tag.orEmpty()),
        "statusCode" to WireValue.Integer(statusCode.toLong()),
        "responseBody" to WireValue.Text(responseBody),
        "createdAt" to WireValue.Integer(createdAt),
        "updatedAt" to WireValue.Integer(updatedAt),
    )

    companion object {
        const val MAX_RESPONSE_CHARS = 256 * 1024

        fun fromJson(json: JSONObject) = TransferRecord(
            id = json.getString("identifier"),
            kind = json.optInt("kind", 2),
            state = json.optInt("state", TransferStates.FAILED),
            stage = json.optInt("stage", TransferStages.WAITING),
            step = json.optInt("step"),
            steps = json.optInt("steps", 1),
            transferred = json.optLong("bytesTransferred"),
            total = json.optLong("bytesTotal"),
            attempt = json.optInt("attempt"),
            message = json.optString("message"),
            tag = json.optStringOrNull("tag"),
            unique = json.optStringOrNull("unique"),
            statusCode = json.optInt("statusCode"),
            // Only records written by 0.5.0 and older still carry it.
            responseBody = json.optString("responseBody"),
            createdAt = json.optLong("createdAt"),
            updatedAt = json.optLong("updatedAt"),
        )
    }
}

/** Encrypted, non-backed-up storage of each transfer's last response body. */
internal interface ResponseBodies {
    fun read(id: String): String?

    fun write(id: String, body: String)

    fun delete(id: String)
}

/**
 * Process-wide persistent transfer registry with live listeners. Progress is
 * published to listeners at most every [PROGRESS_INTERVAL_MS] and persisted
 * at most once per second; lifecycle changes are always persisted and published.
 *
 * Response bodies (up to 256 KiB each, kept until `prune()`/`forget()`) are
 * read from [responses] the first time a record is asked for, not at start.
 */
internal class TransferStore(
    private val preferences: SharedPreferences,
    private val responses: ResponseBodies,
) {
    private val records = ConcurrentHashMap<String, TransferRecord>()
    private val unread: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val listeners = ConcurrentHashMap<String, CopyOnWriteArrayList<(TransferRecord) -> Unit>>()
    private val lastPublished = ConcurrentHashMap<String, Long>()
    private val lastPersisted = ConcurrentHashMap<String, Long>()

    init {
        val plainBodies = mutableListOf<TransferRecord>()
        preferences.all.forEach { (key, value) ->
            val record = (value as? String)?.let { raw -> runCatching { TransferRecord.fromJson(JSONObject(raw)) }.getOrNull() }
                ?: return@forEach
            records[key] = record
            if (record.responseBody.isEmpty()) unread += key else plainBodies += record
        }
        // 0.5.0 and older kept the body in the plain-text record: move it to the encrypted store.
        plainBodies.forEach { persist(it, bodyChanged = true) }
    }

    fun get(id: String): TransferRecord? = if (id in unread) records.computeIfPresent(id) { _, current -> loaded(current) } else records[id]

    fun all(tag: String? = null): List<TransferRecord> =
        records.values.filter { tag == null || it.tag == tag }.sortedByDescending { it.createdAt }.mapNotNull { get(it.id) }

    fun findUnfinishedUnique(key: String): TransferRecord? =
        records.values.firstOrNull { it.unique == key && !TransferStates.finished(it.state) }?.let { get(it.id) }

    /** Finished records last changed at or before [cutoff], without reading their bodies. */
    fun finishedBefore(cutoff: Long): List<String> =
        records.values.filter { TransferStates.finished(it.state) && it.updatedAt <= cutoff }.map { it.id }

    fun ids(): Set<String> = records.keys.toSet()

    fun put(record: TransferRecord) {
        records[record.id] = record
        unread -= record.id
        persist(record, bodyChanged = true)
        publish(record)
    }

    /** Lifecycle mutation: always persisted and published. */
    fun update(id: String, change: (TransferRecord) -> TransferRecord): TransferRecord? {
        var previous: TransferRecord? = null
        var updated: TransferRecord? = null
        records.computeIfPresent(id) { _, stored ->
            val current = loaded(stored)
            previous = current
            change(current).copy(updatedAt = System.currentTimeMillis()).also { updated = it }
        }
        updated?.let {
            persist(it, bodyChanged = it.responseBody != previous?.responseBody)
            publish(it)
        }
        return updated
    }

    /** High-frequency byte progress: throttled persistence and publication. */
    fun progress(id: String, transferred: Long, total: Long) {
        var updated: TransferRecord? = null
        records.computeIfPresent(id) { _, current ->
            if (TransferStates.finished(current.state)) current
            else current.copy(transferred = transferred, total = total, updatedAt = System.currentTimeMillis()).also { updated = it }
        }
        val record = updated ?: return
        val now = System.currentTimeMillis()
        if (now - (lastPersisted[id] ?: 0) >= 1_000) {
            lastPersisted[id] = now
            persist(record, bodyChanged = false)
        }
        if (now - (lastPublished[id] ?: 0) >= PROGRESS_INTERVAL_MS || (total > 0 && transferred >= total)) publish(record)
    }

    fun remove(id: String) {
        records.remove(id)
        unread.remove(id)
        lastPersisted.remove(id)
        lastPublished.remove(id)
        preferences.edit().remove(id).apply()
        runCatching { responses.delete(id) }
    }

    fun observe(id: String, listener: (TransferRecord) -> Unit): () -> Unit {
        val list = listeners.getOrPut(id) { CopyOnWriteArrayList() }
        list.add(listener)
        return { list.remove(listener) }
    }

    fun toJsonArray(records: List<TransferRecord>): JSONArray = JSONArray().apply { records.forEach { put(it.toJson()) } }

    /** Runs inside the map's per-key lock, so an update never races the first read of the body. */
    private fun loaded(record: TransferRecord): TransferRecord {
        if (!unread.remove(record.id)) return record
        val body = runCatching { responses.read(record.id) }.getOrNull().orEmpty()
        return if (body.isEmpty()) record else record.copy(responseBody = body)
    }

    private fun persist(record: TransferRecord, bodyChanged: Boolean) {
        if (bodyChanged) {
            // If the key is unavailable the body stays in memory only: it is never written in clear.
            runCatching { if (record.responseBody.isEmpty()) responses.delete(record.id) else responses.write(record.id, record.responseBody) }
        }
        preferences.edit().putString(record.id, record.toStoredJson().toString()).apply()
    }

    private fun publish(record: TransferRecord) {
        lastPublished[record.id] = System.currentTimeMillis()
        listeners[record.id]?.forEach { listener -> runCatching { listener(record) } }
    }

    companion object {
        const val PROGRESS_INTERVAL_MS = 200L
        private const val PREFERENCES = "dev.pam.background-transfer.v3"

        @Volatile private var instance: TransferStore? = null

        fun get(context: Context): TransferStore =
            instance ?: synchronized(this) {
                instance ?: context.applicationContext.let { app ->
                    TransferStore(app.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE), TransferFiles.responses(app))
                }.also { instance = it }
            }
    }
}
