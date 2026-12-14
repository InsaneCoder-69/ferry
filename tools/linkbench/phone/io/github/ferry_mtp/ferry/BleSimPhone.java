package io.github.ferry_mtp.ferry;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.UUID;

/**
 * Bench: the phone's end of the Bluetooth side channel's wire format (BleWire, unchanged), the same stdin/stdout
 * protocol as the bench's Swift BleSim. It speaks first (its hello), as BleChannel does after connecting.
 */
public final class BleSimPhone {
    static String hex(byte[] d) { StringBuilder s = new StringBuilder(); for (byte b : d) s.append(String.format("%02x", b)); return s.toString(); }
    static byte[] unhex(String s) { byte[] d = new byte[s.length() / 2]; for (int i = 0; i < d.length; i++) d[i] = (byte) Integer.parseInt(s.substring(2 * i, 2 * i + 2), 16); return d; }
    static String uuidHex(UUID u) { return u.toString().replace("-", ""); }

    public static void main(String[] a) throws Exception {
        byte[] lt = unhex(System.getenv("BLE_LT"));
        int size = Integer.parseInt(System.getenv("BLE_MTU")) - 3;
        byte[] salt = new byte[BleWire.SALT]; new SecureRandom().nextBytes(salt);
        BleWire.Session session = null;
        BleWire.Reassembler re = new BleWire.Reassembler();
        BufferedReader in = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
        System.out.println("P " + hex(BleWire.hello(salt)));
        for (String line; (line = in.readLine()) != null; ) {
            if (line.startsWith("IDS ")) {
                long slot = Long.parseLong(line.substring(4));
                UUID[] u = BleWire.uuids(lt, slot);
                System.out.println("IDS " + uuidHex(u[0]) + " " + uuidHex(u[1]) + " " + uuidHex(u[2]) + " " + uuidHex(BleWire.want(lt, slot)));
            } else if (line.startsWith("P ")) {
                byte[] p = unhex(line.substring(2));
                if (session == null) {
                    byte[] ms = BleWire.parseHello(p);
                    if (ms == null) { System.out.println("REFUSED not a hello"); continue; }
                    session = new BleWire.Session(lt, salt, ms, false);
                    continue;
                }
                try {
                    byte[] m = re.feed(p);
                    if (m != null) System.out.println("GOT " + new String(session.open(m), StandardCharsets.UTF_8));
                } catch (Exception e) { System.out.println("REFUSED " + e.getMessage()); }
            } else if (line.startsWith("SEND ")) {
                byte[] sealed = session == null ? null : session.seal(line.substring(5).getBytes(StandardCharsets.UTF_8));
                if (sealed == null) { System.out.println("SEALREFUSED"); continue; }
                for (byte[] p : BleWire.packets(sealed, size)) System.out.println("P " + hex(p));
            }
            System.out.flush();
        }
    }
}
