package io.github.ferry_mtp.ferry;

/** P1.14 C: with USB tethering on, the link belongs on the cable. Pure Java (CableRouteTest). */
final class CableRoute {
    private CableRoute() {}

    /** The Mac asked ("cable_ip") to move the link to its address on the tether: move when the session is elsewhere. */
    static boolean shouldMove(String curPeer, boolean curOverUsb, String ip) {
        if (ip == null || ip.isEmpty() || curOverUsb) return false;
        if (!isPrivateV4(ip)) return false;                    // only a local tether address, never anywhere else
        return curPeer == null || !curPeer.equals(ip);
    }

    static boolean isPrivateV4(String ip) {
        String[] p = ip.split("\\.");
        if (p.length != 4) return false;
        int[] v = new int[4];
        try { for (int i = 0; i < 4; i++) { v[i] = Integer.parseInt(p[i]); if (v[i] < 0 || v[i] > 255) return false; } }
        catch (NumberFormatException e) { return false; }
        return v[0] == 10 || (v[0] == 172 && v[1] >= 16 && v[1] <= 31) || (v[0] == 192 && v[1] == 168);
    }
}
