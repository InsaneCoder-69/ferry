package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;

/**
 * Tiny pure-Java QR Code generator (Versions 1-4, Byte mode, EC Level L, ISO 18004) for guest Wi-Fi sharing.
 * Zero external dependencies. Matches `Sources/LinkCore/QrCode.swift` bit-for-bit (tested by QrMatrixTest).
 */
final class QrMatrix {
    private QrMatrix() {}

    static String wifiPayload(String ssid, String password, String security, boolean hidden) {
        String sec = (password == null || password.isEmpty()) ? "nopass"
                : (security != null && security.toUpperCase(java.util.Locale.ROOT).contains("WEP") ? "WEP" : "WPA");
        return "WIFI:T:" + sec + ";S:" + esc(ssid == null ? "" : ssid)
                + ";P:" + esc(password == null ? "" : password) + ";H:" + (hidden ? "true" : "false") + ";;";
    }

    private static String esc(String s) {
        StringBuilder b = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if ("\\;,:\"".indexOf(c) >= 0) b.append('\\');
            b.append(c);
        }
        return b.toString();
    }

    static boolean[][] encode(String text) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        int[][] specs = {
            {1, 21, 19, 7, 17, 0},
            {2, 25, 34, 10, 32, 18},
            {3, 29, 55, 15, 53, 22},
            {4, 33, 80, 20, 78, 26},
        };
        int[] spec = null;
        for (int[] sp : specs) if (bytes.length <= sp[4]) { spec = sp; break; }
        if (spec == null) return null;

        int size = spec[1], dataCW = spec[2], ecCW = spec[3], align = spec[5];
        boolean[] bits = new boolean[dataCW * 8];
        int bi = 0;
        bi = push(bits, bi, 0b0100, 4);
        bi = push(bits, bi, bytes.length, 8);
        for (byte by : bytes) bi = push(bits, bi, by & 0xFF, 8);
        int term = Math.min(4, bits.length - bi);
        bi += term;
        while (bi % 8 != 0) bi++;

        byte[] data = new byte[dataCW];
        int nBytes = bi / 8;
        for (int i = 0; i < nBytes; i++) {
            int v = 0;
            for (int j = 0; j < 8; j++) if (bits[i * 8 + j]) v |= (1 << (7 - j));
            data[i] = (byte) v;
        }
        int pad = 0xEC;
        for (int i = nBytes; i < dataCW; i++) { data[i] = (byte) pad; pad = (pad == 0xEC) ? 0x11 : 0xEC; }

        byte[] ec = reedSolomon(data, ecCW);
        byte[] all = new byte[dataCW + ecCW];
        System.arraycopy(data, 0, all, 0, dataCW);
        System.arraycopy(ec, 0, all, dataCW, ecCW);

        boolean[][] m = new boolean[size][size];
        boolean[][] res = new boolean[size][size];
        finder(m, res, size, 0, 0);
        finder(m, res, size, 0, size - 7);
        finder(m, res, size, size - 7, 0);
        for (int i = 8; i < size - 8; i++) {
            set(m, res, size, 6, i, i % 2 == 0);
            set(m, res, size, i, 6, i % 2 == 0);
        }
        if (align > 0) {
            for (int r = -2; r <= 2; r++)
                for (int c = -2; c <= 2; c++)
                    set(m, res, size, align + r, align + c, Math.max(Math.abs(r), Math.abs(c)) != 1);
        }
        set(m, res, size, size - 8, 8, true);
        for (int i = 0; i <= 8; i++) {
            if (!res[8][i]) set(m, res, size, 8, i, false);
            if (!res[i][8]) set(m, res, size, i, 8, false);
        }
        for (int i = 0; i < 8; i++) {
            if (!res[8][size - 1 - i]) set(m, res, size, 8, size - 1 - i, false);
            if (!res[size - 1 - i][8]) set(m, res, size, size - 1 - i, 8, false);
        }

        int bitIdx = 0, totalBits = all.length * 8;
        boolean up = true;
        for (int col = size - 1; col > 0; col -= 2) {
            if (col == 6) col--;
            for (int step = 0; step < size; step++) {
                int r = up ? (size - 1 - step) : step;
                for (int dx = 0; dx < 2; dx++) {
                    int c = col - dx;
                    if (res[r][c]) continue;
                    boolean dark = false;
                    if (bitIdx < totalBits) {
                        dark = ((all[bitIdx / 8] >> (7 - (bitIdx % 8))) & 1) != 0;
                        bitIdx++;
                    }
                    if ((r + c) % 2 == 0) dark = !dark;
                    m[r][c] = dark;
                }
            }
            up = !up;
        }

        int fmt = 0x77C4;
        for (int i = 0; i < 15; i++) {
            boolean dark = ((fmt >> i) & 1) != 0;
            if (i < 6) m[i][8] = dark;
            else if (i == 6) m[7][8] = dark;
            else if (i == 7) m[8][8] = dark;
            else if (i == 8) m[8][7] = dark;
            else m[8][14 - i] = dark;
            if (i < 8) m[8][size - 1 - i] = dark;
            else m[size - 15 + i][8] = dark;
        }
        return m;
    }

    private static int push(boolean[] bits, int pos, int val, int count) {
        for (int i = count - 1; i >= 0; i--) bits[pos++] = ((val >> i) & 1) != 0;
        return pos;
    }

    private static void set(boolean[][] m, boolean[][] res, int size, int r, int c, boolean dark) {
        if (r >= 0 && r < size && c >= 0 && c < size) { m[r][c] = dark; res[r][c] = true; }
    }

    private static void finder(boolean[][] m, boolean[][] res, int size, int r0, int c0) {
        for (int r = -1; r <= 7; r++) {
            for (int c = -1; c <= 7; c++) {
                boolean in = r >= 0 && r <= 6 && c >= 0 && c <= 6;
                boolean dark = in && (r == 0 || r == 6 || c == 0 || c == 6 || (r >= 2 && r <= 4 && c >= 2 && c <= 4));
                set(m, res, size, r0 + r, c0 + c, dark);
            }
        }
    }

    private static int gfMul(int a, int b) {
        int x = a & 0xFF, y = b & 0xFF, r = 0;
        for (int i = 0; i < 8; i++) {
            if ((y & 1) != 0) r ^= x;
            x <<= 1;
            if ((x & 0x100) != 0) x ^= 0x11D;
            y >>= 1;
        }
        return r & 0xFF;
    }

    private static byte[] reedSolomon(byte[] data, int ecCount) {
        int[] gen = {1};
        int root = 1;
        for (int k = 0; k < ecCount; k++) {
            int[] next = new int[gen.length + 1];
            for (int i = 0; i < gen.length; i++) {
                next[i] ^= gen[i];
                next[i + 1] ^= gfMul(gen[i], root);
            }
            gen = next;
            root = gfMul(root, 2);
        }
        int[] rem = new int[ecCount];
        for (byte by : data) {
            int factor = (by & 0xFF) ^ rem[0];
            System.arraycopy(rem, 1, rem, 0, ecCount - 1);
            rem[ecCount - 1] = 0;
            for (int i = 0; i < ecCount; i++) {
                rem[i] ^= gfMul(gen[i + 1], factor);
            }
        }
        byte[] out = new byte[ecCount];
        for (int i = 0; i < ecCount; i++) out[i] = (byte) rem[i];
        return out;
    }
}
