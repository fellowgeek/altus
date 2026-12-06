package cloud.altus.android;

import android.content.Context;
import androidx.annotation.Keep;
import com.google.android.gms.cast.CastMediaControlIntent;
import com.google.android.gms.cast.framework.*;
import java.util.List;

@Keep
public final class CastProvider implements OptionsProvider {
    @Override public CastOptions getCastOptions(Context context) {
        return new CastOptions.Builder().setReceiverApplicationId(CastMediaControlIntent.DEFAULT_MEDIA_RECEIVER_APPLICATION_ID)
                .setStopReceiverApplicationWhenEndingSession(true).build();
    }

    @Override public List<SessionProvider> getAdditionalSessionProviders(Context context) { return null; }
}
