package cloud.altus.android;

import android.content.ContentResolver;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import org.json.*;
import java.io.*;
import java.nio.file.Files;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import okhttp3.*;
import okio.BufferedSink;
import static cloud.altus.android.FilesLocal.*;

final class Inbox {
    private final Context context;
    private final File root;
    private final ConcurrentHashMap<String, Boolean> active = new ConcurrentHashMap<>();
    Inbox(Context context) throws IOException {
        this.context = context;
        root = directory(new File(context.getNoBackupFilesDir(), "inbox"));
    }

    void cleanAfterRestart(String scope) throws Exception {
        File[] dirs = root.listFiles();
        if (dirs == null) return;
        for (File dir : dirs) {
            if (dir.getName().startsWith(".")) { remove(dir); continue; }
            String owner = read(new File(dir, "entry")).getString("scope");
            if (!owner.isEmpty() && !owner.equals(scope)) remove(dir);
        }
    }

    String displayName(Uri uri) {
        try (Cursor c = context.getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst() && c.getString(0) != null) return name(c.getString(0));
        } catch (RuntimeException ignored) { }
        return "Shared file";
    }

    void stage(Uri uri, String filename, Cloud cloud, Integer folder, boolean internalCamera) throws Exception {
        if (!ContentResolver.SCHEME_CONTENT.equals(uri.getScheme()) || (!internalCamera &&
                (context.getPackageName() + ".files").equals(uri.getHost()))) throw new IOException("Choose a file from the system picker.");
        try (InputStream in = context.getContentResolver().openInputStream(uri)) {
            if (in == null) throw new IOException("Could not read the shared file.");
            stage(in, filename, cloud, folder);
        }
    }

    // Only the result of the scanner IntentSender enters this path. ML Kit can
    // return a private cache file URI. External shares must use content grants.
    void stageScan(Uri uri, String filename, Cloud cloud, int folder) throws Exception {
        if (!ContentResolver.SCHEME_FILE.equals(uri.getScheme())) {
            stage(uri, filename, cloud, folder, false);
            return;
        }
        if (uri.getPath() == null) throw new IOException("The scanner did not return a PDF.");
        File pdf = new File(uri.getPath()).getCanonicalFile();
        if (!pdf.toPath().startsWith(context.getCacheDir().getCanonicalFile().toPath()) ||
                !pdf.getName().endsWith(".pdf") || !pdf.isFile()) throw new IOException("Invalid scanner output.");
        try (InputStream in = new FileInputStream(pdf)) { stage(in, filename, cloud, folder); }
        finally { pdf.delete(); }
    }

    private void stage(InputStream input, String filename, Cloud cloud, Integer folder) throws Exception {
        String id = UUID.randomUUID().toString();
        File work = directory(new File(root, "." + id));
        try {
            File bytes = new File(work, "bytes");
            Files.copy(input, bytes.toPath());
            JSONObject row = json("id", id, "name", name(filename), "size", bytes.length(),
                    "folder", folder, "attempted", false, "scope", cloud.user == null && folder == null ? "" : cloud.scope);
            synchronized (this) {
                cloud.active();
                save(new File(work, "entry"), row);
                install(work, new File(root, id));
            }
        } finally { remove(work); }
    }

    synchronized JSONArray list(Cloud cloud) throws Exception {
        JSONArray result = new JSONArray();
        File[] dirs = root.listFiles(f -> !f.getName().startsWith("."));
        if (dirs != null) for (File dir : dirs) {
            JSONObject entry = read(new File(dir, "entry"));
            String owner = entry.getString("scope");
            if (owner.isEmpty() || owner.equals(cloud.scope)) result.put(entry);
        }
        return result;
    }

    interface Progress { void set(double fraction); }

    void upload(String id, int folder, Cloud cloud, Progress progress) throws Exception {
        if (folder < 0 || cloud.user == null) throw new IOException("Open a destination folder first.");
        File dir = new File(root, UUID.fromString(id).toString());
        if (active.putIfAbsent(id, false) != null) throw new IOException("Upload is already running.");
        try {
            JSONObject row;
            synchronized (this) {
                cloud.active();
                File entry = new File(dir, "entry");
                row = read(entry);
                if (!row.getString("scope").isEmpty() && !row.getString("scope").equals(cloud.scope))
                    throw new IOException("The account changed.");
                row.put("folder", folder).put("scope", cloud.scope).put("attempted", true);
                save(entry, row);
            }
            File file = new File(dir, "bytes");
            RequestBody body = new RequestBody() {
                public MediaType contentType() { return MediaType.get("application/octet-stream"); }
                public long contentLength() { return file.length(); }
                public void writeTo(BufferedSink sink) throws IOException {
                    long bytes = 0, last = 0;
                    try (InputStream in = new FileInputStream(file)) {
                        byte[] buf = new byte[65536];
                        int n;
                        while ((n = in.read(buf)) != -1) {
                            cloud.active();
                            if (Boolean.TRUE.equals(active.get(id))) throw new IOException("Upload canceled.");
                            sink.write(buf, 0, n);
                            bytes += n;
                            long now = android.os.SystemClock.elapsedRealtime();
                            if (now - last > 200) { progress.set((double) bytes / Math.max(1, file.length())); last = now; }
                        }
                    }
                }
            };
            MultipartBody form = new MultipartBody.Builder().setType(MultipartBody.FORM)
                    .addFormDataPart("folder_id", Integer.toString(folder)).addFormDataPart("conflict", "keep_both")
                    .addFormDataPart("file", row.getString("name"), body).build();
            try (Response res = cloud.send(cloud.request(Cloud.API + "files/upload").post(form).build())) {
                JSONObject data = Cloud.envelope(res);
                if (!res.isSuccessful() || !data.optBoolean("success")) {
                    JSONArray errors = data.optJSONArray("errors");
                    throw new IOException(errors == null ? "Upload failed." : errors.optString(0, "Upload failed."));
                }
            }
            remove(dir);
        } finally { active.remove(id); }
    }

    void cancel(String id) { active.replace(id, true); }

    synchronized void purge(String scope, boolean unassigned) throws Exception {
        File[] dirs = root.listFiles(f -> !f.getName().startsWith("."));
        if (dirs != null) for (File dir : dirs) {
            String owner = read(new File(dir, "entry")).getString("scope");
            if (owner.equals(scope) || (unassigned && owner.isEmpty())) remove(dir);
        }
    }
}
