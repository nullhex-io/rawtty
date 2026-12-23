package io.nullhex.rawtty

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.webkit.CookieManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.window.OnBackInvokedDispatcher
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat

/** Shows one page of a dev server on the host, through the tunnel on this phone's loopback. */
class HostPageActivity : Activity() {
    companion object {
        private const val EXTRA_URL = "url"

        // Called once, when the page closes. Its value: the app went to the background. An
        // activity result would arrive only when the user comes back.
        private var onClosed: ((Boolean) -> Unit)? = null

        fun open(context: Context, url: String, closed: (Boolean) -> Unit) {
            onClosed = closed
            context.startActivity(
                Intent(context, HostPageActivity::class.java).putExtra(EXTRA_URL, url),
            )
        }
    }

    private var web: WebView? = null
    private var port = -1
    private var reported = false

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val page = Uri.parse(intent.getStringExtra(EXTRA_URL).orEmpty())
        port = page.port
        if (onClosed == null || !isTunnelled(page)) {
            // Restored after the process ended: the tunnel is gone, the port may be another app's.
            close(leftApp = false)
            return
        }

        val view = WebView(this)
        web = view
        view.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            useWideViewPort = true
            loadWithOverviewMode = true
            builtInZoomControls = true
            displayZoomControls = false
        }
        // The base class shows JavaScript dialogs, and refuses permissions and file choosers.
        view.webChromeClient = WebChromeClient()
        view.webViewClient = PageClient()

        val root = FrameLayout(this)
        root.addView(view, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        setContentView(root)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val bars = insets.getInsets(
                WindowInsetsCompat.Type.systemBars() or
                    WindowInsetsCompat.Type.displayCutout() or
                    WindowInsetsCompat.Type.ime(),
            )
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            WindowInsetsCompat.CONSUMED
        }
        val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK ==
            Configuration.UI_MODE_NIGHT_YES
        WindowCompat.getInsetsController(window, root).apply {
            isAppearanceLightStatusBars = !night
            isAppearanceLightNavigationBars = !night
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            // From Android 16 the system no longer calls onBackPressed.
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT,
            ) { goBack() }
        }
        view.loadUrl(page.toString())
    }

    @Deprecated("Still called below Android 16")
    override fun onBackPressed() = goBack()

    private fun goBack() {
        val view = web
        if (view != null && view.canGoBack()) view.goBack() else close(leftApp = false)
    }

    /** Leaving the app ends the tunnel, so the page must not stay behind. */
    override fun onStop() {
        super.onStop()
        // Already finishing: another part of the app came to the front, as after a notification.
        if (!isChangingConfigurations) close(leftApp = !isFinishing)
    }

    private fun close(leftApp: Boolean) {
        // Once for each page: a late onStop of this one must not report the next one closed.
        if (!reported) {
            reported = true
            val closed = onClosed
            onClosed = null
            closed?.invoke(leftApp)
        }
        finish()
    }

    override fun onDestroy() {
        web?.let { view ->
            web = null
            CookieManager.getInstance().removeAllCookies(null)
            WebStorage.getInstance().deleteAllData()
            view.clearCache(true)
            (view.parent as? FrameLayout)?.removeView(view)
            view.destroy()
        }
        super.onDestroy()
    }

    private fun isTunnelled(uri: Uri): Boolean =
        uri.scheme == "http" &&
            (uri.host == "localhost" || uri.host == "127.0.0.1") &&
            uri.port == port && port >= 1024

    private inner class PageClient : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            val uri = request.url
            if (isTunnelled(uri)) return false
            val onTheWeb = uri.scheme == "http" || uri.scheme == "https"
            // An embedded frame of another site stays in the page.
            if (onTheWeb && !request.isForMainFrame) return false
            if (onTheWeb) MainActivity.openInBrowser(this@HostPageActivity, uri)
            return true
        }

        /** A form posted to another site does not reach shouldOverrideUrlLoading. */
        override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
            if (!isTunnelled(Uri.parse(url))) view.stopLoading()
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            // The default ends the whole app.
            close(leftApp = false)
            return true
        }
    }
}
