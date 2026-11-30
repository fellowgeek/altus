package cloud.altus.android;

import java.io.*;
import java.util.*;
import org.json.*;
import static cloud.altus.android.FilesLocal.*;

/** A committed manifest describes the selection. A versioned file exists only after a complete download. */
final class Favorites {
    private final File root;
    private JSONObject manifest;
    private final Map<Long, File> copies = new HashMap<>();
    private final Set<Long> wanted = new HashSet<>();
    volatile boolean failed;

    Favorites(File root) throws Exception {
        this.root = directory(root);
        File index = new File(root, "library.json");
        manifest = index.exists() ? read(index) : json("files", new JSONArray(), "folders", new JSONArray());
        index();
    }

    private File version(JSONObject row) throws JSONException {
        return new File(root, "ready-" + row.getLong("ID") + "-" + row.optLong("MTIME") + "-" + row.getLong("SIZE"));
    }

    private synchronized void index() throws Exception {
        copies.clear();
        wanted.clear();
        JSONArray files = manifest.getJSONArray("files");
        for (int i = 0; i < files.length(); i++) {
            JSONObject row = files.getJSONObject(i);
            long id = row.getLong("ID");
            wanted.add(id);
            File cached = version(row);
            if (cached.isFile() && cached.length() == row.getLong("SIZE")) copies.put(id, cached);
        }
    }

    synchronized JSONObject snapshot() throws Exception {
        JSONArray ready = new JSONArray();
        for (Long id : copies.keySet()) ready.put(id.toString());
        return json("ready", ready, "files", manifest.getJSONArray("files"), "folders", manifest.getJSONArray("folders"),
                "lastScan", manifest.optLong("lastScan"));
    }

    synchronized File cached(long id) { return copies.get(id); }
    synchronized File cached(JSONObject row) throws JSONException {
        File file = copies.get(row.getLong("ID"));
        return file != null && (row.has("MTIME") ? file.equals(version(row)) : file.length() == row.optLong("SIZE", -1)) ? file : null;
    }
    synchronized boolean pending() { return failed || wanted.size() != copies.size(); }
    synchronized String status(long id) {
        return copies.containsKey(id) ? "Available offline" : wanted.contains(id) ? "Download pending" : "Online only";
    }

    interface Status { void update(String text); }

    void refresh(Cloud cloud, Status status, Status errors) throws Exception {
        JSONArray tree = cloud.list("folders?all=1", "folders");
        Map<Long, JSONObject> folders = new LinkedHashMap<>(), files = new LinkedHashMap<>();
        Map<Long, List<Long>> children = new HashMap<>();
        ArrayDeque<Long> queue = new ArrayDeque<>();
        Set<Long> selected = new HashSet<>();
        for (int i = 0; i < tree.length(); i++) {
            JSONObject row = tree.getJSONObject(i);
            long id = row.getLong("ID");
            folders.put(id, row);
            children.computeIfAbsent(row.optLong("PARENT_ID"), k -> new ArrayList<>()).add(id);
            if (row.optInt("IS_FAVORITE") != 0) queue.add(id);
        }
        addFiles(files, cloud.list("files?favorites=1", "files"));
        while (!queue.isEmpty()) {
            long folder = queue.remove();
            if (!selected.add(folder)) continue;
            addFiles(files, cloud.list("files?folder_id=" + folder, "files"));
            queue.addAll(children.getOrDefault(folder, Collections.emptyList()));
        }
        Set<Long> parents = new HashSet<>();
        for (Long id : selected) parents.add(folders.get(id).optLong("PARENT_ID"));
        for (JSONObject row : files.values()) parents.add(row.optLong("FOLDER_ID"));
        for (long id : parents) {
            while (folders.containsKey(id) && selected.add(id)) id = folders.get(id).optLong("PARENT_ID");
        }
        JSONArray selectedFolders = new JSONArray();
        for (Long id : selected) selectedFolders.put(folders.get(id));
        synchronized (this) {
            cloud.active();
            JSONObject next = json("files", new JSONArray(files.values()), "folders", selectedFolders, "lastScan", System.currentTimeMillis() / 1000);
            save(new File(root, "library.json"), next);
            manifest = next;
            index();
        }
        Set<String> keep = new HashSet<>();
        for (JSONObject row : files.values()) keep.add(version(row).getName());
        File[] stale = root.listFiles(f -> f.getName().startsWith("ready-") || f.getName().endsWith(".part"));
        if (stale != null) for (File file : stale) if (!keep.contains(file.getName())) file.delete();

        int count = 0;
        failed = false;
        for (JSONObject row : files.values()) {
            long id = row.getLong("ID");
            if (cached(id) == null) {
                status.update("Downloading Favorites · " + count + " of " + files.size() + " ready");
                File temp = File.createTempFile("download-", ".part", root);
                try {
                    cloud.download(id, temp, row.getLong("SIZE"));
                    synchronized (this) {
                        cloud.active();
                        File dest = version(row);
                        install(temp, dest);
                        copies.put(id, dest);
                    }
                } catch (Cloud.Rejected e) { throw e; }
                catch (IOException e) {
                    failed = true;
                    errors.update(row.optString("NAME") + " · " + e.getMessage());
                    continue;
                }
                finally { temp.delete(); }
            }
            count++;
        }
        status.update(failed ? "Favorite downloads paused · " + count + " of " + files.size() + " ready" : "Favorites available offline");
    }

    private static void addFiles(Map<Long, JSONObject> entries, JSONArray rows) throws JSONException {
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.getJSONObject(i);
            entries.put(row.getLong("ID"), row);
        }
    }
}
