package cloud.altus.android;

import android.content.Context;
import android.media.*;
import android.os.*;
import java.io.*;
import org.json.*;
import static cloud.altus.android.FilesLocal.json;

/** The activity owns playback and audio focus. The web dock mirrors platform player state. */
final class AudioDock {
    private final AudioManager manager;
    private final AudioAttributes attrs = new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build();
    private final AudioFocusRequest focus;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private MediaPlayer player;
    private JSONObject track;
    private File source;
    private Cloud owner;
    private final Library library;

    AudioDock(Context context, Library library) {
        this.library = library;
        manager = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(attrs)
                .setOnAudioFocusChangeListener(change -> {
                    if (change < 0 && player != null && player.isPlaying()) { player.pause(); publish(); }
                }).build();
    }
    private final Runnable tick = new Runnable() {
        public void run() { publish(); if (player != null && player.isPlaying()) handler.postDelayed(this, 500); }
    };
    private void publish() {
        try { if (owner != null) library.emit(owner, "audioState", state()); } catch (Exception ignored) { }
    }
    private JSONObject state() throws Exception {
        return json("id", track == null ? 0 : track.getLong("ID"), "title", track == null ? "" : track.optString("NAME"),
                "size", track == null ? 0 : track.optLong("SIZE"), "playing", player != null && player.isPlaying(),
                "position", player == null ? 0 : player.getCurrentPosition() / 1000.0,
                "duration", player == null ? 0 : player.getDuration() / 1000.0, "error", "");
    }

    JSONObject command(Cloud cloud, JSONObject args, File opened) throws Exception {
        cloud.active();
        switch (args.getString("command")) {
            case "open":
                stop();
                source = opened;
                try {
                    MediaPlayer next = new MediaPlayer();
                    player = next;
                    next.setAudioAttributes(attrs);
                    next.setDataSource(opened.getPath());
                    next.prepare();
                    owner = cloud;
                    track = args;
                    next.setOnCompletionListener(p -> { manager.abandonAudioFocusRequest(focus); publish(); });
                    next.setOnErrorListener((p, what, extra) -> { stop(); library.emit(cloud, "notice", "This track could not be played."); library.emit(cloud, "audioState", emptyState()); return true; });
                    play();
                } catch (Exception e) { stop(); throw e; }
                break;
            case "pause": if (player != null && player.isPlaying()) player.pause(); break;
            case "resume": if (player != null) play(); break;
            case "seek": if (player != null) player.seekTo((int) (args.getDouble("position") * 1000)); break;
            case "stop": stop(); break;
            case "state": break;
            default: throw new IOException("Unknown player control.");
        }
        return state();
    }
    private JSONObject emptyState() {
        try { return state(); } catch (Exception e) { return new JSONObject(); }
    }
    private void play() throws IOException {
        if (manager.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) throw new IOException("Audio is in use by another app.");
        player.start();
        handler.removeCallbacks(tick);
        handler.post(tick);
    }
    void stop() {
        handler.removeCallbacks(tick);
        if (player != null) { player.release(); player = null; manager.abandonAudioFocusRequest(focus); }
        if (source != null) FilesLocal.remove(source.getParentFile());
        source = null;
        owner = null;
        track = null;
    }
}
