package io.github.ferry_mtp.ferry;

import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/**
 * Encrypts long-term secrets stored in SharedPreferences using an AndroidKeyStore AES-256-GCM key.
 * Transparently reads and migrates legacy plaintext entries so existing pairings never break across updates.
 * Falls back safely to plaintext only if a device's Keystore provider is unavailable.
 */
final class SecretBox {
    private static final String ALIAS = "ferry.prefs.v1";
    private static final String PREFIX = "ks1:";
    private static final int IV_LEN = 12;
    private static final int TAG_BITS = 128;

    private SecretBox() {}

    static String get(SharedPreferences p, String key) {
        String raw = p.getString(key, null);
        if (raw == null) return null;
        if (!raw.startsWith(PREFIX)) {
            // Legacy plaintext entry: transparently seal it under Keystore on next access.
            String sealed = seal(raw);
            if (sealed != null) p.edit().putString(key, sealed).apply();
            return raw;
        }
        return open(raw);
    }

    static void put(SharedPreferences.Editor e, String key, String value) {
        if (value == null) { e.remove(key); return; }
        String sealed = seal(value);
        e.putString(key, sealed != null ? sealed : value);
    }

    private static SecretKey masterKey() {
        try {
            KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
            ks.load(null);
            if (ks.containsAlias(ALIAS)) {
                KeyStore.Entry entry = ks.getEntry(ALIAS, null);
                if (entry instanceof KeyStore.SecretKeyEntry) return ((KeyStore.SecretKeyEntry) entry).getSecretKey();
            }
            KeyGenerator kg = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
            kg.init(new KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build());
            return kg.generateKey();
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static String seal(String plain) {
        try {
            SecretKey k = masterKey();
            if (k == null) return null;
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, k);
            byte[] iv = c.getIV();
            byte[] ct = c.doFinal(plain.getBytes(StandardCharsets.UTF_8));
            byte[] out = new byte[iv.length + ct.length];
            System.arraycopy(iv, 0, out, 0, iv.length);
            System.arraycopy(ct, 0, out, iv.length, ct.length);
            return PREFIX + Base64.encodeToString(out, Base64.NO_WRAP);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static String open(String wrapped) {
        try {
            SecretKey k = masterKey();
            if (k == null) return null;
            byte[] all = Base64.decode(wrapped.substring(PREFIX.length()), Base64.NO_WRAP);
            if (all.length <= IV_LEN) return null;
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, k, new GCMParameterSpec(TAG_BITS, all, 0, IV_LEN));
            return new String(c.doFinal(all, IV_LEN, all.length - IV_LEN), StandardCharsets.UTF_8);
        } catch (Throwable ignored) {
            return null;
        }
    }
}
