package cloud.altus.android;

import android.content.*;
import android.app.ActivityManager;
import android.os.SystemClock;
import androidx.lifecycle.Lifecycle;
import com.google.android.gms.cast.*;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.core.app.ActivityScenario;
import androidx.test.platform.app.InstrumentationRegistry;
import okhttp3.*;
import okio.Buffer;
import org.json.*;
import org.junit.*;
import org.junit.runner.RunWith;
import java.io.*;
import java.util.*;
import java.nio.*;
import java.util.concurrent.*;
import static cloud.altus.android.FilesLocal.json;
import static org.junit.Assert.*;

@RunWith(AndroidJUnit4.class)
public class PairingTest {
    private static final String SERVER = "https://fixture.invalid";
    private static final String TOKEN = new String(new char[80]).replace('\0', 'x');
    private Context context;
    private File root;
    private String prefsName;
    private OkHttpClient network;
    private boolean challenge, offline, stale, deny, revoked;
    private int renewals;
    private byte[] audioBytes;

    @Test public void initialCastQueuePreloadsTheNextTrackAndKeepsTheHandoffPosition() throws Exception {
        List<MediaQueueItem> tracks = new ArrayList<>();
        for (long id : new long[]{81, 82}) {
            String url = "http://127.0.0.1:4100/" + id;
            tracks.add(CastPlayback.queueItem(id, "Track " + id, url, "audio/mpeg", "folder"));
        }
        MediaLoadRequestData load = CastPlayback.queueLoad(tracks, false, 19000, true);
        MediaQueueData queue = load.getQueueData();
        assertEquals(2, queue.getItems().size());
        for (int i = 0; i < tracks.size(); i++) {
            MediaQueueItem item = queue.getItems().get(i);
            assertEquals(tracks.get(i).getMedia().getContentId(), item.getMedia().getContentUrl());
            assertTrue(item.getAutoplay());
            assertTrue(item.getPreloadTime() > 0);
            assertTrue(Double.isNaN(item.getStartTime()) || item.getStartTime() == 0);
        }
        assertEquals(0, queue.getStartIndex());
        assertEquals(19000, queue.getStartTime());
        assertEquals(19000, load.getCurrentTime());
        assertEquals(Boolean.TRUE, load.getAutoplay());
        assertEquals(MediaStatus.REPEAT_MODE_REPEAT_OFF, queue.getRepeatMode());
        MediaLoadRequestData pausedLoop = CastPlayback.queueLoad(tracks, true, 3000, false);
        assertEquals(MediaStatus.REPEAT_MODE_REPEAT_ALL, pausedLoop.getQueueData().getRepeatMode());
        assertEquals(Boolean.FALSE, pausedLoop.getAutoplay());
    }

    @Test public void castRelayServesTheFollowingTrackWithItsActivityInTheBackground() throws Exception {
        Library paired = pair();
        JSONObject first = json("ID", 41, "NAME", "First.mp3", "MTIME", 12, "SIZE", 6);
        JSONObject next = json("ID", 42, "NAME", "Next.mp3", "MTIME", 13, "SIZE", 6);
        audioBytes = new byte[6];
        CastAudioRelay relay = new CastAudioRelay(java.net.InetAddress.getLoopbackAddress(),
                Arrays.asList(first, next), paired.account, paired);
        Intent service = new Intent(context, CastRelayService.class).putExtra("speaker", "Test speaker");
        try (ActivityScenario<MainActivity> activity = ActivityScenario.launch(MainActivity.class)) {
            relay.start();
            activity.onActivity(host -> host.startForegroundService(service));
            ActivityManager manager = context.getSystemService(ActivityManager.class);
            long deadline = SystemClock.elapsedRealtime() + 5000;
            while (!relayInForeground(manager) && SystemClock.elapsedRealtime() < deadline) SystemClock.sleep(30);
            assertTrue(relayInForeground(manager));
            assertTrue(relayRequest(relay.url(relay.track(41)), "HEAD", null).contains("200 OK"));
            activity.moveToState(Lifecycle.State.CREATED);
            assertTrue(relayRequest(relay.url(relay.track(42)), "GET", "bytes=2-4").endsWith("CDE"));
            assertTrue(relayInForeground(manager));
        } finally {
            context.stopService(service);
            relay.stop();
        }
    }

    private boolean relayInForeground(ActivityManager manager) {
        for (ActivityManager.RunningServiceInfo service : manager.getRunningServices(Integer.MAX_VALUE)) {
            if (service.service.getClassName().equals(CastRelayService.class.getName())) return service.foreground;
        }
        return false;
    }

    @Before public void setup() throws Exception {
        Context target = InstrumentationRegistry.getInstrumentation().getTargetContext();
        prefsName = "test-" + UUID.randomUUID();
        root = FilesLocal.directory(new File(target.getCacheDir(), prefsName));
        context = new ContextWrapper(target) {
            @Override public File getNoBackupFilesDir() { return new File(root, "private"); }
            @Override public File getCacheDir() { return new File(root, "cache"); }
            @Override public SharedPreferences getSharedPreferences(String name, int mode) {
                return target.getSharedPreferences(prefsName, mode);
            }
        };
        network = new OkHttpClient.Builder().addInterceptor(chain -> {
            try { return endpoint(chain.request()); }
            catch (JSONException e) { throw new IOException(e); }
        }).build();
    }
    @After public void cleanup() {
        InstrumentationRegistry.getInstrumentation().getTargetContext().deleteSharedPreferences(prefsName);
        FilesLocal.remove(root);
    }

    private Response endpoint(Request req) throws IOException, JSONException {
        if (offline) throw new IOException("Fixture is offline");
        assertEquals("fixture.invalid", req.url().host());
        String path = req.url().encodedPath();
        if (audioBytes != null && path.equals("/api/v1/files/42/stream")) {
            assertNotNull(req.header("Cookie"));
            assertEquals("bytes=2-4", req.header("Range"));
            return new Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(206).message("Partial Content")
                    .header("Content-Range", "bytes 2-4/6").body(ResponseBody.create(new byte[]{'C','D','E'}, MediaType.get("audio/mpeg"))).build();
        }
        if (audioBytes != null && path.endsWith("/download")) {
            assertNotNull(req.header("Cookie"));
            return new Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(200).message("OK")
                    .body(ResponseBody.create(audioBytes, MediaType.get("audio/wav"))).build();
        }
        int status = 200;
        String cookie = null;
        JSONObject data = new JSONObject();
        if (path.endsWith("/csrfToken")) {
            cookie = "bootstrap";
            data.put("csrf_token", "first");
        } else if (path.endsWith("/login") || path.endsWith("/verify")) {
            if (req.header("Token") != null) {
                assertEquals(TOKEN, req.header("Token"));
                assertNull(req.header("Cookie"));
                renewals++;
                if (revoked) status = 401;
                else { stale = false; cookie = "renewed"; data.put("user", json("id", 2)); }
            } else {
                Buffer bytes = new Buffer();
                req.body().writeTo(bytes);
                assertTrue(new JSONObject(bytes.readUtf8()).getBoolean("request_api_token"));
                assertNotNull(req.header("X-CSRF-Token"));
                assertNotNull(req.header("Cookie"));
                cookie = "paired";
                if (challenge && path.endsWith("/login")) data.put("totp_required", true);
                else data.put("user", json("id", 2, "username", "fixture")).put("api_token", TOKEN);
            }
            data.put("csrf_token", "paired-csrf");
        } else if (stale || deny && req.method().equals("PUT")) {
            status = req.method().equals("GET") ? 401 : 403;
        } else if (path.endsWith("/me")) {
            assertNotNull(req.header("Cookie"));
            assertNull(req.header("Token"));
            data.put("user", json("id", 2, "username", "fixture"));
        } else if (path.endsWith("/folders")) data.put("folders", new JSONArray());
        else if (path.endsWith("/files")) data.put("files", new JSONArray());
        Response.Builder response = new Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(status).message("Fixture")
                .body(ResponseBody.create(json("success", status == 200, "data", data, "errors", new JSONArray()).toString(), Cloud.JSON));
        if (cookie != null) response.header("Set-Cookie", "session=" + cookie + "; Path=/; Secure; HttpOnly");
        return response.build();
    }

    private Library pair() throws Exception {
        Library lib = new Library(context, network);
        lib.connect(lib.account, SERVER);
        JSONObject result = api(lib, "auth/login", "POST");
        if (challenge) {
            assertTrue(result.getJSONObject("body").getJSONObject("data").getBoolean("totp_required"));
            assertNull(new Vault(context).load());
            result = api(lib, "auth/verify", "POST");
        }
        assertFalse(result.toString().contains(TOKEN));
        assertFalse(result.toString().contains("paired-csrf"));
        assertEquals(TOKEN, new Vault(context).load().getString("token"));
        return lib;
    }

    private JSONObject api(Library lib, String path, String method) throws Exception {
        return lib.api(lib.account, json("path", Cloud.API + path, "method", method, "body", "{}"));
    }

    @Test public void folderAudioAdvancesInOrderShufflesLoopsAndStopsAfterOneFile() throws Exception {
        int sampleBytes = 6400;
        ByteBuffer wav = ByteBuffer.allocate(44 + sampleBytes).order(ByteOrder.LITTLE_ENDIAN);
        wav.putInt(0x46464952).putInt(36 + sampleBytes).putInt(0x45564157).putInt(0x20746d66);
        wav.putInt(16).putShort((short) 1).putShort((short) 1).putInt(8000).putInt(16000)
                .putShort((short) 2).putShort((short) 16).putInt(0x61746164).putInt(sampleBytes);
        audioBytes = wav.array();
        Library lib = pair();
        JSONArray tracks = new JSONArray();
        for (int id = 1; id <= 3; id++) tracks.put(json("ID", id, "NAME", id + ".wav", "SIZE", audioBytes.length));
        BlockingQueue<JSONObject> states = new LinkedBlockingQueue<>();
        lib.events = (account, method, args) -> {
            if (method.equals("audioState")) states.add((JSONObject) args[0]);
        };
        try (ActivityScenario<MainActivity> scenario = ActivityScenario.launch(MainActivity.class)) {
            AudioDock[] dock = new AudioDock[1];
            scenario.onActivity(activity -> dock[0] = new AudioDock(activity, lib));
            try {
                for (String mode : Arrays.asList("folder", "shuffle", "single", "loop")) {
                    states.clear();
                    JSONObject open = json("command", "open", "ID", 2, "tracks", tracks, "mode", mode);
                    scenario.onActivity(activity -> {
                        try { dock[0].command(lib.account, open); }
                        catch (Exception e) { throw new AssertionError(e); }
                    });
                    List<Integer> visited = new ArrayList<>();
                    long deadline = android.os.SystemClock.elapsedRealtime() + 8000;
                    while (android.os.SystemClock.elapsedRealtime() < deadline) {
                        JSONObject state = states.poll(1, TimeUnit.SECONDS);
                        if (state == null) continue;
                        assertEquals("", state.getString("error"));
                        int id = state.getInt("id");
                        if (visited.isEmpty() || visited.get(visited.size() - 1) != id) visited.add(id);
                        if (mode.equals("loop") ? visited.size() == 4 : !state.getBoolean("playing") && !state.getBoolean("hasNext")) break;
                    }
                    if (mode.equals("shuffle")) {
                        assertEquals(Integer.valueOf(2), visited.get(0));
                        Collections.sort(visited);
                        assertEquals(Arrays.asList(1, 2, 3), visited);
                    } else if (mode.equals("loop")) assertEquals(Arrays.asList(2, 3, 1, 2), visited);
                    else if (mode.equals("single")) assertEquals(Collections.singletonList(2), visited);
                    else assertEquals(Arrays.asList(2, 3, 1), visited);
                    scenario.onActivity(activity -> dock[0].stop());
                }
            } finally { scenario.onActivity(activity -> dock[0].close()); }
        }
    }

    @Test public void twoFactorRestoresAfterRestartAndLogoutClearsOfflinePairing() throws Exception {
        challenge = true;
        Library lib = pair();
        Library reopened = new Library(context, network);
        assertEquals(200, api(reopened, "auth/me", "GET").getInt("status"));
        assertEquals(1, renewals);
        offline = true;
        assertTrue(api(reopened, "auth/me", "GET").has("offline"));
        assertNotNull(new Vault(context).load());
        assertEquals(200, api(reopened, "auth/logout", "POST").getInt("status"));
        assertNull(new Vault(context).load());
        assertEquals(401, api(new Library(context, network), "auth/me", "GET").getInt("status"));
        lib.account.retired = true;
    }

    @Test public void connectionProbeExplainsHttpAndInvalidServerResponses() throws Exception {
        for (int status : new int[]{503, 200}) {
            OkHttpClient wrongServer = new OkHttpClient.Builder().addInterceptor(chain ->
                    new Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                            .code(status).message("Fixture").body(ResponseBody.create("<html></html>", MediaType.get("text/html"))).build()
            ).build();
            Library lib = new Library(context, wrongServer);
            try {
                lib.connect(lib.account, SERVER);
                fail("Unexpectedly accepted the server");
            } catch (IOException expected) {
                assertTrue(expected.getMessage(), expected.getMessage().contains(status == 503 ? "HTTP 503" : "Altus API"));
                assertEquals("", lib.account.server);
            }
        }
    }

    private String relayRequest(String address, String method, String range) throws IOException {
        java.net.URL url = new java.net.URL(address);
        try (java.net.Socket socket = new java.net.Socket(url.getHost(), url.getPort())) {
            socket.setSoTimeout(5000);
            String request = method + " " + url.getPath() + " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
                    + (range == null ? "" : "Range: " + range + "\r\n") + "\r\n";
            socket.getOutputStream().write(request.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
            ByteArrayOutputStream reply = new ByteArrayOutputStream();
            byte[] buf = new byte[1024];
            int n;
            while ((n = socket.getInputStream().read(buf)) != -1) reply.write(buf, 0, n);
            return reply.toString("US-ASCII");
        }
    }

    @Test public void castRelayServesDownloadedFavoriteAndAuthenticatedRanges() throws Exception {
        Library paired = pair();
        JSONObject local = json("ID", 41, "NAME", "Cached.mp3", "MTIME", 12, "SIZE", 6);
        JSONObject online = json("ID", 42, "NAME", "Online.mp3", "MTIME", 13, "SIZE", 6);
        File cache = new File(context.getNoBackupFilesDir(), "accounts/" + paired.account.scope + "/favorites");
        FilesLocal.save(new File(cache, "library.json"), json("folders", new JSONArray(), "files", new JSONArray().put(local)));
        java.nio.file.Files.write(new File(cache, "ready-41-12-6").toPath(), new byte[]{'a','b','c','d','e','f'});
        Library restored = new Library(context, network);
        CastAudioRelay relay = new CastAudioRelay(java.net.InetAddress.getByName("127.0.0.1"),
                Arrays.asList(local, online), restored.account, restored);
        try {
            relay.start();
            offline = true;
            String url = relay.url(relay.track(41));
            String head = relayRequest(url, "HEAD", null);
            assertTrue(head.toLowerCase(Locale.ROOT).contains("content-length: 6"));
            assertTrue(head.endsWith("\r\n\r\n"));
            assertTrue(relayRequest(url, "GET", "bytes=-3").endsWith("\r\n\r\ndef"));
            assertTrue(relayRequest(url, "GET", "bytes=7-").startsWith("HTTP/1.1 416"));
            assertTrue(relayRequest(url.replace(relay.track(41).path, "/41"), "GET", null).startsWith("HTTP/1.1 404"));
            offline = false;
            audioBytes = new byte[6];
            String streamed = relayRequest(relay.url(relay.track(42)), "GET", "bytes=2-4");
            assertTrue(streamed.toLowerCase(Locale.ROOT).contains("content-range: bytes 2-4/6"));
            assertTrue(streamed.endsWith("\r\n\r\nCDE"));
        } finally { relay.stop(); }
    }

    @Test public void changeServerOfflineRemovesPairingAndDownloadedFavoritesBeforeReconnect() throws Exception {
        Library lib = pair();
        Cloud previous = lib.account;
        File directory = new File(context.getNoBackupFilesDir(), "accounts/" + previous.scope);
        File favorite = new File(directory, "favorites/favorite.bin");
        java.nio.file.Files.write(favorite.toPath(), new byte[]{42});
        offline = true;

        lib.logout(previous, "");
        assertTrue(previous.retired);
        assertFalse(directory.exists());
        assertNull(new Vault(context).load());
        Library reopened = new Library(context, network);
        assertEquals("", reopened.account.server);
        assertNull(reopened.account.user);
    }

    @Test public void scannerCacheFileStagesAsPdfAndLogoutRemovesQueuedCopy() throws Exception {
        Library lib = pair();
        File pdf = new File(FilesLocal.directory(new File(context.getCacheDir(), "scanner")), "result.pdf");
        java.nio.file.Files.write(pdf.toPath(), "%PDF-test".getBytes(java.nio.charset.StandardCharsets.US_ASCII));
        android.net.Uri source = android.net.Uri.fromFile(pdf);
        try {
            lib.inbox.stage(source, "External.pdf", lib.account, 7, false);
            fail("External shares must use content grants");
        } catch (IOException expected) { assertTrue(pdf.exists()); }
        lib.inbox.stageScan(source, "Scan.pdf", lib.account, 7);
        assertFalse(pdf.exists());
        JSONArray items = lib.inbox.list(lib.account);
        assertEquals(1, items.length());
        assertEquals(7, items.getJSONObject(0).getInt("folder"));
        assertEquals("Scan.pdf", items.getJSONObject(0).getString("name"));
        assertEquals(9, items.getJSONObject(0).getLong("size"));
        api(lib, "auth/logout", "POST");
        assertEquals(0, lib.inbox.list(lib.account).length());
    }

    @Test public void expiredMutationRenewsOnceAndPermissionDenialDoesNotReplay() throws Exception {
        Library lib = pair();
        stale = true;
        assertEquals(200, api(lib, "files/1", "PUT").getInt("status"));
        assertEquals(1, renewals);
        deny = true;
        assertEquals(403, api(lib, "files/1", "PUT").getInt("status"));
        assertEquals(1, renewals);
        revoked = stale = true;
        assertEquals(401, api(lib, "auth/me", "GET").getInt("status"));
        assertNull(new Vault(context).load());
    }
}
