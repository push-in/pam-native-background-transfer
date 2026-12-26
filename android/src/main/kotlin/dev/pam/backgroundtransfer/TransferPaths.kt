package dev.pam.backgroundtransfer

import android.content.Context
import java.io.File
import java.net.URI
import okhttp3.HttpUrl

/** Resolves PAM sandbox paths (the `FileReference` space rooted at `filesDir/pam-files`). */
internal object TransferPaths {
    fun requireRelative(path: String) {
        require(
            path.isNotEmpty() && path.length <= 1024 && !path.startsWith("/") && '\u0000' !in path && '\\' !in path &&
                path.split('/').none { it.isEmpty() || it == "." || it == ".." },
        ) { "Transfer paths must be relative sandbox paths" }
    }

    fun root(context: Context): File = File(context.filesDir, "pam-files").apply { mkdirs() }.canonicalFile

    fun resolve(context: Context, path: String, mustExist: Boolean): File {
        requireRelative(path)
        val root = root(context)
        val file = File(root, path).canonicalFile
        require(file.path.startsWith(root.path + File.separator)) { "Path escapes the application sandbox" }
        if (mustExist) require(file.isFile) { "File does not exist: $path" }
        return file
    }

    /** Private, non-backed-up working directory of one transfer (encrypted payloads, transcodes). */
    fun workDirectory(context: Context, id: String): File {
        require(id.matches(Regex("[A-Za-z0-9-]{8,64}"))) { "Invalid transfer identifier" }
        return File(workRoot(context), id)
    }

    fun workRoot(context: Context): File = File(context.noBackupFilesDir, "pam-background-transfer")
}

internal object TransferUrls {
    private val LOOPBACK = setOf("127.0.0.1", "localhost", "::1", "[::1]")

    /** HTTPS everywhere; plain HTTP only for loopback test servers. */
    fun requireAllowed(url: String) {
        val uri = runCatching { URI(url) }.getOrNull()
        val scheme = uri?.scheme?.lowercase()
        val host = uri?.host?.lowercase()
        require(uri != null && host != null && (scheme == "https" || (scheme == "http" && host in LOOPBACK))) {
            "Transfers require an HTTPS URL"
        }
    }

    /**
     * `scheme://host:port`, lowercased, with the scheme's default port filled in;
     * null when [url] has no parsable host (never the same origin as anything).
     */
    fun origin(url: String): String? {
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        val host = uri.host?.lowercase() ?: return null
        val port = if (uri.port != -1) uri.port else if (scheme == "https") 443 else 80
        return "$scheme://$host:$port"
    }
}

/**
 * Keeps a step's credentials on the origin the app named. A redirect to another
 * scheme, host or port drops the credential headers and every header whose value
 * came from a `Secret`; OkHttp on its own removes only `Authorization`.
 */
internal data class RedirectGuard(private val origin: String?, private val secretHeaders: Set<String>) {
    /** Headers that must not reach [url]; empty while the request stays on the step's origin. */
    fun headersToDrop(url: String): Set<String> =
        if (origin != null && TransferUrls.origin(url) == origin) emptySet() else CREDENTIAL_HEADERS + secretHeaders

    /**
     * Same as the `String` overload for an OkHttp URL. Only the origin is compared:
     * OkHttp keeps query characters such as `|` and `{` raw, which [URI] rejects.
     */
    fun headersToDrop(url: HttpUrl): Set<String> = headersToDrop(url.resolve("/")!!.toString())

    companion object {
        val CREDENTIAL_HEADERS = setOf("Authorization", "Proxy-Authorization", "Cookie")

        fun forStep(url: String, step: StepSpec) = RedirectGuard(
            TransferUrls.origin(url),
            step.headers.filter { it.secretVault != null || it.secretValue != null }.map { it.name }.toSet(),
        )
    }
}
