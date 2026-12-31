package de.kontor.hypno;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.Color;
import android.graphics.Insets;
import android.os.Build;
import android.os.Bundle;
import android.view.WindowInsets;
import android.widget.FrameLayout;
import android.view.inputmethod.InputMethodManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import androidx.webkit.WebViewAssetLoader;

/**
 * Shell around the Hypno operator app: loads assets/web/hypno_web.html
 * through WebViewAssetLoader (https origin, so .wasm/.data load via fetch/XHR and
 * localStorage keeps server and token).  No fullscreen: with it Android
 * ignores adjustResize and the keyboard would cover the cursor line.
 */
public class MainActivity extends Activity {
    private static final String PAGE = "https://appassets.androidplatform.net/assets/web/hypno_web.html";
    private WebView web;
    /** Login link (hypno://login?...) from the QR code, until the page took it. */
    private volatile String pending = "";

    private static String linkOf(Intent intent) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction())) {
            return "";
        }
        Uri data = intent.getData();
        return data == null ? "" : data.toString();
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        final WebViewAssetLoader loader = new WebViewAssetLoader.Builder()
                .addPathHandler("/assets/", new WebViewAssetLoader.AssetsPathHandler(this))
                .build();
        web = new WebView(this);
        WebSettings settings = web.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setMediaPlaybackRequiresUserGesture(false);
        settings.setAllowFileAccess(false);
        web.setWebViewClient(new WebViewClient() {
            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                return loader.shouldInterceptRequest(request.getUrl());
            }
        });
        web.setFocusable(true);
        web.setFocusableInTouchMode(true);
        web.addJavascriptInterface(new Keyboard(), "AndroidKeyboard");
        // Android 15 draws apps under the status and navigation bars and no
        // longer shrinks them for the keyboard (edge-to-edge): the frame
        // keeps the WebView clear of bars and keyboard (seen on the phone:
        // the top bar sat under the status bar).
        FrameLayout frame = new FrameLayout(this);
        frame.setBackgroundColor(Color.rgb(14, 16, 20));
        frame.addView(web, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            frame.setOnApplyWindowInsetsListener((view, insets) -> {
                Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                Insets keys = insets.getInsets(WindowInsets.Type.ime());
                view.setPadding(bars.left, bars.top, bars.right, Math.max(bars.bottom, keys.bottom));
                return WindowInsets.CONSUMED;
            });
        }
        setContentView(frame);
        pending = linkOf(getIntent());
        if (savedInstanceState == null || !pending.isEmpty()) {
            web.loadUrl(PAGE);
        } else {
            web.restoreState(savedInstanceState);
        }
    }

    /**
     * Bridge for web/shell.html: the WASM app focuses its hidden
     * input field from the frame loop, not from a touch; the WebView then
     * shows no keyboard.  The page therefore calls show()/hide(), and
     * clipboard() delivers the text for pasting (long press), e.g. the
     * token.
     */
    private class Keyboard {
        @JavascriptInterface
        public void show() {
            runOnUiThread(() -> {
                web.requestFocus();
                InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null) {
                    imm.showSoftInput(web, InputMethodManager.SHOW_IMPLICIT);
                }
            });
        }

        @JavascriptInterface
        public void hide() {
            runOnUiThread(() -> {
                InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null) {
                    imm.hideSoftInputFromWindow(web.getWindowToken(), 0);
                }
            });
        }

        /** The login link once; later calls give "". */
        @JavascriptInterface
        public String link() {
            String out = pending;
            pending = "";
            return out;
        }

        @JavascriptInterface
        public String clipboard() {
            ClipboardManager clip = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (clip == null || !clip.hasPrimaryClip()) {
                return "";
            }
            ClipData data = clip.getPrimaryClip();
            if (data == null || data.getItemCount() == 0) {
                return "";
            }
            CharSequence text = data.getItemAt(0).coerceToText(MainActivity.this);
            return text == null ? "" : text.toString();
        }
    }

    /** A scanned link while the app runs: the page starts again and takes it. */
    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String link = linkOf(intent);
        if (!link.isEmpty()) {
            pending = link;
            web.loadUrl(PAGE);
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        web.saveState(outState);
    }

    @Override
    protected void onPause() {
        super.onPause();
        web.onPause();
    }

    @Override
    protected void onResume() {
        super.onResume();
        web.onResume();
    }
}
