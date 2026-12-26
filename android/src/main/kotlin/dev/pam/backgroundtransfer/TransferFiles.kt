package dev.pam.backgroundtransfer

import android.content.Context
import java.io.File

/** Encrypted on-disk payloads of a transfer, kept outside backups. */
internal object TransferFiles {
    fun writeSpec(context: Context, id: String, json: String) =
        TransferCrypto.writeFile(File(TransferPaths.workDirectory(context, id), "spec.enc"), json)

    fun readSpec(context: Context, id: String): TransferSpec =
        TransferSpec.parse(TransferCrypto.readFile(File(TransferPaths.workDirectory(context, id), "spec.enc")))

    fun hasSpec(context: Context, id: String) = File(TransferPaths.workDirectory(context, id), "spec.enc").isFile

    fun writeProgress(context: Context, id: String, progress: TransferProgress) =
        TransferCrypto.writeFile(File(TransferPaths.workDirectory(context, id), "progress.enc"), progress.toJson())

    fun readProgress(context: Context, id: String): TransferProgress {
        val file = File(TransferPaths.workDirectory(context, id), "progress.enc")
        return if (file.isFile) runCatching { TransferProgress.fromJson(TransferCrypto.readFile(file)) }.getOrDefault(TransferProgress()) else TransferProgress()
    }

    fun resetProgress(context: Context, id: String) {
        File(TransferPaths.workDirectory(context, id), "progress.enc").delete()
    }

    fun delete(context: Context, id: String) {
        TransferPaths.workDirectory(context, id).deleteRecursively()
    }

    /** After a success: drops the spec, checkpoint and transcodes, keeps the response body. */
    fun deletePayload(context: Context, id: String) {
        TransferPaths.workDirectory(context, id).listFiles().orEmpty().filter { it.name != RESPONSE }.forEach { it.deleteRecursively() }
    }

    /** The last response body of each transfer, encrypted next to its payload until `forget()`/`prune()`. */
    fun responses(context: Context): ResponseBodies {
        val app = context.applicationContext
        return object : ResponseBodies {
            override fun read(id: String): String? = response(app, id).takeIf { it.isFile }?.let(TransferCrypto::readFile)

            override fun write(id: String, body: String) = TransferCrypto.writeFile(response(app, id), body)

            override fun delete(id: String) {
                response(app, id).delete()
            }
        }
    }

    private fun response(context: Context, id: String) = File(TransferPaths.workDirectory(context, id), RESPONSE)

    private const val RESPONSE = "response.enc"

    /** Working directories of transfers that no longer have a record. */
    fun orphans(context: Context, known: Set<String>): List<File> =
        TransferPaths.workRoot(context).listFiles().orEmpty().filter { it.isDirectory && it.name !in known }
}
