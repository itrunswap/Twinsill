package dev.nexdesk.nexdesk_desktop

import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.webkit.WebMessage
import android.webkit.WebMessagePort
import android.webkit.WebView
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.URI
import java.util.concurrent.Executors

// One port per page, delivered only to the configured HTTPS top-level origin.
// Javascript supplies no URI and has no ability to read from the device. The
// system document picker is the sole source of write destinations.
internal class DocumentExport(
    view: WebView,
    origin: URI,
    private val picker: (String, (Uri?) -> Unit) -> Unit,
) {
    private val context = view.context.applicationContext
    private val queue = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val port: WebMessagePort
    private var busy = false
    @Volatile private var closed = false

    // Accessed serially on queue, never on WebView's UI thread.
    private var part: File? = null
    private var output: FileOutputStream? = null
    private var name = ""
    private var remaining = 0L

    init {
        val pair = view.createWebMessageChannel()
        port = pair[0]
        port.setWebMessageCallback(object : WebMessagePort.WebMessageCallback() {
            override fun onMessage(source: WebMessagePort, message: WebMessage) {
                if (closed) return
                val data = runCatching { message.data }.getOrNull()
                if (busy || data == null || data.length > 66_000) {
                    close()
                    return
                }
                busy = true
                queue.execute {
                    try {
                        accept(JSONObject(data))
                    } catch (_: Exception) {
                        discard()
                        reply("failed")
                    }
                }
            }
        })
        view.postWebMessage(
            WebMessage("twinsill.save.v1", arrayOf(pair[1])),
            Uri.parse(origin.toString()),
        )
    }

    private fun accept(request: JSONObject) {
        when {
            request.has("start") -> {
                discard()
                val filename = request.getString("start")
                require(filename.isNotBlank() && filename != "." && filename != "..")
                require(filename.toByteArray().size <= 255 && filename.none {
                    it == '/' || it == '\\' || it.isISOControl() ||
                        it in '\u202A'..'\u202E' || it in '\u2066'..'\u2069'
                })
                remaining = request.getLong("size")
                require(remaining in 0L..(64L * 1024 * 1024))
                name = filename
                val file = File.createTempFile("twinsill-save-", ".part", context.cacheDir)
                part = file
                output = file.outputStream()
            }
            request.has("chunk") -> {
                val bytes = Base64.decode(request.getString("chunk"), Base64.NO_WRAP)
                require(bytes.isNotEmpty() && bytes.size <= 48 * 1024 && bytes.size <= remaining)
                requireNotNull(output).write(bytes)
                remaining -= bytes.size
            }
            request.optBoolean("finish") -> {
                require(remaining == 0L)
                requireNotNull(output).close()
                output = null
                val source = requireNotNull(part)
                val title = name
                main.post {
                    if (closed) return@post
                    picker(title) { uri ->
                        if (!closed) queue.execute {
                            val status = try {
                                if (uri == null) {
                                    "canceled"
                                } else {
                                    require(uri.scheme == "content")
                                    val resolver = context.contentResolver
                                    requireNotNull(resolver.openOutputStream(uri, "w")).use { target ->
                                        source.inputStream().use { it.copyTo(target) }
                                    }
                                    "ok"
                                }
                            } catch (_: Exception) {
                                "failed"
                            } finally {
                                discard()
                            }
                            reply(status)
                        }
                    }
                }
                return
            }
            request.optBoolean("cancel") -> discard()
            else -> throw IllegalArgumentException()
        }
        reply("ok")
    }

    private fun discard() {
        runCatching { output?.close() }
        output = null
        part?.delete()
        part = null
        name = ""
        remaining = 0
    }

    private fun reply(status: String) {
        main.post {
            if (!closed) {
                busy = false
                runCatching { port.postMessage(WebMessage(status)) }.onFailure { close() }
            }
        }
    }

    fun close() {
        if (closed) return
        closed = true
        port.close()
        queue.execute { discard() }
        queue.shutdown()
    }
}
