package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/** Plan step 6: an update installs only when signed exactly like the installed Ferry; the pin matches the docs. */
public class SignerPinTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("SignerPinTest FAIL " + what); } }
    static List<String> l(String... s) { return Arrays.asList(s); }

    public static void main(String[] a) throws Exception {
        check(SignerPin.sha256("abc".getBytes(StandardCharsets.US_ASCII)).equals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "SHA-256 vector");
        String R = SignerPin.RELEASE, D = "aa".repeat(32), E = "bb".repeat(32);
        check(R.length() == 64 && R.matches("[0-9a-f]+"), "release pin is 64 lowercase hex");
        // The pin in the app and in docs/release-cert.sha256 (which scripts/check-apk-signer.sh enforces) are the same.
        Path doc = Paths.get("../docs/release-cert.sha256");
        if (!Files.exists(doc)) doc = Paths.get("docs/release-cert.sha256");
        check(Files.exists(doc) && SignerPin.norm(new String(Files.readAllBytes(doc), StandardCharsets.US_ASCII)).equals(R), "app pin equals docs/release-cert.sha256");

        check(SignerPin.sameSigner(l(R), l(R)), "release over release: install");
        check(SignerPin.sameSigner(l(D), l(D)), "debug over debug (a developer's phone): install");
        check(!SignerPin.sameSigner(l(D), l(R)), "debug APK over a release install: refused");
        check(!SignerPin.sameSigner(l(E), l(R)), "another key over a release install: refused");
        check(!SignerPin.sameSigner(l(R), l(D)), "release APK over a debug install: refused (Android would refuse too)");
        check(!SignerPin.sameSigner(Collections.emptyList(), l(R)), "unsigned or unreadable APK: refused");
        check(!SignerPin.sameSigner(l(R), Collections.emptyList()), "own certificate unreadable: refused");
        check(!SignerPin.sameSigner(l(R, E), l(R)), "an extra signer: refused");
        check(SignerPin.sameSigner(l(R.toUpperCase().replaceAll("(..)(?!$)", "$1:")), l(R)), "colon and case forms are the same certificate");
        check(SignerPin.describe(l(R)).equals("release key") && SignerPin.describe(l(E)).startsWith("another key (bbbb"), "log wording");
        System.out.println("SignerPinTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
