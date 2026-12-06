package cloud.altus.android;

import android.content.Context;
import android.media.*;
import android.os.*;
import java.io.*;
import java.util.*;
import org.json.*;
import static cloud.altus.android.FilesLocal.json;

/** All playback state is owned by the main thread. Downloads complete against a particular queue generation. */
final class AudioDock implements CastPlayback.Listener {
    private final AudioManager manager;
    private final AudioAttributes attrs = new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build();
    private final AudioFocusRequest focus;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Library library;
    private final CastPlayback cast;
    private Cloud owner;
    private MediaPlayer player;
    private File source;
    private boolean prepared;
    private boolean hasFocus;
    private final List<JSONObject> folder = new ArrayList<>();
    private final List<JSONObject> tracks = new ArrayList<>();
    private long selectedID;
    private int index;
    private int generation;
    private String mode = "folder";
    private String error = "";
    private boolean casting;
    private boolean wantsPlay;
    private boolean finished;
    private long position;
    private long duration;

    AudioDock(MainActivity activity, Library library) {
        this.library = library;
        cast = new CastPlayback(activity, library, this);
        manager = (AudioManager) activity.getSystemService(Context.AUDIO_SERVICE);
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(attrs)
                .setOnAudioFocusChangeListener(change -> {
                    if (change < 0) hasFocus = false;
                    if (change < 0 && prepared && player.isPlaying()) {
                        player.pause();
                        if (!cast.isConnecting()) wantsPlay = false;
                        publish();
                    }
                }).build();
    }

    private final Runnable tick = new Runnable() {
        @Override public void run() {
            publish();
            if (prepared && player.isPlaying()) handler.postDelayed(this, 500);
        }
    };

    private void publish() {
        if (owner == null) return;
        try { library.emit(owner, "audioState", state()); } catch (JSONException ignored) { }
    }

    private JSONObject state() throws JSONException {
        JSONObject row = tracks.isEmpty() ? null : tracks.get(index);
        if (prepared) {
            position = Math.max(0, player.getCurrentPosition());
            duration = Math.max(0, player.getDuration());
        }
        return json("id", row == null ? 0 : row.getLong("ID"), "title", row == null ? "" : row.optString("NAME"),
                "size", row == null ? 0 : row.optLong("SIZE"), "playing", prepared ? player.isPlaying() : wantsPlay,
                "position", position / 1000.0, "duration", duration / 1000.0, "error", error, "mode", mode,
                "device", casting ? cast.deviceName() : "", "hasPrevious", neighbor(-1) >= 0, "hasNext", neighbor(1) >= 0);
    }

    private int neighbor(int offset) {
        if (tracks.isEmpty()) return -1;
        int next = index + offset;
        if (next >= 0 && next < tracks.size()) return next;
        return mode.equals("loop") ? Math.floorMod(next, tracks.size()) : -1;
    }

    private void configure(String requested, long currentID) {
        mode = Arrays.asList("single", "shuffle", "loop").contains(requested) ? requested : "folder";
        long first = mode.equals("single") ? selectedID : currentID;
        tracks.clear();
        tracks.addAll(folder);
        int pivot = 0;
        while (pivot < tracks.size() && tracks.get(pivot).optLong("ID") != first) pivot++;
        Collections.rotate(tracks, -pivot);
        if (mode.equals("single")) tracks.subList(1, tracks.size()).clear();
        if (mode.equals("shuffle")) Collections.shuffle(tracks.subList(1, tracks.size()));
        index = 0;
    }

    JSONObject command(Cloud cloud, JSONObject args) throws Exception {
        cloud.active();
        String action = args.getString("command");
        switch (action) {
            case "open":
                long selected = args.getLong("ID");
                JSONArray rows = args.getJSONArray("tracks");
                List<JSONObject> next = new ArrayList<>();
                boolean found = false;
                for (int i = 0; i < rows.length(); i++) {
                    JSONObject row = rows.getJSONObject(i);
                    next.add(row);
                    if (row.getLong("ID") == selected) found = true;
                }
                if (!found || selected <= 0 || cloud.user == null) throw new IOException("Select a track to play.");
                owner = cloud;
                folder.clear();
                folder.addAll(next);
                selectedID = selected;
                configure(args.optString("mode"), selected);
                casting = cast.isConnected();
                start(0, true);
                break;
            case "mode":
                if (!tracks.isEmpty()) {
                    long current = tracks.get(index).getLong("ID");
                    long elapsed = prepared ? player.getCurrentPosition() : position;
                    configure(args.optString("mode"), current);
                    boolean same = current == tracks.get(index).getLong("ID");
                    if (!same || casting) start(same ? elapsed : 0, wantsPlay);
                }
                break;
            case "previous": case "next":
                int nextIndex = neighbor(action.equals("next") ? 1 : -1);
                if (nextIndex >= 0) { index = nextIndex; start(0, true); }
                break;
            case "resume":
                if (tracks.isEmpty()) break;
                if (finished) { index = 0; start(0, true); break; }
                if (!error.isEmpty()) { start(position, true); break; }
                wantsPlay = true;
                if (casting) cast.control(action, 0);
                else if (prepared) play();
                break;
            case "pause":
                wantsPlay = false;
                if (casting) cast.control(action, 0);
                else if (prepared && player.isPlaying()) player.pause();
                break;
            case "seek":
                position = Math.max(0, (long) (args.getDouble("position") * 1000));
                if (casting) cast.control(action, position);
                else if (prepared) player.seekTo(position, MediaPlayer.SEEK_CLOSEST);
                break;
            case "cast": cast.showDevices(); break;
            case "stop": stop(); break;
            case "state": break;
            default: throw new IOException("Unknown player control.");
        }
        return state();
    }

    private void start(long startPosition, boolean playing) {
        int request = ++generation;
        releaseLocal(casting);
        duration = 0;
        position = startPosition;
        wantsPlay = playing;
        finished = false;
        error = "";
        if (casting) {
            List<JSONObject> remaining = new ArrayList<>(tracks.subList(index, tracks.size()));
            if (mode.equals("loop")) remaining.addAll(tracks.subList(0, index));
            cast.load(owner, remaining, mode.equals("loop"), position, playing);
        } else {
            JSONObject track = tracks.get(index);
            Cloud cloud = owner;
            library.files.execute(() -> {
                try {
                    File file = library.export(cloud, track);
                    handler.post(() -> {
                        if (request != generation || cloud.retired) FilesLocal.remove(file.getParentFile());
                        else prepare(file);
                    });
                } catch (Exception e) {
                    handler.post(() -> { if (request == generation && !cloud.retired) fail(e.getLocalizedMessage()); });
                    if (e instanceof Cloud.Rejected) {
                        try { library.rejected(cloud); } catch (Exception ignored) { }
                    }
                }
            });
        }
        publish();
    }

    private void prepare(File file) {
        source = file;
        try {
            player = new MediaPlayer();
            player.setAudioAttributes(attrs);
            player.setDataSource(file.getPath());
            player.setOnPreparedListener(p -> {
                if (p != player) return;
                prepared = true;
                if (position > 0) p.seekTo(position, MediaPlayer.SEEK_CLOSEST);
                try { if (wantsPlay) play(); } catch (IOException e) { fail(e.getMessage()); }
                publish();
            });
            player.setOnCompletionListener(p -> {
                if (p != player) return;
                int next = neighbor(1);
                if (next >= 0) { index = next; start(0, true); }
                else {
                    wantsPlay = false;
                    finished = true;
                    abandonFocus();
                    publish();
                }
            });
            player.setOnErrorListener((p, what, extra) -> {
                if (p == player) fail("This track could not be played.");
                return true;
            });
            player.prepareAsync();
        } catch (Exception e) { fail(e.getLocalizedMessage()); }
    }

    private void fail(String message) {
        releaseLocal(true);
        error = message == null ? "This track could not be played." : message;
        wantsPlay = false;
        publish();
    }

    private void play() throws IOException {
        if (!hasFocus && manager.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
            throw new IOException("Audio is in use by another app.");
        hasFocus = true;
        player.start();
        handler.removeCallbacks(tick);
        handler.post(tick);
    }

    private void abandonFocus() {
        if (hasFocus) manager.abandonAudioFocusRequest(focus);
        hasFocus = false;
    }

    private void releaseLocal(boolean releaseFocus) {
        handler.removeCallbacks(tick);
        prepared = false;
        if (player != null) { player.release(); player = null; }
        if (releaseFocus) abandonFocus();
        if (source != null) { FilesLocal.remove(source.getParentFile()); source = null; }
    }

    @Override public void connected() {
        if (tracks.isEmpty() || casting) return;
        long elapsed = prepared ? player.getCurrentPosition() : position;
        casting = true;
        start(elapsed, wantsPlay);
    }

    @Override public void disconnected() {
        if (!casting || tracks.isEmpty()) return;
        casting = false;
        start(position, false);
    }

    @Override public void status(long id, long elapsed, long length, boolean playing, boolean ended, boolean failed) {
        if (!casting || tracks.isEmpty()) return;
        if (tracks.get(index).optLong("ID") != id) {
            int current = 0;
            while (current < tracks.size() && tracks.get(current).optLong("ID") != id) current++;
            if (current == tracks.size()) return;
            index = current;
        }
        position = elapsed;
        duration = length;
        wantsPlay = playing;
        finished = ended;
        if (failed) error = "The Cast device could not play this track. Check the format and its connection to Altus.";
        publish();
    }

    @Override public void castError(String message) {
        if (casting && !tracks.isEmpty()) {
            wantsPlay = false;
            cast.clear();
        }
        error = message == null ? "Could not cast this track." : message;
        publish();
    }

    void stop() {
        generation++;
        casting = wantsPlay = finished = false;
        tracks.clear();
        releaseLocal(true);
        cast.disconnect();
        folder.clear();
        owner = null;
        position = duration = 0;
        error = "";
    }

    void close() { stop(); cast.close(); }
}
