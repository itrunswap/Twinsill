package dev.nexdesk.nexdesk_desktop

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.net.http.SslError
import android.view.Gravity
import android.view.View
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.SslErrorHandler
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.net.URI

class MainActivity : FlutterActivity() {
    private var chooser: ValueCallback<Array<Uri>>? = null
    private var saving: ((Uri?) -> Unit)? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val profile = getSharedPreferences("nexdesk_mobile", Context.MODE_PRIVATE)
        MethodChannel(messenger, "dev.nexdesk/mobile_profile").setMethodCallHandler { call, reply ->
            when (call.method) {
                "getDirectory" -> reply.success(profile.getString("directory", null))
                "saveDirectory" -> {
                    val origin = (call.arguments as? String)?.let(::directoryOrigin)
                    if (origin == null) reply.error("origin", "Invalid HTTPS origin.", null)
                    else {
                        profile.edit().putString("directory", origin.toString()).apply()
                        reply.success(null)
                    }
                }
                else -> reply.notImplemented()
            }
        }
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "dev.nexdesk/mobile_web",
            object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                override fun create(context: Context, id: Int, args: Any?): PlatformView {
                    val origin = ((args as? Map<*, *>)?.get("origin") as? String)
                        ?.let(::directoryOrigin)
                    return ControllerView(context, messenger, id, origin, ::chooseFile, ::saveDocument)
                }
            },
        )
    }

    @Suppress("DEPRECATION")
    private fun chooseFile(callback: ValueCallback<Array<Uri>>, intent: Intent): Boolean {
        if (chooser != null || saving != null) {
            callback.onReceiveValue(null)
            return true
        }
        chooser = callback
        return try {
            startActivityForResult(intent, FILE_PICKER)
            true
        } catch (_: android.content.ActivityNotFoundException) {
            chooser = null
            callback.onReceiveValue(null)
            true
        }
    }

    @Suppress("DEPRECATION")
    private fun saveDocument(name: String, receive: (Uri?) -> Unit) {
        if (saving != null || chooser != null || isFinishing || isDestroyed) {
            receive(null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("application/octet-stream")
            .putExtra(Intent.EXTRA_TITLE, name)
        saving = receive
        try {
            startActivityForResult(intent, SAVE_DOCUMENT)
        } catch (_: android.content.ActivityNotFoundException) {
            saving = null
            receive(null)
        }
    }

    @Deprecated("The WebView file chooser returns an activity result.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == SAVE_DOCUMENT) {
            val receive = saving
            saving = null
            receive?.invoke(data?.data?.takeIf {
                resultCode == Activity.RESULT_OK && it.scheme == "content"
            })
            return
        }
        if (requestCode != FILE_PICKER) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        // The system picker returns ClipData rather than Intent.data when
        // multiple files are selected. Reject the entire choice on an invalid URI.
        val files = if (resultCode == Activity.RESULT_OK) runCatching {
            val clip = data?.clipData
            val selected = if (clip == null) {
                WebChromeClient.FileChooserParams.parseResult(resultCode, data)
            } else {
                Array(clip.itemCount) { requireNotNull(clip.getItemAt(it).uri) }
            }
            selected?.takeIf { choices -> choices.isNotEmpty() && choices.all { uri ->
                uri.scheme == "content" && !uri.authority.isNullOrBlank()
            } }
        }.getOrNull() else null
        val callback = chooser
        chooser = null
        callback?.onReceiveValue(files)
    }

    override fun onDestroy() {
        saving?.invoke(null)
        saving = null
        chooser?.onReceiveValue(null)
        chooser = null
        super.onDestroy()
    }

    private companion object {
        const val FILE_PICKER = 1407
        const val SAVE_DOCUMENT = 1408
    }
}

private fun httpsUrl(value: String): URI? = runCatching { URI(value) }.getOrNull()?.takeIf {
    it.scheme == "https" && it.host != null && it.rawUserInfo == null &&
        (it.port == -1 || it.port in 1..65535)
}

private fun directoryOrigin(value: String): URI? {
    val url = httpsUrl(value) ?: return null
    if (url.rawPath !in listOf("", "/") || url.rawQuery != null || url.rawFragment != null) {
        return null
    }
    val port = if (url.port == 443) -1 else url.port
    return URI("https", null, url.host, port, null, null, null)
}

private fun sameOrigin(origin: URI?, candidate: String?): Boolean {
    val url = candidate?.let(::httpsUrl) ?: return false
    return origin != null && origin.host.equals(url.host, ignoreCase = true) &&
        (if (origin.port == -1) 443 else origin.port) ==
        (if (url.port == -1) 443 else url.port)
}

private class ControllerView(
    context: Context,
    messenger: BinaryMessenger,
    id: Int,
    private val origin: URI?,
    private val chooseFile: (ValueCallback<Array<Uri>>, Intent) -> Boolean,
    private val saveDocument: (String, (Uri?) -> Unit) -> Unit,
) : PlatformView {
    private val panel = object : FrameLayout(context) {
        override fun onConfigurationChanged(newConfig: Configuration) {
            super.onConfigurationChanged(newConfig)
            applyPalette(newConfig)
        }
    }
    private val errorPanel = LinearLayout(context)
    private val message = TextView(context)
    private val retry = Button(context, null, android.R.attr.borderlessButtonStyle)
    private val events = MethodChannel(messenger, "dev.nexdesk/mobile_web/$id")
    private var web: WebView? = null
    private var pageId = 0L
    private var export: DocumentExport? = null
    private var foreground = true
    private var observingLoad = false
    private var loadProgress: Int? = null

    init {
        errorPanel.orientation = LinearLayout.VERTICAL
        errorPanel.gravity = Gravity.CENTER
        val inset = (24 * context.resources.displayMetrics.density).toInt()
        errorPanel.setPadding(inset, inset, inset, inset)
        errorPanel.visibility = View.GONE
        message.gravity = Gravity.CENTER
        message.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        errorPanel.addView(message, LinearLayout.LayoutParams(-1, -2))
        retry.text = "重试"
        retry.visibility = if (origin == null) View.GONE else View.VISIBLE
        retry.setOnClickListener { loadEntry() }
        errorPanel.addView(retry, LinearLayout.LayoutParams(-2, -2))
        panel.addView(errorPanel, FrameLayout.LayoutParams(-1, -1))
        applyPalette(context.resources.configuration)

        events.setMethodCallHandler { call, reply ->
            when (call.method) {
                "foreground" -> {
                    foreground = call.arguments == true
                    notifyActivity()
                    reply.success(null)
                }
                "observeLoad" -> {
                    observingLoad = true
                    events.invokeMethod("loadProgress", loadProgress)
                    reply.success(null)
                }
                else -> reply.notImplemented()
            }
        }
        loadEntry()
    }

    private fun loadEntry() {
        val directory = origin
        if (directory == null) {
            showError("目录地址无效。")
            return
        }
        releaseWeb()
        val view = WebView(panel.context)
        web = view
        configure(view)
        applyPalette(panel.resources.configuration)
        panel.addView(view, 0, FrameLayout.LayoutParams(-1, -1))
        errorPanel.visibility = View.GONE
        setProgress(0)
        view.loadUrl("$directory/?client=mobile")
    }

    private fun configure(view: WebView) {
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.settings.allowFileAccess = false
        view.settings.allowContentAccess = false
        view.settings.javaScriptCanOpenWindowsAutomatically = false
        view.settings.mediaPlaybackRequiresUserGesture = false
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val blocked = !sameOrigin(origin, request.url.toString())
                if (blocked && request.isForMainFrame && view === web) {
                    setProgress(null)
                }
                return blocked
            }

            override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                if (view === web) {
                    pageId++
                    export?.close()
                    export = null
                }
                if (view === web && sameOrigin(origin, url) && errorPanel.visibility == View.GONE) {
                    setProgress(0)
                }
            }

            override fun onPageFinished(view: WebView, url: String?) {
                if (view === web && sameOrigin(origin, url) && errorPanel.visibility == View.GONE) {
                    if (origin != null && export == null && sameOrigin(origin, view.url)) {
                        export = DocumentExport(view, origin, saveDocument)
                    }
                    setProgress(null)
                    notifyActivity()
                }
            }

            override fun onReceivedError(
                view: WebView,
                request: WebResourceRequest,
                error: WebResourceError,
            ) {
                if (view === web && request.isForMainFrame) {
                    showError("无法访问目录服务。请检查地址和网络。")
                }
            }

            override fun onReceivedHttpError(
                view: WebView,
                request: WebResourceRequest,
                errorResponse: WebResourceResponse,
            ) {
                if (view === web && request.isForMainFrame) {
                    showError("目录服务返回错误（HTTP ${errorResponse.statusCode}）。")
                }
            }

            override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: SslError) {
                handler.cancel()
                if (view === web && sameOrigin(origin, error.url)) {
                    showError("目录证书未受信任。请核对域名和设备的证书设置。")
                }
            }

            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                if (view === web) {
                    releaseWeb(stop = false)
                    showError("页面已停止运行，请重试。")
                }
                return true
            }
        }
        view.webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView, newProgress: Int) {
                if (view === web && loadProgress != null) {
                    setProgress(newProgress.coerceIn(0, 99))
                }
            }

            override fun onPermissionRequest(request: PermissionRequest) {
                request.deny()
            }

            override fun onShowFileChooser(
                view: WebView,
                callback: ValueCallback<Array<Uri>>,
                parameters: FileChooserParams,
            ): Boolean {
                if (view !== web || !sameOrigin(origin, view.url)) return false
                val intent = parameters.createIntent()
                if (parameters.mode == FileChooserParams.MODE_OPEN_MULTIPLE) {
                    intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                }
                val page = pageId
                return chooseFile(ValueCallback { uris ->
                    val current = view === web && page == pageId &&
                        errorPanel.visibility == View.GONE && sameOrigin(origin, view.url)
                    callback.onReceiveValue(if (current) uris else null)
                }, intent)
            }
        }
    }

    private fun applyPalette(configuration: Configuration) {
        val dark = (configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val canvas = if (dark) Color.rgb(18, 22, 32) else Color.rgb(243, 245, 250)
        panel.setBackgroundColor(canvas)
        web?.setBackgroundColor(canvas)
        message.setTextColor(if (dark) Color.rgb(237, 241, 250) else Color.rgb(22, 27, 41))
        retry.setTextColor(if (dark) Color.rgb(157, 179, 255) else Color.rgb(41, 78, 216))
    }

    private fun notifyActivity() {
        val event = if (foreground) "nexdesk:resume" else "nexdesk:suspend"
        web?.evaluateJavascript("window.dispatchEvent(new Event('$event'));", null)
    }

    private fun setProgress(value: Int?) {
        if (loadProgress == value) return
        loadProgress = value
        if (observingLoad) events.invokeMethod("loadProgress", value)
    }

    private fun showError(text: String) {
        export?.close()
        export = null
        setProgress(null)
        web?.visibility = View.INVISIBLE
        message.text = text
        errorPanel.visibility = View.VISIBLE
    }

    private fun releaseWeb(stop: Boolean = true) {
        export?.close()
        export = null
        val view = web ?: return
        web = null
        if (stop) view.stopLoading()
        panel.removeView(view)
        view.destroy()
    }

    override fun getView(): View = panel

    override fun dispose() {
        events.setMethodCallHandler(null)
        observingLoad = false
        releaseWeb()
    }
}
