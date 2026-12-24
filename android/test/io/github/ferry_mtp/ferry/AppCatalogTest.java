package io.github.ferry_mtp.ferry;

public class AppCatalogTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("AppCatalogTest FAIL " + what); } }

    public static void main(String[] a) {
        AppCatalog.IconCache c = new AppCatalog.IconCache(3, 100);
        check(c.put("a", new byte[40]), "put a");
        check(c.put("b", new byte[40]), "put b");
        c.get("a"); // touch a -> b is oldest
        check(c.put("c", new byte[40]), "put c evicts b by byte cap");
        check(c.get("b") == null && c.get("a") != null && c.get("c") != null, "LRU kept a & c");
        check(c.totalBytes <= 100, "byte cap honored: " + c.totalBytes);
        check(!c.put("big", new byte[AppCatalog.MAX_SINGLE_ICON_BYTES + 1]), "oversized icon rejected");
        c.clear();
        check(c.size() == 0 && c.totalBytes == 0, "clear frees all");
        System.out.println("AppCatalogTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
