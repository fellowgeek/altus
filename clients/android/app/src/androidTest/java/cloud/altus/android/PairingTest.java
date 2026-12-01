package cloud.altus.android;

import android.content.*;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;
import okhttp3.*;
import okio.Buffer;
import org.json.*;
import org.junit.*;
import org.junit.runner.RunWith;
import java.io.*;
import java.util.UUID;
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
