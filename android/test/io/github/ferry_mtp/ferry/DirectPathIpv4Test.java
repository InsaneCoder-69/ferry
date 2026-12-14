package io.github.ferry_mtp.ferry;

import java.io.File;
import java.net.InetSocketAddress;
import java.util.Arrays;

/**
 * A phone on an IPv4-only network (many mobile carriers' Wi-Fi hotspots, some home routers): sending one datagram to
 * an IPv6 candidate must come back as "not sent", never as an exception that ends the direct path's thread. Java
 * throws UnsupportedAddressTypeException (a RuntimeException) there; DirectPath.send caught only IOException before.
 *
 * Runs itself again in a child JVM with -Djava.net.preferIPv4Stack=true, so the IPv4-only case is tested on every
 * machine, dual-stack ones included.
 */
public class DirectPathIpv4Test {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("DirectPathIpv4Test FAIL " + what); } }

    public static void main(String[] a) throws Exception {
        boolean v4only = Boolean.getBoolean("java.net.preferIPv4Stack");
        try (DirectPath p = new DirectPath(DirectPath.ROLE_PHONE, 0)) {
            InetSocketAddress v6 = DirectPath.socketAddress(DirectPath.parseIp("2001:db8::1"), 9);
            InetSocketAddress v4 = DirectPath.socketAddress(DirectPath.parseIp("127.0.0.1"), 9);
            boolean sent6;
            try { sent6 = p.send(new byte[]{1, 2, 3}, v6); check(true, "IPv6 send returned"); }
            catch (Throwable t) { sent6 = false; check(false, "IPv6 send threw " + t); }
            if (v4only) check(!sent6, "IPv6 send on an IPv4-only stack reports not sent");
            check(p.send(new byte[]{1, 2, 3}, v4), "IPv4 send still works");
            // STUN to an IPv6 server on an IPv4-only stack: times out (null) instead of throwing.
            try { InetSocketAddress r = p.stun(v6, 300); check(r == null, "STUN to an unreachable IPv6 server gives null"); }
            catch (Throwable t) { check(false, "STUN to IPv6 threw " + t); }
        }
        int childBad = 0;
        if (!v4only && !Arrays.asList(a).contains("--no-child")) {
            String java = System.getProperty("java.home") + File.separator + "bin" + File.separator + "java";
            Process c = new ProcessBuilder(java, "-Djava.net.preferIPv4Stack=true", "-cp", System.getProperty("java.class.path"),
                    DirectPathIpv4Test.class.getName()).inheritIO().start();
            childBad = c.waitFor();
            check(childBad == 0, "IPv4-only child run");
        }
        System.out.println("DirectPathIpv4Test" + (v4only ? " (IPv4-only stack)" : "") + ": " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
