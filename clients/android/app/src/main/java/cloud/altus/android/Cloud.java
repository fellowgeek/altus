package cloud.altus.android;

import org.json.*;
import okhttp3.*;
import java.io.*;
import java.net.URI;
import java.util.*;
import static cloud.altus.android.FilesLocal.json;

/** Native-only credentials. A Cloud instance belongs to exactly one pairing. */
final class Cloud {
    static final MediaType JSON = MediaType.get("application/json; charset=utf-8");
    static final String API = "/api/v1/";
    static final class Rejected extends IOException { Rejected() { super("Sign in to Altus again."); } }
    final String server;
    final OkHttpClient http;
    final String scope;
    volatile JSONObject user;
    volatile boolean retired;
    private String token;
    private final Map<String, Cookie> cookies = new LinkedHashMap<>();
    private String csrf = "";
    private long revision;

    Cloud(String server, JSONObject record, OkHttpClient network) throws Exception {
        this.server = server;
        http = network.newBuilder().dispatcher(new Dispatcher()).followRedirects(false)
                .followSslRedirects(false).retryOnConnectionFailure(false).build();
        scope = record == null ? UUID.randomUUID().toString() : UUID.fromString(record.getString("scope")).toString();
        user = record == null ? null : record.getJSONObject("user");
        token = record == null ? "" : record.getString("token");
    }

    static String address(String input) throws Exception {
        URI uri = new URI(input.contains("://") ? input : "https://" + input);
        if (!"https".equalsIgnoreCase(uri.getScheme()) || uri.getHost() == null || uri.getUserInfo() != null ||
                uri.getRawQuery() != null || uri.getRawFragment() != null || !uri.equals(uri.normalize()))
            throw new IOException("Enter the HTTPS address of your Altus server.");
        return uri.toASCIIString().replaceFirst("/+$", "");
    }

    void active() throws IOException { if (retired) throw new IOException("The account changed."); }

    Request.Builder request(String path) throws IOException {
        active();
        if (!path.startsWith(API)) throw new IOException("Unsupported Altus path.");
        return new Request.Builder().url(server + path).header("Accept", "application/json");
    }

    private synchronized Request authenticated(Request base) throws IOException {
        active();
        Request.Builder builder = base.newBuilder();
        List<String> valid = new ArrayList<>();
        for (Cookie c : cookies.values()) if (c.matches(base.url()) && c.expiresAt() > System.currentTimeMillis()) valid.add(c.name() + "=" + c.value());
        if (!valid.isEmpty()) builder.header("Cookie", String.join("; ", valid));
        if (!base.method().equals("GET") && !csrf.isEmpty()) builder.header("X-CSRF-Token", csrf);
        return builder.build();
    }

    private void takeSession(Response res, JSONObject data) throws Exception {
        for (Cookie cookie : Cookie.parseAll(res.request().url(), res.headers())) cookies.put(cookie.name(), cookie);
        csrf = data.getString("csrf_token");
        if (csrf.isEmpty() || cookies.isEmpty()) throw new IOException("The server did not establish a session.");
        revision++;
    }

    void probeServer() throws Exception {
        Call probe = http.newCall(request(API + "auth/csrfToken").build());
        probe.timeout().timeout(15, java.util.concurrent.TimeUnit.SECONDS);
        try (Response response = probe.execute()) {
            if (response.code() != 200)
                throw new IOException("The server returned HTTP " + response.code() + ". Check the Altus base address and try again.");
            JSONObject envelope = new JSONObject(response.peekBody(64 * 1024).string());
            JSONObject data = envelope.optJSONObject("data");
            if (!envelope.optBoolean("success") || data == null || data.optString("csrf_token").isEmpty())
                throw new JSONException("Missing Altus session data");
            takeSession(response, data);
        } catch (JSONException e) {
            throw new IOException("This address did not return an Altus API response. Check the Altus base address.", e);
        } catch (java.net.UnknownHostException e) {
            throw new IOException("Could not find that server. Check the hostname and your network connection.", e);
        } catch (javax.net.ssl.SSLException e) {
            throw new IOException("Could not establish a trusted HTTPS connection. Check the server address and certificate.", e);
        } catch (InterruptedIOException e) {
            throw new IOException("The server took too long to respond. Check the address and try again.", e);
        } catch (java.net.SocketException e) {
            throw new IOException("Could not reach the server. Check your connection and make sure the server is running.", e);
        }
    }

    synchronized JSONObject interactive(String path, String body, Vault vault) throws Exception {
        active();
        boolean bootstrap = path.endsWith("/csrfToken");
        if (!bootstrap && user != null) throw new IOException("Sign out before pairing another account.");
        Request.Builder builder = request(path);
        if (!bootstrap) {
            JSONObject fields = new JSONObject(body);
            fields.put("request_api_token", true);
            builder.post(RequestBody.create(fields.toString(), JSON));
        }
        try (Response r = http.newCall(authenticated(builder.build())).execute()) {
            JSONObject envelope = envelope(r);
            JSONObject data = envelope.optJSONObject("data");
            if (r.isSuccessful() && envelope.optBoolean("success") && data != null) {
                takeSession(r, data);
                JSONObject profile = data.optJSONObject("user");
                if (!bootstrap && profile != null) {
                    String secret = data.optString("api_token");
                    if (secret.length() != 80 || profile.optLong("id") <= 0) {
                        cookies.clear();
                        throw new IOException("Update your Altus server to enable persistent sign-in.");
                    }
                    vault.save(server, json("token", secret, "user", profile, "scope", scope));
                    token = secret;
                    user = profile;
                }
            }
            if (data != null) { data.remove("csrf_token"); data.remove("api_token"); }
            return json("status", r.code(), "body", envelope);
        }
    }

    private synchronized void renew(long observed) throws Exception {
        active();
        if (revision != observed) return;
        Request req = request(API + "auth/login").header("Token", token)
                .post(RequestBody.create(new byte[0], null)).build();
        try (Response r = http.newCall(req).execute()) {
            JSONObject envelope = envelope(r);
            if (r.code() == 401 && !envelope.optBoolean("success", true)) throw new Rejected();
            JSONObject data = envelope.optJSONObject("data");
            if (!r.isSuccessful() || data == null || !envelope.optBoolean("success") || data.optJSONObject("user") == null)
                throw new IOException("The server could not renew the session. Try again when it is available.");
            if (data.getJSONObject("user").getLong("id") != user.getLong("id")) throw new Rejected();
            cookies.clear();
            takeSession(r, data);
        }
    }

    Response send(Request req) throws Exception {
        long observed;
        Request paired;
        synchronized (this) {
            active();
            if (user == null) throw new Rejected();
            if (cookies.isEmpty()) renew(revision);
            observed = revision;
            paired = authenticated(req);
        }
        Response r = http.newCall(paired).execute();
        boolean expired = r.code() == 401;
        if (r.code() == 403 && !req.method().equals("GET")) {
            try (Response probe = http.newCall(paired.newBuilder().url(server + API + "auth/me").get().build()).execute()) {
                expired = probe.code() == 401;
            } catch (Exception e) { r.close(); throw e; }
        }
        if (!expired) return r;
        r.close();
        renew(observed);
        Response retry = http.newCall(authenticated(req)).execute();
        if (retry.code() == 401) { retry.close(); throw new Rejected(); }
        return retry;
    }

    synchronized Request logoutRequest() throws Exception {
        return cookies.isEmpty() ? null : authenticated(request(API + "auth/logout").post(RequestBody.create("{}", JSON)).build());
    }

    static JSONObject envelope(Response r) throws Exception {
        if (r.body() == null) throw new IOException("The server returned an empty response.");
        try {
            JSONObject raw = new JSONObject(r.body().string());
            return json("success", raw.optBoolean("success"), "data", raw.opt("data"), "errors", raw.optJSONArray("errors"));
        }
        catch (JSONException e) { throw new IOException("Unexpected response from the Altus server (HTTP " + r.code() + ")."); }
    }

    JSONObject api(String path, String method, String body) throws Exception {
        Request req = request(path).method(method, method.equals("GET") || method.equals("DELETE") ? null : RequestBody.create(body, JSON)).build();
        try (Response r = send(req)) {
            if (r.code() == 429 || r.code() >= 500) throw new IOException("Server temporarily unavailable (HTTP " + r.code() + ").");
            return json("status", r.code(), "body", envelope(r));
        }
    }

    JSONArray list(String path, String key) throws Exception {
        JSONObject result = api(API + path, "GET", "");
        return result.getJSONObject("body").getJSONObject("data").getJSONArray(key);
    }

    void download(long id, File destination, long size) throws Exception {
        if (id <= 0) throw new IOException("Select a file first.");
        try (Response r = send(request(API + "files/" + id + "/download").build())) {
            if (!r.isSuccessful() || r.body() == null) throw new IOException("Download failed (HTTP " + r.code() + ").");
            try (InputStream in = r.body().byteStream(); OutputStream out = new FileOutputStream(destination)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) != -1) { active(); out.write(buf, 0, n); }
            }
            if (size >= 0 && destination.length() != size) throw new IOException("The file changed during download. Refresh and try again.");
        }
    }
}
