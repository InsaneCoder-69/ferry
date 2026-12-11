package io.github.ferry_mtp.ferry;

import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** SECURITY fix 4: LinkNames matches the Mac (same vector as Sources/ferry-harness/NamesTests.swift) and Bonjour matching. */
public class NamesTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("FAIL: " + what); } }

    public static void main(String[] a) throws Exception {
        byte[] ikm = new byte[38]; for (int i = 0; i < 38; i++) ikm[i] = (byte) (i + 1);
        byte[] t = new byte[64]; java.util.Arrays.fill(t, (byte) 2);
        byte[] sealed = LinkNames.seal("Pixel 8 test", ikm, t, "name-p2m");
        check(RelayToken.hex(sealed).equals("b108f08a7a442a8e79b1e69963e103d021e98ff3fc295299c01b5883"), "vector: " + RelayToken.hex(sealed));
        check("Pixel 8 test".equals(LinkNames.open(sealed, ikm, t, "name-p2m")), "opens");
        check(LinkNames.open(sealed, ikm, t, "name-m2p") == null, "other direction refused");
        byte[] t2 = t.clone(); t2[0] = 3;
        check(LinkNames.open(sealed, ikm, t2, "name-p2m") == null, "other transcript refused");
        byte[] alt = sealed.clone(); alt[0] ^= 1;
        check(LinkNames.open(alt, ikm, t, "name-p2m") == null, "altered refused");
        check(LinkNames.open(new byte[3], ikm, t, "name-p2m") == null && LinkNames.open(null, ikm, t, "x") == null, "short or missing refused");
        String longName = "é".repeat(100);
        String back = LinkNames.open(LinkNames.seal(longName, ikm, t, "x"), ikm, t, "x");
        check("é".repeat(64).equals(back), "cut at 128 bytes between characters");
        check(LinkNames.clip("😀".repeat(40)).equals("😀".repeat(32)), "4-byte characters cut whole");

        // Bonjour: by TXT id; by name only for a service without an id.
        Set<String> fam = new HashSet<>(); fam.add("mac-B");
        check(LinkNames.match("Ferry-1a2b", "mac-A", "mac-A", "Office Mac", fam) == LinkNames.OURS, "own Mac by id, generic name");
        check(LinkNames.match("Ferry-9f00", "mac-B", "mac-A", "Office Mac", fam) == LinkNames.FAMILY, "a Mac of the devices by id");
        check(LinkNames.match("Office Mac", "mac-Z", "mac-A", "Office Mac", fam) == LinkNames.NOT_OURS, "same name, other id: not ours");
        check(LinkNames.match("Office Mac", null, "mac-A", "Office Mac", fam) == LinkNames.OURS, "no TXT id: saved name still matches");
        check(LinkNames.match("Ferry-1a2b", "", "mac-A", "Office Mac", fam) == LinkNames.NOT_OURS, "no id, other name: not ours");
        Map<String, byte[]> txt = new HashMap<>(); txt.put("id", "mac-A".getBytes("UTF-8"));
        check("mac-A".equals(LinkNames.txtId(txt)) && LinkNames.txtId(new HashMap<>()) == null && LinkNames.txtId(null) == null, "txt id read");

        System.out.println("NamesTest: " + n + " checks " + (bad == 0 ? "passed (matches the Mac's vector)" : bad + " FAILED"));
        if (bad > 0) System.exit(1);
    }
}
