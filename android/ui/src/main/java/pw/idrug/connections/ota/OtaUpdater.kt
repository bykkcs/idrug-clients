package pw.idrug.connections.ota

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.TimeUnit
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import pw.idrug.connections.Application
import pw.idrug.connections.BuildConfig

/**
 * Manual, foreground-only updater for the sideload release channel.
 *
 * The downloaded package is accepted only when its metadata digest, package name,
 * version code, and signing certificate all match the running application.
 */
class OtaUpdater(
    context: Context,
    baseUrl: String = BuildConfig.API_BASE_URL,
    client: OkHttpClient = Application.getHttpClient()
) {
    private val appContext = context.applicationContext
    private val trustedBaseUrl = OtaPolicy.trustedBaseUrl(baseUrl)
    private val metadataUrl: HttpUrl = checkNotNull(
        trustedBaseUrl.resolve("/api/v1/app/android/latest")
    )
    private val httpClient = client.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
        .callTimeout(10, TimeUnit.MINUTES)
        .build()
    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = false
        explicitNulls = false
    }
    private val metadataClient = httpClient.newBuilder().callTimeout(20, TimeUnit.SECONDS).build()

    suspend fun checkForUpdate(): Result<OtaMetadata?> = runResult {
        val request = Request.Builder()
            .url(metadataUrl)
            .header("Accept", "application/json")
            .header("Cache-Control", "no-cache")
            .header("User-Agent", Application.USER_AGENT)
            .build()
        execute(request, metadataClient).use { response ->
            requireSuccessful(response, "metadata")
            requireSameOrigin(response.request.url)
            val body = response.body
            val contentLength = body.contentLength()
            if (contentLength > OtaPolicy.MAX_METADATA_BYTES) {
                throw IOException("Update metadata is too large")
            }
            val raw = body.byteStream().use {
                readBounded(it, OtaPolicy.MAX_METADATA_BYTES)
            }.toString(Charsets.UTF_8)
            val metadata = json.decodeFromString<OtaMetadata>(raw)
            OtaPolicy.validate(metadata, appContext.packageName, trustedBaseUrl)
            metadata.takeIf { it.versionCode > BuildConfig.VERSION_CODE }
        }
    }

    suspend fun downloadAndVerify(metadata: OtaMetadata): Result<File> = runResult {
        OtaPolicy.validate(metadata, appContext.packageName, trustedBaseUrl)
        require(metadata.versionCode > BuildConfig.VERSION_CODE) {
            "The update is not newer than the installed application"
        }

        val updateDir = File(appContext.cacheDir, UPDATE_CACHE_DIRECTORY)
        if (!updateDir.exists() && !updateDir.mkdirs()) {
            throw IOException("Cannot create the private update directory")
        }
        cleanupOldUpdates(updateDir)
        if (updateDir.usableSpace < metadata.sizeBytes + FREE_SPACE_HEADROOM_BYTES) {
            throw IOException("Not enough private storage for the update")
        }

        val finalFile = File(updateDir, "idrug-update-${metadata.versionCode}.apk")
        val partialFile = File(updateDir, "${finalFile.name}.part")
        finalFile.delete()
        partialFile.delete()

        try {
            val apkUrl = metadata.apkUrl.toHttpUrlChecked()
            val request = Request.Builder()
                .url(apkUrl)
                .header("Accept", APK_MIME_TYPE)
                .header("Cache-Control", "no-cache")
                .header("User-Agent", Application.USER_AGENT)
                .build()
            execute(request).use { response ->
                requireSuccessful(response, "APK")
                requireSameOrigin(response.request.url)
                val body = response.body
                val contentLength = body.contentLength()
                if (contentLength >= 0L && contentLength != metadata.sizeBytes) {
                    throw IOException("APK size does not match metadata")
                }

                val digest = MessageDigest.getInstance("SHA-256")
                var totalBytes = 0L
                body.byteStream().use { input ->
                    FileOutputStream(partialFile).use { output ->
                        val buffer = ByteArray(DOWNLOAD_BUFFER_BYTES)
                        while (true) {
                            currentCoroutineContext().ensureActive()
                            val read = input.read(buffer)
                            if (read < 0) break
                            if (read == 0) continue
                            totalBytes += read
                            if (totalBytes > metadata.sizeBytes ||
                                totalBytes > OtaPolicy.MAX_APK_BYTES
                            ) {
                                throw IOException("APK exceeds the declared size")
                            }
                            digest.update(buffer, 0, read)
                            output.write(buffer, 0, read)
                        }
                        output.fd.sync()
                    }
                }
                if (totalBytes != metadata.sizeBytes) {
                    throw IOException("APK download is incomplete")
                }
                val actualDigest = digest.digest().toHex()
                if (!actualDigest.equals(metadata.sha256, ignoreCase = true)) {
                    throw SecurityException("APK digest verification failed")
                }
            }

            verifyArchive(partialFile, metadata)
            if (!partialFile.renameTo(finalFile)) {
                throw IOException("Cannot finalize the verified update")
            }
            finalFile
        } finally {
            partialFile.delete()
        }
    }

    /** Revalidate after returning from Android settings or restoring activity state. */
    suspend fun verifyPendingInstall(file: File, metadata: OtaMetadata): Result<File> = runResult {
        OtaPolicy.validate(metadata, appContext.packageName, trustedBaseUrl)
        require(metadata.versionCode > BuildConfig.VERSION_CODE) { "Update is not newer" }
        val directory = File(appContext.cacheDir, UPDATE_CACHE_DIRECTORY).canonicalFile
        val candidate = file.canonicalFile
        require(candidate.parentFile == directory && candidate.name == "idrug-update-${metadata.versionCode}.apk")
        require(candidate.isFile && candidate.length() == metadata.sizeBytes)
        val digest = MessageDigest.getInstance("SHA-256")
        candidate.inputStream().use { input ->
            val buffer = ByteArray(DOWNLOAD_BUFFER_BYTES)
            while (true) {
                currentCoroutineContext().ensureActive()
                val count = input.read(buffer)
                if (count < 0) break
                if (count > 0) digest.update(buffer, 0, count)
            }
        }
        require(digest.digest().toHex().equals(metadata.sha256, ignoreCase = true))
        verifyArchive(candidate, metadata)
        candidate
    }

    private fun verifyArchive(file: File, metadata: OtaMetadata) {
        val packageManager = appContext.packageManager
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION")
            PackageManager.GET_SIGNATURES
        }
        val archive = packageManager.getPackageArchiveInfo(file.absolutePath, flags)
            ?: throw SecurityException("Downloaded file is not an Android package")
        if (archive.packageName != appContext.packageName ||
            archive.packageName != metadata.packageName
        ) {
            throw SecurityException("APK package name verification failed")
        }
        if (archive.versionCodeLong() != metadata.versionCode.toLong()) {
            throw SecurityException("APK version verification failed")
        }

        val installed = packageManager.getPackageInfo(appContext.packageName, flags)
        val installedSigners = installed.signerDigests()
        val archiveSigners = archive.signerDigests()
        if (installedSigners.isEmpty() || archiveSigners != installedSigners) {
            throw SecurityException("APK signature verification failed")
        }
    }

    private suspend fun execute(request: Request, client: OkHttpClient = httpClient): Response =
        suspendCancellableCoroutine { continuation ->
            val call = client.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    continuation.resumeWith(Result.failure(e))
                }

                override fun onResponse(call: Call, response: Response) {
                    continuation.resume(response) { _, cancelledResponse, _ ->
                        cancelledResponse.close()
                    }
                }
            })
        }

    private fun requireSuccessful(response: Response, payload: String) {
        if (!response.isSuccessful) {
            throw IOException("Update $payload request failed with HTTP ${response.code}")
        }
    }

    private fun requireSameOrigin(url: HttpUrl) {
        if (!url.isHttps || url.host != trustedBaseUrl.host || url.port != trustedBaseUrl.port) {
            throw SecurityException("Update response left the trusted origin")
        }
    }

    private fun String.toHttpUrlChecked(): HttpUrl {
        val url = toHttpUrl()
        requireSameOrigin(url)
        return url
    }

    private fun cleanupOldUpdates(directory: File) {
        val cutoff = System.currentTimeMillis() - UPDATE_RETENTION_MILLIS
        directory.listFiles()?.forEach { file ->
            if (!file.isFile || file.lastModified() < cutoff || file.name.endsWith(".part")) {
                file.delete()
            }
        }
    }

    private suspend fun <T> runResult(block: suspend () -> T): Result<T> =
        try {
            Result.success(withContext(Dispatchers.IO) { block() })
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            Result.failure(failure)
        }

    private fun readBounded(input: InputStream, maxBytes: Long): ByteArray {
        val output = ByteArrayOutputStream()
        val buffer = ByteArray(8 * 1024)
        var total = 0L
        while (true) {
            val read = input.read(buffer)
            if (read < 0) break
            if (read == 0) continue
            total += read
            if (total > maxBytes) throw IOException("Response exceeds the allowed size")
            output.write(buffer, 0, read)
        }
        return output.toByteArray()
    }

    private fun PackageInfo.versionCodeLong(): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            longVersionCode
        } else {
            @Suppress("DEPRECATION")
            versionCode.toLong()
        }

    private fun PackageInfo.signerDigests(): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            signingInfo?.apkContentsSigners.orEmpty()
        } else {
            @Suppress("DEPRECATION")
            this.signatures.orEmpty()
        }
        return signatures.mapTo(linkedSetOf()) { signature ->
            MessageDigest.getInstance("SHA-256").digest(signature.toByteArray()).toHex()
        }
    }

    private fun ByteArray.toHex(): String = joinToString(separator = "") { byte ->
        String.format(Locale.ROOT, "%02x", byte.toInt() and 0xff)
    }

    private companion object {
        const val APK_MIME_TYPE = "application/vnd.android.package-archive"
        const val UPDATE_CACHE_DIRECTORY = "updates"
        const val DOWNLOAD_BUFFER_BYTES = 64 * 1024
        const val FREE_SPACE_HEADROOM_BYTES = 16L * 1024L * 1024L
        const val UPDATE_RETENTION_MILLIS = 3L * 24L * 60L * 60L * 1000L
    }
}
