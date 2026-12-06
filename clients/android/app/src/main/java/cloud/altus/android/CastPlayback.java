package cloud.altus.android;

import android.content.Intent;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import androidx.fragment.app.FragmentManager;
import androidx.mediarouter.app.MediaRouteChooserDialogFragment;
import androidx.mediarouter.app.MediaRouteControllerDialogFragment;
import com.google.android.gms.cast.*;
import com.google.android.gms.cast.framework.*;
import com.google.android.gms.cast.framework.media.RemoteMediaClient;
import com.google.android.gms.common.api.PendingResult;
import java.io.IOException;
import java.util.*;
import org.json.*;
import static cloud.altus.android.FilesLocal.json;

final class CastPlayback implements SessionManagerListener<CastSession> {
    interface Listener {
        void connected();
        void disconnected();
        void status(long id, long position, long duration, boolean playing, boolean ended, boolean failed);
        void castError(String message);
    }

    private final MainActivity activity;
    private final Library library;
    private final Listener listener;
    private final Handler main = new Handler(Looper.getMainLooper());
    private CastContext context;
    private CastSession session;
    private RemoteMediaClient remote;
    private CastAudioRelay relay;
    private boolean closed;
    private String queueID;
    private String submittedID;
    private boolean submittingLoad;
    private boolean preparing;
    private Boolean pendingPlay;
    private Long pendingSeek;
    private long observedID;
    private long lastTrackID;
    private boolean serviceActive;
    private long nextServiceRefresh;
    private boolean connecting;
    private final RemoteMediaClient.Callback callback = new RemoteMediaClient.Callback() {
        @Override public void onStatusUpdated() { report(); }
    };
    private final RemoteMediaClient.ProgressListener progress = (position, duration) -> report();

    CastPlayback(MainActivity activity, Library library, Listener listener) {
        this.activity = activity;
        this.library = library;
        this.listener = listener;
    }

    void showDevices() {
        CastContext.getSharedInstance(activity, library.files).addOnSuccessListener(cast -> {
            if (closed || activity.isFinishing()) return;
            if (context == null) {
                context = cast;
                context.getSessionManager().addSessionManagerListener(this, CastSession.class);
                attach(context.getSessionManager().getCurrentCastSession());
                if (isConnected()) listener.connected();
            }
            FragmentManager dialogs = activity.getSupportFragmentManager();
            if (dialogs.isStateSaved() || dialogs.findFragmentByTag("cast-devices") != null) return;
            if (isConnected()) {
                new MediaRouteControllerDialogFragment().show(dialogs, "cast-devices");
            } else {
                MediaRouteChooserDialogFragment chooser = new MediaRouteChooserDialogFragment();
                chooser.setRouteSelector(context.getMergedSelector());
                chooser.show(dialogs, "cast-devices");
            }
        }).addOnFailureListener(error -> {
            if (!closed) listener.castError("Google Cast is unavailable. Check Google Play services and try again.");
        });
    }

    boolean isConnected() { return session != null && session.isConnected() && remote != null; }
    boolean isConnecting() { return connecting; }
    String deviceName() {
        return session != null && session.getCastDevice() != null ? session.getCastDevice().getFriendlyName() : "Cast device";
    }

    private void attach(CastSession next) {
        if (remote != null) {
            remote.unregisterCallback(callback);
            remote.removeProgressListener(progress);
        }
        session = next;
        remote = next == null ? null : next.getRemoteMediaClient();
        if (remote != null) {
            remote.registerCallback(callback);
            remote.addProgressListener(progress, 500);
        }
    }

    private void report() {
        if (remote == null || queueID == null || preparing) return;
        MediaStatus status = remote.getMediaStatus();
        MediaInfo info = remote.getMediaInfo();
        JSONObject data = info == null ? null : info.getCustomData();
        if (status == null || data == null || !queueID.equals(data.optString("altusQueue"))) {
            if (observedID != 0 && observedID == lastTrackID && status == null) {
                setRelayService(false);
                listener.status(observedID, 0, 0, false, true, false);
                observedID = 0;
            }
            return;
        }
        observedID = data.optLong("id");
        int idle = status.getPlayerState() == MediaStatus.PLAYER_STATE_IDLE ? status.getIdleReason() : 0;
        boolean ended = idle == MediaStatus.IDLE_REASON_FINISHED;
        if (ended && (observedID != lastTrackID || status.getLoadingItemId() != MediaQueueItem.INVALID_ITEM_ID)) return;
        if (idle != 0 || remote.isPaused()) setRelayService(false);
        else if (relay != null && remote.isPlaying()) setRelayService(true);
        listener.status(observedID, Math.max(0, remote.getApproximateStreamPosition()),
                Math.max(0, remote.getStreamDuration()), remote.isPlaying() || remote.isBuffering(),
                ended, idle == MediaStatus.IDLE_REASON_ERROR);
    }

    private void setRelayService(boolean active) {
        long now = SystemClock.elapsedRealtime();
        Intent intent = new Intent(activity, CastRelayService.class);
        if (active) {
            if (now < nextServiceRefresh) return;
            nextServiceRefresh = now + CastRelayService.LEASE_MILLIS / 2;
            try { activity.startForegroundService(intent.putExtra("speaker", deviceName())); }
            catch (IllegalStateException e) { return; } // Android can restrict a resume initiated in the background.
        } else {
            nextServiceRefresh = 0;
            if (!serviceActive) return;
            activity.stopService(intent);
        }
        serviceActive = active;
    }

    void load(Cloud cloud, List<JSONObject> tracks, boolean loop, long position, boolean playing) {
        if (relay != null) { relay.stop(); relay = null; }
        queueID = UUID.randomUUID().toString();
        preparing = true;
        pendingPlay = null;
        pendingSeek = null;
        observedID = 0;
        lastTrackID = loop ? 0 : tracks.get(tracks.size() - 1).optLong("ID");
        String tag = queueID;
        java.net.InetAddress peer = session == null || session.getCastDevice() == null ? null : session.getCastDevice().getInetAddress();
        if (!serviceActive) nextServiceRefresh = 0;
        setRelayService(playing && peer != null);
        library.files.execute(() -> {
            CastAudioRelay local = null;
            try {
                local = new CastAudioRelay(peer, tracks, cloud, library);
                local.start();
            } catch (Exception e) {
                if (local != null) local.stop();
                local = null;
            }
            CastAudioRelay ready = local;
            main.post(() -> {
                if (!tag.equals(queueID) || cloud.retired) {
                    if (ready != null) ready.stop();
                    return;
                }
                relay = ready;
                if (ready == null) setRelayService(false);
                loadBatch(cloud, tracks, 0, loop, position, playing, tag);
            });
        });
    }

    // The Cast protocol limits a message to 64 KB. Append each batch after its predecessor is accepted.
    private void loadBatch(Cloud cloud, List<JSONObject> tracks, int start, boolean loop, long position, boolean playing, String tag) {
        int end = Math.min(tracks.size(), start + 24);
        CastAudioRelay local = relay;
        library.files.execute(() -> {
            try {
                JSONObject tickets = null;
                if (local == null) {
                    JSONArray ids = new JSONArray();
                    for (JSONObject track : tracks.subList(start, end)) ids.put(track.getLong("ID"));
                    JSONObject reply = cloud.api(Cloud.API + "cast/tickets", "POST", json("ids", ids).toString());
                    JSONObject body = reply.getJSONObject("body").optJSONObject("data");
                    tickets = body == null ? null : body.optJSONObject("tracks");
                    if (reply.optInt("status") != 200 || tickets == null)
                        throw new IOException("Could not serve the track over Wi-Fi or obtain a Cast link from Altus.");
                }
                List<MediaQueueItem> items = new ArrayList<>();
                for (JSONObject track : tracks.subList(start, end)) {
                    long id = track.getLong("ID");
                    String url, type;
                    if (local != null) {
                        CastAudioRelay.Track source = local.track(id);
                        url = local.url(source);
                        type = source.type;
                    } else {
                        JSONObject ticket = tickets.optJSONObject(Long.toString(id));
                        if (ticket == null) throw new IOException("A queued track is unavailable. Reopen the folder and try again.");
                        url = cloud.request(Cloud.API + "cast/media").build().url().newBuilder()
                                .encodedQuery(ticket.getString("query")).build().toString();
                        type = ticket.getString("type");
                    }
                    items.add(queueItem(id, track.getString("NAME"), url, type, tag));
                }
                main.post(() -> {
                    if (!tag.equals(queueID) || remote == null || cloud.retired) return;
                    PendingResult<RemoteMediaClient.MediaChannelResult> request;
                    if (start == 0) {
                        submittedID = tag;
                        submittingLoad = true;
                        request = remote.load(queueLoad(items, loop, position, playing));
                    } else {
                        request = remote.queueInsertItems(items.toArray(new MediaQueueItem[0]), MediaQueueItem.INVALID_ITEM_ID, null);
                    }
                    request.setResultCallback(result -> {
                        if (!tag.equals(queueID)) return;
                        if (start == 0 && result.getStatus().isSuccess()) {
                            preparing = false;
                            if (pendingSeek != null) control("seek", pendingSeek);
                            if (pendingPlay != null) control(pendingPlay ? "resume" : "pause", 0);
                            report();
                        }
                        if (start == 0) submittingLoad = false;
                        if (!result.getStatus().isSuccess()) {
                            listener.castError("The Cast device could not load the queue. Check that it can reach your Altus server.");
                        } else if (end < tracks.size()) {
                            loadBatch(cloud, tracks, end, loop, position, playing, tag);
                        }
                    });
                });
            } catch (Exception e) {
                main.post(() -> { if (tag.equals(queueID)) listener.castError(e.getLocalizedMessage()); });
            }
        });
    }

    static MediaQueueItem queueItem(long id, String title, String url, String type, String tag) throws JSONException {
        MediaMetadata metadata = new MediaMetadata(MediaMetadata.MEDIA_TYPE_MUSIC_TRACK);
        metadata.putString(MediaMetadata.KEY_TITLE, title);
        MediaInfo info = new MediaInfo.Builder(url).setContentUrl(url).setStreamType(MediaInfo.STREAM_TYPE_BUFFERED)
                .setContentType(type).setMetadata(metadata).setCustomData(json("altusQueue", tag, "id", id)).build();
        return new MediaQueueItem.Builder(info).setAutoplay(true).setPreloadTime(30).build();
    }

    static MediaLoadRequestData queueLoad(List<MediaQueueItem> items, boolean loop, long position, boolean playing) {
        MediaQueueData queue = new MediaQueueData.Builder().setQueueType(MediaQueueData.MEDIA_QUEUE_TYPE_PLAYLIST)
                .setItems(items).setStartIndex(0).setStartTime(position)
                .setRepeatMode(loop ? MediaStatus.REPEAT_MODE_REPEAT_ALL : MediaStatus.REPEAT_MODE_REPEAT_OFF).build();
        return new MediaLoadRequestData.Builder().setQueueData(queue).setCurrentTime(position).setAutoplay(playing).build();
    }

    void control(String action, long position) {
        if (remote == null || queueID == null) return;
        if (preparing) {
            if (action.equals("seek")) pendingSeek = position;
            else pendingPlay = action.equals("resume");
            return;
        }
        if (!queueID.equals(submittedID) || !ownsMedia()) return;
        switch (action) {
            case "pause": remote.pause(); break;
            case "resume":
                if (!serviceActive) nextServiceRefresh = 0;
                if (relay != null) setRelayService(true);
                remote.play();
                break;
            case "seek": remote.seek(new MediaSeekOptions.Builder().setPosition(position).build()); break;
        }
    }

    private boolean ownsMedia() {
        MediaInfo media = remote == null ? null : remote.getMediaInfo();
        JSONObject data = media == null ? null : media.getCustomData();
        return submittingLoad || (submittedID != null && data != null && submittedID.equals(data.optString("altusQueue")));
    }

    void clear() {
        queueID = null;
        setRelayService(false);
        if (relay != null) { relay.stop(); relay = null; }
        if (remote != null && ownsMedia()) remote.stop();
        submittedID = null;
        submittingLoad = false;
        preparing = false;
        observedID = 0;
    }

    void disconnect() {
        boolean stopReceiver = ownsMedia();
        clear();
        if (isConnected()) context.getSessionManager().endCurrentSession(stopReceiver);
    }

    void close() {
        closed = true;
        clear();
        attach(null);
        if (context != null) context.getSessionManager().removeSessionManagerListener(this, CastSession.class);
    }

    @Override public void onSessionStarted(CastSession next, String id) { attach(next); listener.connected(); connecting = false; }
    @Override public void onSessionResumed(CastSession next, boolean suspended) { attach(next); listener.connected(); report(); }
    @Override public void onSessionEnded(CastSession old, int reason) { connecting = false; attach(null); clear(); listener.disconnected(); }
    @Override public void onSessionResumeFailed(CastSession old, int reason) { onSessionEnded(old, reason); }
    @Override public void onSessionStartFailed(CastSession old, int reason) { connecting = false; listener.castError("Could not connect to the Cast device."); }
    @Override public void onSessionStarting(CastSession next) { connecting = true; }
    @Override public void onSessionResuming(CastSession next, String id) { }
    @Override public void onSessionSuspended(CastSession old, int reason) { }
    @Override public void onSessionEnding(CastSession old) { report(); }
}
