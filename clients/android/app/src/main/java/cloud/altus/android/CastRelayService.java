package cloud.altus.android;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.os.IBinder;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;

/** The receiver continues to request audio from this process after the screen turns off. */
public final class CastRelayService extends Service {
    private static final String CHANNEL = "cast-audio";
    static final long LEASE_MILLIS = 10 * 60 * 1000;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable expired = this::stopSelf;
    private PowerManager.WakeLock wakeLock;

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        NotificationManager notifications = getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL, "Cast audio", NotificationManager.IMPORTANCE_LOW));
        PendingIntent open = PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class),
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        String speaker = intent.getStringExtra("speaker");
        Notification notification = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_media_play)
                .setContentTitle("Casting music")
                .setContentText("Sending audio to " + speaker)
                .setContentIntent(open)
                .setCategory(Notification.CATEGORY_TRANSPORT)
                .setOngoing(true)
                .build();
        startForeground(1, notification);
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Altus:CastAudio");
            wakeLock.setReferenceCounted(false);
        }
        // Bound the lease even if a receiver disappears without sending a final media status.
        wakeLock.acquire(LEASE_MILLIS);
        main.removeCallbacks(expired);
        main.postDelayed(expired, LEASE_MILLIS);
        return START_NOT_STICKY;
    }

    @Override public void onDestroy() {
        main.removeCallbacks(expired);
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }

    @Override public IBinder onBind(Intent intent) { return null; }
}
