package io.github.ferry_mtp.ferry;

import java.security.MessageDigest;

/** Same vectors as RelayToken.vectors in Sources/LinkCore/RelayToken.swift. */
public class RelayTokenTest {
    public static void main(String[] a) throws Exception {
        // secret (hex, fake), room id, auth token (hex), SHA-256 of the token (what the relay room stores)
        String[][] v = {
            {"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
             "5169cd916fcd63e48ab30629b087f79e",
             "7b7eb3ff348eed81b75ffeb60b125c8d6063125cb53202d8e9a0ed10ebebea07",
             "7ec193339ad4fe3626557190b4f16f553de6e954dcc8ee73e7b85897374cd472"},
            {"abababababababababababababababababababababababababababababababab",
             "5948e20cad7d3709cfb8d05018630296",
             "a531b32803ca89ee394a6c50717978fb7d2b27b7a738543bb630c1db269985e7",
             "4fb71718709513f72b303f94cb3c87646dd9b79949e3939f932640a3aa376838"},
        };
        int bad = 0, n = 0;
        for (String[] t : v) {
            byte[] secret = LinkCrypto.hex(t[0]);
            String room = RelayToken.roomId(secret);
            String token = RelayToken.hex(RelayToken.authToken(secret));
            String header = RelayToken.authHeader(secret);
            String hash = RelayToken.hex(MessageDigest.getInstance("SHA-256").digest(RelayToken.authToken(secret)));
            String[][] checks = {{"room id", room, t[1]}, {"auth token", token, t[2]}, {"auth header", header, t[2]},
                                 {"token hash", hash, t[3]}};
            for (String[] c : checks) {
                n++;
                if (!c[1].equals(c[2])) { bad++; System.out.println("RelayTokenTest FAIL " + c[0] + "\n  got  " + c[1] + "\n  want " + c[2]); }
            }
        }
        if (bad > 0) { System.out.println("RelayTokenTest: " + bad + " failed"); System.exit(1); }
        System.out.println("RelayTokenTest: " + n + " checks passed (matches the Mac's vectors)");
    }
}
