package cloud.altus.android;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import org.json.JSONObject;

/** One atomic pairing record binds the token, device cache and account to its HTTPS server. */
final class Vault {
    private static final String ALIAS = "altus.pairing.v1";
    private final SharedPreferences prefs;
    Vault(Context context) { prefs = context.getSharedPreferences("connection", Context.MODE_PRIVATE); }
    String server() { return prefs.getString("server", ""); }

    private SecretKey key(boolean create) throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        if (store.containsAlias(ALIAS)) return (SecretKey) store.getKey(ALIAS, null);
        if (!create) throw new java.security.UnrecoverableKeyException("The saved device key is unavailable.");
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
        return generator.generateKey();
    }

    JSONObject load() throws Exception {
        if (!prefs.contains("pairing")) return null;
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key(false), new GCMParameterSpec(128, Base64.decode(prefs.getString("iv", ""), Base64.NO_WRAP)));
        cipher.updateAAD(server().getBytes(StandardCharsets.UTF_8));
        return new JSONObject(new String(cipher.doFinal(Base64.decode(prefs.getString("pairing", ""), Base64.NO_WRAP)), StandardCharsets.UTF_8));
    }

    void save(String server, JSONObject pairing) throws Exception {
        SharedPreferences.Editor edit = prefs.edit().clear().putString("server", server);
        if (pairing != null) {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, key(true));
            cipher.updateAAD(server.getBytes(StandardCharsets.UTF_8));
            edit.putString("pairing", Base64.encodeToString(cipher.doFinal(pairing.toString().getBytes(StandardCharsets.UTF_8)), Base64.NO_WRAP));
            edit.putString("iv", Base64.encodeToString(cipher.getIV(), Base64.NO_WRAP));
        }
        if (!edit.commit()) throw new IOException("Could not save the connection on this device.");
    }
}
