package pw.idrug.connections.engine.data.network

import java.io.File
import java.security.MessageDigest
import kotlinx.serialization.json.*

/** Immutable, content-addressed public routing data; contains no account credentials. */
class FullProfileResources(private val directory: File) {
    private val owner get() = directory.absolutePath

    /** A running generation owns its resource revision until its final stop completes. */
    fun pin(id: String?): AutoCloseable {
        if (id == null) return AutoCloseable { }
        requireId(id)
        val key = owner to id
        synchronized(writeLock) { pins[key] = (pins[key] ?: 0) + 1 }
        val closed = java.util.concurrent.atomic.AtomicBoolean()
        return AutoCloseable {
            if (closed.compareAndSet(false, true)) synchronized(writeLock) {
                val remaining = (pins[key] ?: 1) - 1
                if (remaining == 0) pins.remove(key) else pins[key] = remaining
            }
        }
    }

    /** Preserve live records, active cores and a bounded grace window for uncommitted imports. */
    fun collect(referencedIds: Set<String>, now: Long = System.currentTimeMillis()): Int = synchronized(writeLock) {
        val files = directory.listFiles().orEmpty()
        val active = pins.keys.filter { it.first == owner }.map { it.second }.toSet()
        val unused = files.filter { it.name.matches(ID) && it.name !in referencedIds && it.name !in active }
            .sortedByDescending { it.lastModified() }
        val recent = unused.filter { now - it.lastModified() < GRACE_MILLIS }
            .take(MAX_UNREFERENCED_REVISIONS).map { it.name }.toSet()
        var removed = 0
        files.forEach { file ->
            val obsolete = file.name.matches(ID) && file.name !in referencedIds && file.name !in active && file.name !in recent
            val abandoned = file.name.startsWith("pending-") && now - file.lastModified() >= GRACE_MILLIS
            if ((obsolete || abandoned) && file.delete()) removed++
        }
        removed
    }

    fun put(resources: JsonObject): String {
        val bytes = resources.toString().toByteArray(Charsets.UTF_8)
        validate(resources)
        val id = digest(bytes)
        synchronized(writeLock) {
            check(directory.isDirectory || directory.mkdirs())
            val target = File(directory, id)
            val intact = target.isFile && target.length() == bytes.size.toLong() &&
                runCatching { digest(target.readBytes()) == id }.getOrDefault(false)
            if (!intact) {
                val temporary = File.createTempFile("pending-", ".json", directory)
                try {
                    temporary.outputStream().use { it.write(bytes); it.fd.sync() }
                    check(temporary.renameTo(target)) { "Не удалось сохранить правила подписки" }
                } finally { temporary.delete() }
            }
        }
        return id
    }

    fun read(id: String?): JsonObject? {
        if (id == null) return null
        requireId(id)
        val bytes = synchronized(writeLock) {
            val file = File(directory, id)
            require(file.length() in 1..MAX_BYTES.toLong()) { "Правила подписки недоступны. Обновите подписку" }
            file.readBytes()
        }
        check(digest(bytes) == id) { "Повреждены правила подписки. Обновите подписку" }
        return Json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).jsonObject.also(::validate)
    }

    /** Reads the pinned resource revision, or falls back to the newest cached subscription resources or standalone defaults. */
    fun readOrFallback(id: String?): JsonObject {
        if (id != null) return read(id)!!
        val latest = synchronized(writeLock) {
            directory.listFiles().orEmpty()
                .filter { it.isFile && it.name.matches(ID) && it.length() in 1..MAX_BYTES.toLong() }
                .sortedByDescending { it.lastModified() }
                .firstNotNullOfOrNull { file ->
                    runCatching {
                        val bytes = file.readBytes()
                        check(digest(bytes) == file.name)
                        Json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).jsonObject.also(::validate)
                    }.getOrNull()
                }
        }
        return latest ?: pw.idrug.connections.engine.xray.FullProfileCompiler.defaultStandaloneResources
    }

    companion object {
        const val MAX_BYTES = 3 * 1024 * 1024
        private val writeLock = Any()
        private val pins = mutableMapOf<Pair<String, String>, Int>()
        private val ID = Regex("[a-f0-9]{64}")
        private const val GRACE_MILLIS = 60 * 60 * 1000L
        private const val MAX_UNREFERENCED_REVISIONS = 8
        private fun requireId(id: String) = require(id.matches(ID))
        fun digest(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }
        fun id(resources: JsonObject): String = digest(resources.toString().toByteArray(Charsets.UTF_8))
        fun validate(resources: JsonObject) {
            require(resources.toString().toByteArray().size <= MAX_BYTES)
            require(resources.keys == setOf("domain", "ip"))
            resources.values.forEach { kind ->
                require(kind is JsonObject && kind.size <= 32)
                kind.forEach { (name, entries) ->
                    require(name.matches(Regex("[a-z0-9_-]{1,64}")))
                    require(entries is JsonArray && entries.size <= 100_000)
                    entries.forEach { entry ->
                        require(entry is JsonPrimitive && entry.isString && entry.content.length in 1..2048)
                        require(entry.content.none { it.code < 32 })
                    }
                }
            }
        }
    }
}
