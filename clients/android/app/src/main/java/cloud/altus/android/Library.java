package cloud.altus.android;

import android.content.Context;
import android.net.Uri;
import okhttp3.*;
import org.json.*;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;
import static cloud.altus.android.FilesLocal.*;

final class Library {
    interface Events { void event(Cloud source, String method, Object... args); }
    private static Library instance;
    static synchronized Library get(Context context) throws Exception {
        if (instance == null) instance = new Library(context.getApplicationContext(), new OkHttpClient());
        return instance;
    }

    final Context context;
    final Inbox inbox;
    private final Vault vault;
    private final OkHttpClient network;
    private final ScheduledExecutorService downloads = Executors.newSingleThreadScheduledExecutor();
    final ExecutorService requests = Executors.newSingleThreadExecutor();
    final ExecutorService files = Executors.newFixedThreadPool(4);
    volatile Events events;
    volatile Cloud account;
    private Favorites favorites;
    private File accountDir;
    private ScheduledFuture<?> scheduled;
    private long lastRefresh;

    Library(Context context, OkHttpClient network) throws Exception {
        this.context = context;
        this.network = network;
        vault = new Vault(context);
        inbox = new Inbox(context);
        JSONObject pairing;
        try { pairing = vault.load(); }
        catch (java.security.GeneralSecurityException e) { pairing = null; vault.save(vault.server(), null); }
        activate(new Cloud(vault.server(), pairing, network));
        inbox.cleanAfterRestart(account.scope);
        // Clean abandoned account data after an interrupted logout or cold launch.
        File[] dirs = accountDir.getParentFile().listFiles();
        if (dirs != null) for (File dir : dirs) if (!dir.equals(accountDir)) remove(dir);
        remove(new File(context.getCacheDir(), "exports"));
    }

    private synchronized void activate(Cloud next) throws Exception {
        accountDir = directory(new File(new File(context.getNoBackupFilesDir(), "accounts"), next.scope));
        favorites = new Favorites(new File(accountDir, "favorites"));
        lastRefresh = 0;
        account = next;
    }

    void emit(Cloud cloud, String method, Object... args) {
        Events listener = events;
        if (listener != null && cloud == account && !cloud.retired) listener.event(cloud, method, args);
    }

    synchronized Favorites favorites(Cloud cloud) throws IOException {
        cloud.active();
        if (account != cloud) throw new IOException("The account changed.");
        return favorites;
    }

    synchronized void connect(Cloud old, String address) throws Exception {
        old.active();
        Cloud candidate = new Cloud(Cloud.address(address.trim()), null, network);
        JSONObject probe = candidate.interactive(Cloud.API + "auth/csrfToken", "", vault);
        if (probe.getInt("status") != 200 || !probe.getJSONObject("body").optBoolean("success") ||
                probe.getJSONObject("body").optJSONObject("data") == null)
            throw new IOException("This address did not return an Altus API response.");
        replace(old, candidate);
    }

    private synchronized void replace(Cloud old, Cloud next) throws Exception {
        if (account != old) return;
        vault.save(next.server, null);
        old.retired = true;
        old.http.dispatcher().cancelAll();
        if (scheduled != null) scheduled.cancel(false);
        scheduled = null;
        remove(accountDir);
        remove(new File(new File(context.getCacheDir(), "exports"), old.scope));
        remove(new File(context.getCacheDir(), "mlkit_docscan_ui_client"));
        remove(new File(context.getCacheDir(), "camera"));
        inbox.purge(old.scope, old.user != null);
        activate(next);
    }

    void rejected(Cloud old) throws Exception {
        synchronized (this) {
            if (old != account) return;
            replace(old, new Cloud(old.server, null, network));
        }
        emit(account, "signedOut");
    }

    private static JSONObject unauthorized() throws Exception {
        return json("status", 401, "body", json("success", false, "errors", new JSONArray().put("Sign in to Altus again.")));
    }

    JSONObject api(Cloud cloud, JSONObject args) throws Exception {
        cloud.active();
        String path = args.getString("path"), method = args.optString("method", "GET");
        String route = path.split("\\?", 2)[0];
        if (!route.matches("/api/v1/(auth/(csrfToken|me|login|verify|logout)|files(/([0-9]+|search|storageUsage))?|folders(/[0-9]+)?)") ||
                path.contains("#") || !Arrays.asList("GET", "POST", "PUT", "DELETE").contains(method))
            throw new IOException("Unsupported Altus request.");
        if (route.startsWith(Cloud.API + "auth/")) {
            boolean get = route.endsWith("/me") || route.endsWith("/csrfToken");
            if (!(get ? "GET" : "POST").equals(method)) throw new IOException("Invalid sign-in request.");
        }
        if (route.endsWith("/logout")) {
            Request logout = cloud.logoutRequest();
            replace(cloud, new Cloud(cloud.server, null, network));
            if (logout != null) files.execute(() -> {
                try (Response ignored = network.newBuilder().followRedirects(false).followSslRedirects(false)
                        .build().newCall(logout).execute()) { } catch (IOException ignored) { }
            });
            return json("status", 200, "body", json("success", true, "data", json("logged_out", true)));
        }
        try {
            String body = args.optString("body", "{}");
            JSONObject result;
            if (route.matches("/api/v1/auth/(login|verify|csrfToken)"))
                result = cloud.interactive(route, body, vault);
            else {
                if (cloud.user == null) return unauthorized();
                result = cloud.api(path, method, body);
            }
            if (result.getInt("status") == 200 && cloud.user != null && (route.endsWith("/me") || !method.equals("GET")))
                schedule(cloud, route.endsWith("/me"));
            return result;
        } catch (Cloud.Rejected e) {
            rejected(cloud);
            return unauthorized();
        } catch (IOException e) {
            if (!method.equals("GET") || cloud.user == null || route.endsWith("/csrfToken")) throw e;
            return json("user", cloud.user, "offline", favorites(cloud).snapshot());
        }
    }

    synchronized void schedule(Cloud cloud, boolean recentOK) {
        if (account != cloud || cloud.user == null || (scheduled != null && !scheduled.isDone())) return;
        long now = android.os.SystemClock.elapsedRealtime();
        if (recentOK && lastRefresh != 0 && now - lastRefresh < 60000) return;
        lastRefresh = now;
        Favorites selection = favorites;
        scheduled = downloads.schedule(() -> {
            synchronized (Library.this) { if (cloud != account) return; scheduled = null; }
            try {
                selection.refresh(cloud, status -> emit(cloud, "syncStatus", status, selection.pending()),
                        error -> log(cloud, "Favorite download", error));
            }
            catch (Cloud.Rejected e) { try { rejected(cloud); } catch (Exception ignored) { } }
            catch (Exception e) {
                selection.failed = true;
                log(cloud, "Favorites", e.getMessage());
                emit(cloud, "syncStatus", "Favorite downloads paused · Retry in Settings", true);
            }
        }, 500, TimeUnit.MILLISECONDS);
    }

    synchronized JSONArray logs(Cloud cloud) throws Exception {
        cloud.active();
        File log = new File(accountDir, "transfers.json");
        return log.exists() ? read(log).getJSONArray("logs") : new JSONArray();
    }

    synchronized void clearLogs(Cloud cloud) throws Exception { cloud.active(); save(new File(accountDir, "transfers.json"), json("logs", new JSONArray())); }

    synchronized void log(Cloud cloud, String operation, String message) {
        if (cloud != account || cloud.retired) return;
        try {
            JSONArray next = new JSONArray().put(json("operation", operation, "message", message, "time", System.currentTimeMillis() / 1000));
            JSONArray prior = logs(cloud);
            for (int i = 0; i < Math.min(99, prior.length()); i++) next.put(prior.get(i));
            save(new File(accountDir, "transfers.json"), json("logs", next));
        } catch (Exception ignored) { }
    }

    File export(Cloud cloud, JSONObject row) throws Exception {
        if (cloud.user == null) throw new Cloud.Rejected();
        File cached = favorites(cloud).cached(row);
        File parent = directory(new File(new File(new File(context.getCacheDir(), "exports"), cloud.scope), UUID.randomUUID().toString()));
        File output = new File(parent, name(row.getString("NAME")));
        try {
            if (cached != null) java.nio.file.Files.copy(cached.toPath(), output.toPath());
            else cloud.download(row.getLong("ID"), output, row.optLong("SIZE", -1));
            cloud.active();
            return output;
        } catch (Exception e) { remove(parent); throw e; }
    }
}
