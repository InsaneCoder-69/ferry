package io.github.ferry_mtp.ferry;
import java.util.*;
/** Host run of the phone's real Link.join and Link.open against the Mac's real LinkServer (ferry-harness serve mode). */
public final class JoinE2E {
  public static void main(String[] a) throws Exception {
    int port = Integer.parseInt(a[0]);
    Map<String,String> prefs = new HashMap<>();
    Keyring.Store st = new Keyring.Store() { public String get(String k) { return prefs.get(k); } public void put(String k, String v) { if (v == null) prefs.remove(k); else prefs.put(k, v); } };
    Keyring kr = new Keyring(st, "java-phone", "Java Phone");
    Link j = new Link(); j.port = port;
    j.join("127.0.0.1", kr, (sas, mac) -> System.out.println("JAVA number " + sas + " from " + mac));
    System.out.println("JAVA joined " + j.macName + " (" + j.macId + "), secret " + (j.newSecret != null ? j.newSecret.length : 0) + " bytes, devices " + kr.list().live().size());
    j.close();
    // Resume with a wrong saved secret first: the keyring's derived secret must be the one that works.
    Link r = new Link(); r.port = port; r.keyring = kr;
    r.open("127.0.0.1", "java-phone", "Java Phone", null, new byte[32]);
    System.out.println("JAVA resumed with " + r.macName + " (" + r.macId + ")");
    final String[] heard = {null};
    Thread t = new Thread(() -> { try { r.run(new Link.Listener() {
        public void onMessage(org.json.JSONObject m) { if ("keyring".equals(m.optString("t"))) heard[0] = m.optString("list"); }
        public void onChunk(int f, byte[] d, int o, int n) {} }); } catch (Exception e) { } });
    t.start(); Thread.sleep(1500);
    Keyring.KList l = Keyring.KList.parse(heard[0]);
    System.out.println("JAVA heard the Mac's list: " + (l != null) + ", it holds this phone: " + (l != null && l.member("java-phone") != null));
    r.close();
    if (l == null || l.member("java-phone") == null || kr.list().member(j.macId) == null) { System.out.println("JAVA FAILED"); System.exit(1); }
    System.out.println("JAVA OK");
  }
}