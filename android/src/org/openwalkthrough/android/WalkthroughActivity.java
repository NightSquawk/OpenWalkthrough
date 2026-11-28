package org.openwalkthrough.android;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.Intent;
import android.content.res.AssetManager;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import android.text.InputType;
import android.util.Base64;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.webkit.CookieManager;
import android.webkit.JsPromptResult;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;
import org.json.JSONObject;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.URLConnection;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** Only bundled HTML and scripts run. Switching servers replaces the entire WebView. */
public final class WalkthroughActivity extends Activity {
    private static final int CHOOSE = 1, CAMERA = 2, SAVE = 3;
    private static final int CHUNK = 96 * 1024;
    private static final long MAX_SAVE = 512L * 1024 * 1024;
    private static final String CSP = "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; " +
        "style-src 'self' 'unsafe-inline'; font-src 'self' data:; img-src 'self' blob: data:; " +
        "connect-src 'self' blob: data:; worker-src 'self' blob:; media-src 'self' blob:; " +
        "frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'";
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable saveTimeout = () -> finishSave("File export timed out");
    private final java.util.concurrent.ExecutorService writer = java.util.concurrent.Executors.newSingleThreadExecutor();
    private WebView web;
    private LinearLayout root;
    private TextView libraryLabel;
    private ViewerOrigin origin;
    private ValueCallback<Uri[]> filesRequested;
    private Uri cameraPhoto;
    private static final class Export {
        final long length;
        long offset;
        OutputStream stream;
        boolean waiting;
        Export(long length) { this.length = length; }
    }
    private Export export;
    private String saveHook;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.rgb(23, 37, 35));
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((v, i) -> {
                android.graphics.Insets b = i.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                v.setPadding(b.left, b.top, b.right, b.bottom); return i;
            });
        }
        LinearLayout header = new LinearLayout(this);
        header.setGravity(Gravity.CENTER_VERTICAL);
        header.setPadding(dp(14), 0, dp(6), 0);
        libraryLabel = new TextView(this);
        libraryLabel.setTextColor(Color.WHITE);
        libraryLabel.setSingleLine(true);
        libraryLabel.setEllipsize(android.text.TextUtils.TruncateAt.END);
        header.addView(libraryLabel, new LinearLayout.LayoutParams(0, -2, 1));
        Button server = new Button(this, null, android.R.attr.borderlessButtonStyle);
        server.setText("Server"); server.setAllCaps(false); server.setTextColor(Color.rgb(144, 230, 202));
        server.setContentDescription("Choose library server"); server.setOnClickListener(v -> serverDialog(null));
        header.addView(server);
        root.addView(header, -1, dp(48));
        setContentView(root);
        try (InputStream input = getAssets().open("native-save.js")) {
            ByteArrayOutputStream output = new ByteArrayOutputStream(); byte[] buf = new byte[4096]; int n;
            while ((n = input.read(buf)) != -1) output.write(buf, 0, n);
            saveHook = output.toString("UTF-8");
        } catch (IOException e) { throw new IllegalStateException("Missing Android viewer support", e); }
        String last = getPreferences(MODE_PRIVATE).getString("origin", ViewerOrigin.OFFLINE);
        try { openLibrary(ViewerOrigin.parse(last)); } catch (IllegalArgumentException e) { openLibrary(ViewerOrigin.parse(ViewerOrigin.OFFLINE)); }
    }

    private void serverDialog(String suggested) {
        EditText address = new EditText(this); address.setSingleLine(true);
        address.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        address.setHint("https://walkthrough.example");
        if (suggested != null) address.setText(suggested);
        else if (!offline()) address.setText(origin.url.toString());
        LinearLayout field = new LinearLayout(this); field.setPadding(dp(24), dp(4), dp(24), 0); field.addView(address, -1, -2);
        AlertDialog dialog = new AlertDialog.Builder(this).setTitle("Library server").setMessage("Use your server’s HTTPS address. Switching libraries closes the current workspace.")
            .setView(field).setPositiveButton("Connect", null).setNeutralButton("Local files", (d,w) -> switchTo(ViewerOrigin.parse(ViewerOrigin.OFFLINE)))
            .setNegativeButton("Cancel", null).create();
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            try { ViewerOrigin next = ViewerOrigin.parse(address.getText().toString()); dialog.dismiss(); switchTo(next); }
            catch (IllegalArgumentException e) { address.setError("Enter an HTTPS origin without a path or password"); }
        })); dialog.show();
    }

    private void switchTo(ViewerOrigin next) {
        getPreferences(MODE_PRIVATE).edit().putString("origin", next.url.toString()).apply(); openLibrary(next);
    }
    private boolean offline() { return origin.url.toString().equals(ViewerOrigin.OFFLINE); }
    private int dp(int value) { return Math.round(value * getResources().getDisplayMetrics().density); }
    private void message(String text) { Toast.makeText(this, text, Toast.LENGTH_LONG).show(); }

    private void openLibrary(ViewerOrigin next) {
        closeWorkspace();
        origin = next;
        libraryLabel.setText(offline() ? "On this device" : next.url.getRawAuthority());
        web = new WebView(this);
        WebSettings settings = web.getSettings();
        settings.setJavaScriptEnabled(true); settings.setDomStorageEnabled(false);
        settings.setAllowFileAccess(false); settings.setAllowContentAccess(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setCacheMode(WebSettings.LOAD_NO_CACHE);
        settings.setJavaScriptCanOpenWindowsAutomatically(false);
        CookieManager.getInstance().setAcceptCookie(false);
        CookieManager.getInstance().setAcceptThirdPartyCookies(web, false);
        web.setWebViewClient(new LibraryClient(next)); web.setWebChromeClient(new Documents());
        root.addView(web, -1, -1);
        web.loadUrl(next.url + (offline() ? "/" : "/?workspace=shared"));
    }

    private final class LibraryClient extends WebViewClient {
        private final ViewerOrigin allowed;
        LibraryClient(ViewerOrigin allowed) { this.allowed = allowed; }
        @Override public boolean shouldOverrideUrlLoading(WebView v, WebResourceRequest r) {
            Uri uri = r.getUrl();
            if (!r.isForMainFrame()) return true;
            if (allowed.contains(uri.toString()) && "/".equals(uri.getPath())) return false;
            if (!allowed.contains(uri.toString())) {
                try {
                    // The shared viewer links to the server root with this one UI hint.
                    String query = uri.getEncodedQuery();
                    if (query != null && !"workspace=shared".equals(query)) return true;
                    String candidate = ViewerOrigin.parse(uri.buildUpon().clearQuery().build().toString()).url.toString();
                    v.post(() -> { if (v == web) serverDialog(candidate); });
                }
                catch (IllegalArgumentException ignored) { }
            }
            return true;
        }
        @Override public WebResourceResponse shouldInterceptRequest(WebView v, WebResourceRequest r) {
            Uri uri = r.getUrl(); String path = uri.getEncodedPath();
            if (!allowed.contains(uri.toString()) || path == null) return denied();
            if (!r.isForMainFrame() && path.startsWith("/api/v1/") && !allowed.url.toString().equals(ViewerOrigin.OFFLINE)) return null;
            if (!"GET".equals(r.getMethod()) || !ViewerOrigin.isAssetPath(path)) return denied();
            if (r.isForMainFrame() && !"/".equals(path)) return denied();
            String file = "/".equals(path) ? "index.html" : Uri.decode(path.substring(1));
            try {
                InputStream bytes = getAssets().open("viewer/" + file, AssetManager.ACCESS_STREAMING);
                Map<String,String> headers = new HashMap<>();
                headers.put("Content-Security-Policy", CSP); headers.put("X-Content-Type-Options", "nosniff");
                headers.put("Cache-Control", "no-store"); headers.put("Referrer-Policy", "no-referrer");
                return new WebResourceResponse(mime(file), "UTF-8", 200, "OK", headers, bytes);
            } catch (IOException e) { return denied(); }
        }
        @Override public void onPageFinished(WebView v, String url) {
            if (v == web && allowed.contains(url) && "/".equals(Uri.parse(url).getPath())) v.evaluateJavascript(saveHook, null);
        }
        @Override public void onReceivedError(WebView v, WebResourceRequest r, WebResourceError error) {
            if (r.isForMainFrame()) message("The viewer could not be opened");
        }
    }
    private static WebResourceResponse denied() {
        return new WebResourceResponse("text/plain", "UTF-8", 404, "Not found", Collections.emptyMap(), new ByteArrayInputStream(new byte[0]));
    }
    private static String mime(String file) {
        if (file.endsWith(".js") || file.endsWith(".mjs")) return "text/javascript";
        if (file.endsWith(".css")) return "text/css";
        if (file.endsWith(".wasm")) return "application/wasm";
        if (file.endsWith(".woff2")) return "font/woff2";
        if (file.endsWith(".svg")) return "image/svg+xml";
        String m = URLConnection.guessContentTypeFromName(file); return m == null ? "application/octet-stream" : m;
    }

    private final class Documents extends WebChromeClient {
        @Override public boolean onShowFileChooser(WebView v, ValueCallback<Uri[]> cb, FileChooserParams p) {
            if (v != web) { cb.onReceiveValue(null); return true; }
            completeChooser(null); filesRequested = cb;
            boolean multi = p.getMode() == FileChooserParams.MODE_OPEN_MULTIPLE;
            Intent pick = new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, multi);
            Intent camera = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
            if (camera.resolveActivity(getPackageManager()) == null) { startPicker(pick, CHOOSE); return true; }
            new AlertDialog.Builder(WalkthroughActivity.this).setTitle("Add files").setItems(new String[]{"Choose documents", "Take a reference photo"}, (d, i) -> {
                if (i == 0) startPicker(pick, CHOOSE);
                else {
                    try {
                        cameraPhoto = CaptureProvider.create(WalkthroughActivity.this);
                        camera.putExtra(MediaStore.EXTRA_OUTPUT, cameraPhoto);
                        camera.setClipData(ClipData.newRawUri("Reference photo", cameraPhoto));
                        camera.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_GRANT_WRITE_URI_PERMISSION);
                        startPicker(camera, CAMERA);
                    } catch (IOException e) { completeChooser(null); message("Could not prepare the camera"); }
                }
            }).setOnCancelListener(d -> completeChooser(null)).show();
            return true;
        }
        @Override public boolean onJsPrompt(WebView v, String url, String key, String data, JsPromptResult result) {
            if (v != web || !origin.contains(url) || !"/".equals(Uri.parse(url).getPath())) { result.cancel(); return true; }
            if ("openwalkthrough:save".equals(key) && export == null) {
                try {
                    JSONObject input = new JSONObject(data); long length = input.getLong("size");
                    String name = input.getString("name").replaceAll("[\\p{Cntrl}/\\\\]", "_");
                    if (name.isEmpty() || name.length() > 240 || name.equals(".") || name.equals("..")) name = "walkthrough-file";
                    if (length < 0 || length > MAX_SAVE) throw new IllegalArgumentException();
                    Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT).setType("application/octet-stream").addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE, name);
                    export = new Export(length); startActivityForResult(i, SAVE); result.confirm("ok"); return true;
                } catch (Exception e) { finishSave("Could not start export. Select a file under 512 MiB."); }
            } else if ("openwalkthrough:chunk".equals(key) && export != null && export.waiting) {
                acceptChunk(data);
            } else if ("openwalkthrough:read-error".equals(key) && export != null && export.waiting) finishSave("Could not read the selected file");
            result.cancel(); return true;
        }
    }

    private void startPicker(Intent intent, int request) {
        try { startActivityForResult(intent, request); }
        catch (ActivityNotFoundException | SecurityException e) { clearCamera(false); completeChooser(null); message("No app could open that picker"); }
    }
    @Override protected void onActivityResult(int request, int code, Intent data) {
        super.onActivityResult(request, code, data);
        if (request == SAVE) {
            Export active = export; Uri uri = data == null ? null : data.getData();
            if (active == null || code != RESULT_OK || !document(uri)) { finishSave(null); return; }
            writer.execute(() -> {
                try {
                    OutputStream out = getContentResolver().openOutputStream(uri, "wt");
                    if (out == null) throw new IOException();
                    main.post(() -> { if (active == export) { active.stream = out; nextChunk(active); }
                        else new Thread(() -> close(out), "walkthrough-close-export").start(); });
                } catch (Exception e) { main.post(() -> { if (active == export) finishSave("Could not open the destination"); }); }
            });
        } else if (request == CAMERA) {
            Uri photo = cameraPhoto;
            boolean ok = code == RESULT_OK && photo != null && CaptureProvider.file(this, photo).length() > 0;
            clearCamera(ok); completeChooser(ok ? new Uri[]{photo} : null);
        } else if (request == CHOOSE) {
            List<Uri> chosen = new ArrayList<>();
            if (code == RESULT_OK && data != null) {
                ClipData clip = data.getClipData();
                if (clip != null && clip.getItemCount() <= 128) {
                    for (int i = 0; i < clip.getItemCount(); i++) if (document(clip.getItemAt(i).getUri())) chosen.add(clip.getItemAt(i).getUri());
                } else if (clip == null && document(data.getData())) chosen.add(data.getData());
                else if (clip != null) message("Pick up to 128 files at a time");
            }
            completeChooser(chosen.isEmpty() ? null : chosen.toArray(new Uri[0]));
        }
    }
    // The system document picker may only return granted content from other providers.
    private boolean document(Uri uri) {
        return uri != null && "content".equals(uri.getScheme()) && uri.getAuthority() != null
            && !CaptureProvider.AUTHORITY.equals(uri.getAuthority()) && !uri.getAuthority().contains("@");
    }
    private void clearCamera(boolean keep) {
        if (cameraPhoto == null) return;
        revokeUriPermission(cameraPhoto, Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_GRANT_WRITE_URI_PERMISSION);
        if (!keep) CaptureProvider.file(this, cameraPhoto).delete();
        cameraPhoto = null;
    }
    private void completeChooser(Uri[] documents) {
        ValueCallback<Uri[]> cb = filesRequested; filesRequested = null;
        if (cb != null) cb.onReceiveValue(documents);
    }
    private void nextChunk(Export active) {
        if (active != export || web == null) return;
        if (active.offset == active.length) {
            main.removeCallbacks(saveTimeout);
            OutputStream out = active.stream;
            active.stream = null;
            writer.execute(() -> {
                try { out.close(); main.post(() -> { if (active == export) finishSave("File saved"); }); }
                catch (IOException e) { main.post(() -> { if (active == export) finishSave("Could not finish the export"); }); }
            });
            return;
        }
        int size = (int)Math.min(CHUNK, active.length - active.offset);
        main.removeCallbacks(saveTimeout); main.postDelayed(saveTimeout, 60000);
        active.waiting = true;
        web.evaluateJavascript("window.openWalkthroughReadChunk(" + active.offset + "," + size + ")", null);
    }
    private void acceptChunk(String text) {
        Export active = export; active.waiting = false;
        int size = (int)Math.min(CHUNK, active.length - active.offset);
        if (text == null || text.length() != 4 * ((size + 2) / 3)) { finishSave("Incomplete export"); return; }
        final byte[] bytes;
        try { bytes = Base64.decode(text, Base64.NO_WRAP); } catch (IllegalArgumentException e) { finishSave("Incomplete export"); return; }
        if (bytes.length != size) { finishSave("Incomplete export"); return; }
        OutputStream out = active.stream;
        writer.execute(() -> {
            try {
                out.write(bytes);
                if (active.offset + size == active.length) out.flush();
                main.post(() -> { if (active == export) { active.offset += size; nextChunk(active); } });
            } catch (Exception e) { main.post(() -> { if (active == export) finishSave("Export interrupted"); }); }
        });
    }
    private static void close(OutputStream out) { try { out.close(); } catch (IOException ignored) { } }
    private void finishSave(String notice) {
        main.removeCallbacks(saveTimeout);
        Export active = export; export = null;
        if (active != null && active.stream != null) { OutputStream out = active.stream; writer.execute(() -> close(out)); }
        if (active != null && web != null) web.evaluateJavascript("window.openWalkthroughSaveDone?.()", null);
        if (notice != null) message(notice);
    }
    private void closeWorkspace() {
        completeChooser(null); clearCamera(false); finishSave(null);
        if (web != null) { root.removeView(web); web.stopLoading(); web.destroy(); web = null; }
    }
    @Override protected void onDestroy() { closeWorkspace(); writer.shutdown(); super.onDestroy(); }
}
