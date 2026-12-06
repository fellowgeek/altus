package cloud.altus.android;

import android.app.*;
import android.content.*;
import android.content.res.Configuration;
import android.graphics.*;
import android.net.Uri;
import android.os.*;
import android.provider.MediaStore;
import android.util.Base64;
import android.view.*;
import android.webkit.*;
import android.widget.*;
import androidx.core.content.FileProvider;
import androidx.core.view.*;
import androidx.webkit.*;
import com.google.mlkit.vision.documentscanner.*;
import okhttp3.Response;
import org.json.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.*;
import java.util.concurrent.*;
import static cloud.altus.android.FilesLocal.*;

public final class MainActivity extends androidx.fragment.app.FragmentActivity implements Library.Events {
    private static final String ORIGIN = "https://appassets.androidplatform.net";
    private static final String HOME = ORIGIN + "/assets/index.html";
    private static final int PICK = 1, PHOTO = 2, SCAN = 3;
    private WebView web;
    private Library library;
    private AudioDock audio;
    private String destination;
    private int folder;
    private File cameraFile;
    private boolean closed;
    private boolean preparingScanner;
    private CompletableFuture<Boolean> localAccess;
    private boolean requestedLocal;
    private final androidx.activity.result.ActivityResultLauncher<String> localPermission = registerForActivityResult(
            new androidx.activity.result.contract.ActivityResultContracts.RequestPermission(), granted -> {
                if (localAccess != null) localAccess.complete(granted);
            });

    private boolean canReachServer(String address, boolean connecting) throws Exception {
        if (Build.VERSION.SDK_INT < 37 || checkSelfPermission(android.Manifest.permission.ACCESS_LOCAL_NETWORK)
                == android.content.pm.PackageManager.PERMISSION_GRANTED) return true;
        String host = new java.net.URI(Cloud.address(address)).getHost();
        boolean local = host.endsWith(".local") || (!host.contains(".") && !host.contains(":"));
        if (!local) {
            try {
                for (java.net.InetAddress ip : java.net.InetAddress.getAllByName(host)) {
                    byte[] bytes = ip.getAddress();
                    if (ip.isSiteLocalAddress() || ip.isLinkLocalAddress() || (bytes.length == 16 && (bytes[0] & 0xfe) == 0xfc)) local = true;
                }
            } catch (java.net.UnknownHostException ignored) { }
        }
        if (!local) return true;
        return requestLocalAccess(connecting);
    }

    private boolean requestLocalAccess(boolean interactive) throws Exception {
        if (Build.VERSION.SDK_INT < 37 || checkSelfPermission(android.Manifest.permission.ACCESS_LOCAL_NETWORK)
                == android.content.pm.PackageManager.PERMISSION_GRANTED) return true;
        CompletableFuture<Boolean> answer = ui(() -> {
            if (localAccess != null && !localAccess.isDone()) return localAccess;
            if (requestedLocal && !interactive) return CompletableFuture.completedFuture(false);
            requestedLocal = true;
            localAccess = new CompletableFuture<>();
            localPermission.launch(android.Manifest.permission.ACCESS_LOCAL_NETWORK);
            return localAccess;
        });
        return answer.get();
    }

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        try {
            library = Library.get(this);
            library.events = this;
            audio = new AudioDock(this, library);
            if (saved != null) {
                destination = saved.getString("destination");
                folder = saved.getInt("folder");
                String camera = saved.getString("camera");
                if (camera != null) cameraFile = new File(getCacheDir(), "camera/" + name(camera));
            }
            createBrowser();
            getOnBackPressedDispatcher().addCallback(this, new androidx.activity.OnBackPressedCallback(true) {
                @Override public void handleOnBackPressed() {
                    web.evaluateJavascript("window.altusAndroidBack?.() === true", value -> {
                        if (!"true".equals(value)) finishAfterTransition();
                    });
                }
            });
            if (saved == null) acceptShare(getIntent());
        } catch (Exception e) {
            new AlertDialog.Builder(this).setTitle("Could not open Altus").setMessage(message(e))
                    .setPositiveButton("Close", (d,w) -> finish()).setOnCancelListener(d -> finish()).show();
        }
    }

    private void createBrowser() throws IOException {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER))
            throw new IOException("Update Android System WebView or Chrome and open Altus again.");
        FrameLayout frame = new FrameLayout(this);
        web = new WebView(this);
        frame.addView(web);
        setContentView(frame);
        WindowCompat.setDecorFitsSystemWindows(getWindow(), false);
        ViewCompat.setOnApplyWindowInsetsListener(frame, (view, insets) -> {
            androidx.core.graphics.Insets pad = insets.getInsets(WindowInsetsCompat.Type.systemBars() | WindowInsetsCompat.Type.displayCutout() | WindowInsetsCompat.Type.ime());
            view.setPadding(pad.left, pad.top, pad.right, pad.bottom);
            return WindowInsetsCompat.CONSUMED;
        });
        applyAppearance();
        WebSettings settings = web.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setAllowContentAccess(false);
        settings.setAllowFileAccess(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setSupportMultipleWindows(false);
        WebView.setWebContentsDebuggingEnabled(BuildConfig.DEBUG);
        WebViewAssetLoader loader = new WebViewAssetLoader.Builder()
                .addPathHandler("/assets/", new WebViewAssetLoader.AssetsPathHandler(this)).build();
        web.setWebViewClient(new WebViewClient() {
            @Override public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                WebResourceResponse asset = loader.shouldInterceptRequest(request.getUrl());
                if (asset != null) return asset;
                return new WebResourceResponse("text/plain", "UTF-8", 404, "Unavailable", Collections.emptyMap(), new ByteArrayInputStream(new byte[0]));
            }
            @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest req) {
                Uri uri = req.getUrl();
                if (HOME.equals(uri.buildUpon().fragment(null).build().toString()) && req.isForMainFrame()) return false;
                if (req.hasGesture() && req.isForMainFrame() && "https".equals(uri.getScheme())) {
                    try { startActivity(new Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)); }
                    catch (ActivityNotFoundException e) { notice("Install a browser to open this link."); }
                }
                return true;
            }
        });
        WebViewCompat.addWebMessageListener(web, "AltusAndroid", Collections.singleton(ORIGIN),
                (view, msg, origin, main, reply) -> {
                    if (main && ORIGIN.equals(origin.toString())) dispatch(msg.getData());
                });
        web.loadUrl(HOME);
    }

    private void applyAppearance() {
        boolean light = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) != Configuration.UI_MODE_NIGHT_YES;
        WindowInsetsControllerCompat bars = WindowCompat.getInsetsController(getWindow(), web);
        bars.setAppearanceLightStatusBars(light);
        bars.setAppearanceLightNavigationBars(light);
        ((View) web.getParent()).setBackgroundColor(light ? 0xffe8eff9 : 0xff10151e);
    }

    @Override public void onConfigurationChanged(Configuration config) { super.onConfigurationChanged(config); if (web != null) applyAppearance(); }

    private static String message(Exception e) {
        Throwable cause = e instanceof ExecutionException && e.getCause() != null ? e.getCause() : e;
        String text = cause.getLocalizedMessage();
        return text == null || text.trim().isEmpty() ? "Altus could not complete this action." : text;
    }

    private <T> T ui(Callable<T> task) throws Exception {
        FutureTask<T> future = new FutureTask<>(() -> {
            if (closed || isFinishing()) throw new IOException("Altus is closing.");
            return task.call();
        });
        runOnUiThread(future);
        return future.get();
    }

    private void dispatch(String wire) {
        try {
            JSONObject msg = new JSONObject(wire);
            String id = UUID.fromString(msg.getString("id")).toString();
            String action = msg.getString("action");
            JSONObject args = msg.getJSONObject("payload");
            Cloud cloud = library.account;
            if ("cancelUpload".equals(action)) {
                library.inbox.cancel(args.getString("id"));
                reply(id, new JSONObject(), "");
                return;
            }
            if ("audio".equals(action) && !"cast".equals(args.optString("command"))) {
                // Web messages arrive on the UI thread in order. Only file preparation goes to the worker pool.
                try { reply(id, audio.command(cloud, args), ""); }
                catch (Exception e) { reply(id, new JSONObject(), message(e)); }
                return;
            }
            Executor pool = Arrays.asList("api", "connect", "disconnect", "state").contains(action) ? library.requests : library.files;
            pool.execute(() -> {
                try {
                    JSONObject result = handle(cloud, action, args);
                    if (!action.equals("api") && !action.equals("connect") && !action.equals("disconnect")) cloud.active();
                    reply(id, result, "");
                } catch (Exception e) {
                    if (e instanceof Cloud.Rejected && cloud.user != null) {
                        try { library.rejected(cloud); } catch (Exception ignored) { }
                    }
                    if (Arrays.asList("preview", "export", "exportMany", "upload").contains(action)) library.log(cloud, action, message(e));
                    reply(id, new JSONObject(), message(e));
                }
            });
        } catch (Exception ignored) { }
    }

    private JSONObject handle(Cloud cloud, String action, JSONObject args) throws Exception {
        cloud.active();
        switch (action) {
            case "state": return json("server", cloud.server);
            case "disconnect":
                library.logout(cloud, "");
                ui(() -> { audio.stop(); return null; });
                break;
            case "connect":
                String address = args.getString("address");
                if (!canReachServer(address, true)) throw new IOException("Allow Nearby devices in Android Settings to reach this local server.");
                library.connect(cloud, address);
                break;
            case "api":
                if (cloud.user != null && args.optString("path").equals(Cloud.API + "auth/me") && !canReachServer(cloud.server, false))
                    return json("user", cloud.user, "offline", library.favorites(cloud).snapshot());
                JSONObject result = library.api(cloud, args);
                if (cloud.retired) ui(() -> { audio.stop(); return null; });
                return result;
            case "matchIcon": break;
            case "transferInfo": return json("logs", library.logs(cloud), "pending", library.favorites(cloud).pending());
            case "clearLogs": library.clearLogs(cloud); break;
            case "retryFavorites": library.schedule(cloud, false); break;
            case "availability":
                JSONObject states = new JSONObject();
                JSONArray ids = args.getJSONArray("ids");
                for (int i = 0; i < ids.length(); i++) states.put(ids.getString(i), library.favorites(cloud).status(ids.getLong(i)));
                return states;
            case "inbox": return json("items", cloud.user == null ? new JSONArray() : library.inbox.list(cloud));
            case "upload":
                String id = args.getString("id");
                library.inbox.upload(id, args.getInt("folder"), cloud, progress -> library.emit(cloud, "uploadProgress", id, progress));
                library.schedule(cloud, false);
                break;
            case "pickFiles": case "takePhoto": case "scanDocument":
                ui(() -> { launchPicker(action, cloud, args.getInt("folder")); return null; });
                break;
            case "preview": case "export": case "exportMany":
                JSONArray rows = action.equals("exportMany") ? args.getJSONArray("files") : new JSONArray().put(args);
                ArrayList<Uri> uris = new ArrayList<>();
                List<File> prepared = new ArrayList<>();
                try {
                    for (int i = 0; i < rows.length(); i++) {
                        File file = library.export(cloud, rows.getJSONObject(i));
                        prepared.add(file);
                        uris.add(uri(file));
                    }
                    ui(() -> { cloud.active(); openFiles(uris, action.equals("preview")); return null; });
                } catch (Exception e) { for (File f : prepared) remove(f.getParentFile()); throw e; }
                break;
            case "readText":
                if (args.optLong("SIZE") > 5 * 1024 * 1024) throw new IOException("Text previews are limited to 5 MB.");
                File text = library.export(cloud, args);
                try {
                    if (text.length() > 5 * 1024 * 1024) throw new IOException("Text previews are limited to 5 MB.");
                    byte[] bytes = Files.readAllBytes(text.toPath());
                    boolean utf16 = bytes.length > 1 && ((bytes[0] == -1 && bytes[1] == -2) || (bytes[0] == -2 && bytes[1] == -1));
                    return json("text", new String(bytes, utf16 ? StandardCharsets.UTF_16 : StandardCharsets.UTF_8));
                } finally { remove(text.getParentFile()); }
            case "thumbnail": return thumbnail(cloud, args.getLong("id"), args.optBoolean("mp3Cover"));
            case "audio":
                if (!requestLocalAccess(true)) throw new IOException("Allow Nearby devices in Android Settings to find Cast devices.");
                return ui(() -> audio.command(cloud, args));
            default: throw new IOException("Unknown Android action.");
        }
        return new JSONObject();
    }

    private JSONObject thumbnail(Cloud cloud, long id, boolean mp3Cover) throws Exception {
        if (id <= 0 || cloud.user == null) throw new IOException("Select a file.");
        File cached = library.favorites(cloud).cached(id);
        Bitmap bitmap = null;
        if (cached != null && mp3Cover) {
            bitmap = Mp3Cover.fromFile(cached);
        } else if (cached != null) {
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inJustDecodeBounds = true;
            BitmapFactory.decodeFile(cached.getPath(), opts);
            opts.inJustDecodeBounds = false;
            opts.inSampleSize = 1;
            while (Math.max(opts.outWidth, opts.outHeight) / opts.inSampleSize > 640) opts.inSampleSize *= 2;
            bitmap = BitmapFactory.decodeFile(cached.getPath(), opts);
        } else {
            try (Response r = cloud.send(cloud.request(Cloud.API + "files/" + id + "/thumb").header("Accept", "image/*").build())) {
                if (mp3Cover) bitmap = Mp3Cover.fromThumbnail(r);
                else if (r.isSuccessful() && r.body() != null) bitmap = BitmapFactory.decodeStream(r.body().byteStream());
            }
        }
        if (bitmap == null) throw new IOException("Image preview unavailable.");
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try {
            if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 78, out)) throw new IOException("Image preview unavailable.");
        } finally { bitmap.recycle(); }
        return json("src", "data:image/jpeg;base64," + Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP));
    }

    private Uri uri(File file) { return FileProvider.getUriForFile(this, getPackageName() + ".files", file); }

    private void openFiles(ArrayList<Uri> uris, boolean preview) throws IOException {
        if (uris.isEmpty()) throw new IOException("Select a file first.");
        Uri first = uris.get(0);
        String type = getContentResolver().getType(first);
        Intent intent;
        if (preview) intent = new Intent(Intent.ACTION_VIEW).setDataAndType(first, type);
        else if (uris.size() == 1) intent = new Intent(Intent.ACTION_SEND).setType(type).putExtra(Intent.EXTRA_STREAM, first);
        else intent = new Intent(Intent.ACTION_SEND_MULTIPLE).setType("*/*").putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris);
        ClipData clip = ClipData.newRawUri("Altus", first);
        for (int i = 1; i < uris.size(); i++) clip.addItem(new ClipData.Item(uris.get(i)));
        intent.setClipData(clip);
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try { startActivity(preview ? intent : Intent.createChooser(intent, "Share from Altus")); }
        catch (ActivityNotFoundException e) { throw new IOException("Install an app that can open this file type, or use Share."); }
    }

    private void launchPicker(String action, Cloud cloud, int target) throws Exception {
        cloud.active();
        if (target < 0 || cloud.user == null || destination != null) throw new IOException("Open a folder and close any active picker first.");
        folder = target;
        destination = cloud.scope;
        try {
            if (action.equals("pickFiles")) {
                startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                        .setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), PICK);
            } else if (action.equals("takePhoto")) {
                cameraFile = File.createTempFile("Photo-", ".jpg", directory(new File(getCacheDir(), "camera")));
                Uri output = uri(cameraFile);
                Intent intent = new Intent(MediaStore.ACTION_IMAGE_CAPTURE).putExtra(MediaStore.EXTRA_OUTPUT, output);
                intent.setClipData(ClipData.newRawUri("Altus photo", output));
                intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_GRANT_WRITE_URI_PERMISSION);
                startActivityForResult(intent, PHOTO);
            } else {
                GmsDocumentScannerOptions options = new GmsDocumentScannerOptions.Builder()
                        .setGalleryImportAllowed(true).setResultFormats(GmsDocumentScannerOptions.RESULT_FORMAT_PDF)
                        .setScannerMode(GmsDocumentScannerOptions.SCANNER_MODE_FULL).build();
                preparingScanner = true;
                GmsDocumentScanning.getClient(options).getStartScanIntent(this)
                        .addOnSuccessListener(intent -> {
                            preparingScanner = false;
                            if (closed || isFinishing()) return;
                            try { cloud.active(); startIntentSenderForResult(intent, SCAN, null, 0, 0, 0); }
                            catch (Exception e) { destination = null; notice(message(e)); }
                        }).addOnFailureListener(e -> {
                            preparingScanner = false;
                            if (closed) return;
                            destination = null;
                            notice("Document scanning needs supported Google Play services. You can upload an existing PDF.");
                        });
            }
        } catch (Exception e) {
            destination = null;
            if (cameraFile != null) cameraFile.delete();
            cameraFile = null;
            throw e;
        }
    }

    @Override protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putString("destination", preparingScanner ? null : destination);
        out.putInt("folder", folder);
        if (cameraFile != null) out.putString("camera", cameraFile.getName());
    }

    @Override protected void onActivityResult(int code, int result, Intent data) {
        super.onActivityResult(code, result, data);
        if (code != PICK && code != PHOTO && code != SCAN) return;
        File photo = cameraFile;
        cameraFile = null;
        Cloud cloud = library.account;
        boolean valid = cloud.scope.equals(destination) && result == RESULT_OK;
        destination = null;
        if (!valid) { if (photo != null) photo.delete(); return; }
        List<Uri> items = new ArrayList<>();
        String filename = null;
        if (code == PHOTO && photo != null) {
            items.add(uri(photo));
            filename = "Photo-" + System.currentTimeMillis() + ".jpg";
        } else if (code == SCAN && data != null) {
            GmsDocumentScanningResult scan = GmsDocumentScanningResult.fromActivityResultIntent(data);
            if (scan != null && scan.getPdf() != null) {
                final int target = folder;
                library.files.execute(() -> {
                    try {
                        library.inbox.stageScan(scan.getPdf().getUri(), "Scan-" + System.currentTimeMillis() + ".pdf", cloud, target);
                        library.emit(cloud, "openInbox");
                    } catch (Exception e) { runOnUiThread(() -> notice(message(e))); }
                });
            }
            return;
        } else if (data != null) {
            if (data.getClipData() != null) for (int i = 0; i < data.getClipData().getItemCount(); i++) items.add(data.getClipData().getItemAt(i).getUri());
            else if (data.getData() != null) items.add(data.getData());
        }
        stage(items, filename, cloud, folder, photo);
    }

    private void stage(List<Uri> items, String label, Cloud cloud, Integer target, File photo) {
        library.files.execute(() -> {
            try {
                for (Uri item : items) {
                    if (item == null) continue;
                    cloud.active();
                    library.inbox.stage(item, label == null ? library.inbox.displayName(item) : label, cloud, target, photo != null);
                }
            } catch (Exception e) { runOnUiThread(() -> notice(message(e))); }
            finally { if (photo != null) photo.delete(); library.emit(cloud, "openInbox"); }
        });
    }

    @Override protected void onNewIntent(Intent intent) { super.onNewIntent(intent); setIntent(intent); acceptShare(intent); }

    private void acceptShare(Intent intent) {
        List<Uri> items = new ArrayList<>();
        if (Intent.ACTION_SEND.equals(intent.getAction())) {
            Object stream = intent.getParcelableExtra(Intent.EXTRA_STREAM);
            if (stream instanceof Uri) items.add((Uri) stream);
        } else if (Intent.ACTION_SEND_MULTIPLE.equals(intent.getAction())) {
            ArrayList<?> streams = intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
            if (streams != null) for (Object stream : streams) if (stream instanceof Uri) items.add((Uri) stream);
        } else return;
        setIntent(new Intent(Intent.ACTION_MAIN));
        if (items.isEmpty()) { notice("Share a file, photo or document with Altus."); return; }
        stage(items, null, library.account, null, null);
        Toast.makeText(this, "Choose a folder, then Upload shared files here.", Toast.LENGTH_LONG).show();
    }

    private void notice(String text) { Toast.makeText(this, text, Toast.LENGTH_LONG).show(); }

    private void reply(String id, JSONObject result, String error) {
        evaluate("window.altusBridgeReply?.(" + JSONObject.quote(id) + "," + result + "," + JSONObject.quote(error) + ")");
    }
    public void event(Cloud source, String method, Object... args) {
        runOnUiThread(() -> {
            if (closed || source != library.account) return;
            if (method.equals("signedOut")) audio.stop();
            evaluate("window.altusAndroidEvent?.(" + JSONObject.quote(method) + "," + new JSONArray(Arrays.asList(args)) + ")");
        });
    }
    private void evaluate(String script) {
        runOnUiThread(() -> { if (!closed && web != null) web.evaluateJavascript(script, null); });
    }

    @Override protected void onDestroy() {
        closed = true;
        if (localAccess != null) localAccess.complete(false);
        if (library != null && library.events == this) library.events = null;
        if (audio != null) audio.close();
        if (web != null) { ((ViewGroup) web.getParent()).removeView(web); web.destroy(); }
        super.onDestroy();
    }
}
