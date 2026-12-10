package io.github.ferry_mtp.ferry;

/**
 * Host-side check (run by build.sh on the build machine, never packed into the APK): the phone derives the
 * Mac's beacon UUID byte for byte as the Mac does. Same vector as "Mac beacon token" in Sources/ferry-harness.
 */
public final class MacTokenTest {
    public static void main(String[] a) {
        byte[] lt = new byte[32];
        for (int i = 0; i < 32; i++) lt[i] = (byte) i;
        String[][] v = {
                {"0", "7A1F0002-49B3-BD8B-C5FB-72E1F97C33B6"},
                {"1984000", "7A1F0002-7DD6-9580-5896-E3BDC750D89C"},
                {"2000000000", "7A1F0002-6BB3-D46B-9D69-27CE4DC4C92C"},
        };
        int bad = 0;
        for (String[] t : v) {
            String got = MacToken.uuid(lt, Long.parseLong(t[0])).toString();
            if (!got.equalsIgnoreCase(t[1])) { bad++; System.err.println("MacTokenTest FAIL slot " + t[0] + ": " + got + " != " + t[1]); }
        }
        if (MacToken.slot(899_999) != 0 || MacToken.slot(900_000) != 1) { bad++; System.err.println("MacTokenTest FAIL: slot boundaries"); }
        if (bad > 0) System.exit(1);
        System.out.println("MacTokenTest: " + (v.length + 1) + " checks passed (matches the Mac's vector)");
    }
}
