package io.github.ferry_mtp.ferry;

public class QrMatrixTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("QrMatrixTest FAIL " + what); } }

    public static void main(String[] a) {
        String p = QrMatrix.wifiPayload("Cafe;Net:5G", "a\\b\"c", "WPA", false);
        check(p.equals("WIFI:T:WPA;S:Cafe\\;Net\\:5G;P:a\\\\b\\\"c;H:false;;"), "escaping matches Swift: " + p);
        check(QrMatrix.wifiPayload("Open", "", "WPA", false).equals("WIFI:T:nopass;S:Open;P:;H:false;;"), "open network");
        boolean[][] m = QrMatrix.encode("WIFI:T:WPA;S:Test;P:1234;;");
        check(m != null && m.length == 25 && m[0].length == 25, "Version 2 matrix");
        check(m != null && m[0][0] && m[0][6] && m[6][0] && m[6][6] && m[3][3], "finder pattern");
        check(QrMatrix.encode("x".repeat(80)) == null, "over cap returns null");
        System.out.println("QrMatrixTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
