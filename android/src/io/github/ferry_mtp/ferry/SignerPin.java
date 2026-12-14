package io.github.ferry_mtp.ferry;

import java.security.MessageDigest;
import java.util.Collection;
import java.util.Locale;
import java.util.TreeSet;

/**
 * Plan step 6: an update APK is installed only when it is signed by exactly the certificate(s) this installed Ferry is
 * signed by. Android refuses another key at install time too, but only after Ferry has handed the file to the system
 * (and, on some phones, after a maker's scan screen); checking first means a swapped APK is refused quietly, with a
 * clear line in the log, and nothing is shown to the person. Pure logic for the host tests (SignerPinTest).
 */
final class SignerPin {
    private SignerPin() {}

    /** The project's release certificate, SHA-256 (same value as docs/release-cert.sha256; SignerPinTest checks). */
    static final String RELEASE = "58b1ff8cc496a6cb92176be3a2878b243caa6ae563922dbbd6e93bfaef698fd3";

    static String sha256(byte[] cert) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(cert);
            StringBuilder b = new StringBuilder();
            for (byte x : d) b.append(String.format(Locale.ROOT, "%02x", x));
            return b.toString();
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    static String norm(String hex) { return hex == null ? "" : hex.replace(":", "").replace(" ", "").trim().toLowerCase(Locale.ROOT); }

    /** True only when both sets are non-empty and equal (after normalising the hex). */
    static boolean sameSigner(Collection<String> apk, Collection<String> own) {
        TreeSet<String> a = new TreeSet<>(), o = new TreeSet<>();
        for (String s : apk) if (!norm(s).isEmpty()) a.add(norm(s));
        for (String s : own) if (!norm(s).isEmpty()) o.add(norm(s));
        return !a.isEmpty() && a.equals(o);
    }

    /** A short name for the log: "release key", "another key" or "debug or test key". */
    static String describe(Collection<String> certs) {
        for (String s : certs) if (norm(s).equals(RELEASE)) return "release key";
        return certs.isEmpty() ? "no certificate" : "another key (" + norm(certs.iterator().next()).substring(0, Math.min(16, norm(certs.iterator().next()).length())) + "…)";
    }
}
