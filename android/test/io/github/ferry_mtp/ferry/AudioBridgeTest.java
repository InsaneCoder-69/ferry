package io.github.ferry_mtp.ferry;

public class AudioBridgeTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("AudioBridgeTest FAIL " + what); } }

    public static void main(String[] a) {
        short[] vec = {0, 1200, 3400, 5200, 4100, 1000, -1500, -4200, -6000, -2100, 0, 800};
        AudioBridge.State enc = new AudioBridge.State(0, 0);
        byte[] adpcm = AudioBridge.encodeAdpcm(vec, enc);
        check(adpcm.length == (vec.length + 1) / 2, "4:1 compression");
        byte[] pkt = AudioBridge.packPacket(AudioBridge.DIR_PHONE_TO_MAC, 16000, 7, 0, 0, adpcm);
        check(pkt.length == AudioBridge.HEADER_BYTES + adpcm.length && pkt[0] == 1 && pkt[1] == 1 && pkt[2] == 1, "packet header valid");
        AudioBridge.State dec = new AudioBridge.State(0, 0);
        short[] out = AudioBridge.decodeAdpcm(adpcm, vec.length, dec);
        check(out.length == vec.length, "decoded length matches");

        AudioBridge.JitterBuffer jb = new AudioBridge.JitterBuffer(16000, 60);
        short[] overflow = new short[jb.maxSamples + 200];
        jb.push(overflow);
        check(jb.available() == jb.maxSamples && jb.dropped == 200, "jitter buffer strictly bounded to 60 ms");
        check(jb.pop(100).length == 100, "pop works");
        jb.clear();
        check(jb.available() == 0, "clear frees jitter buffer");
        System.out.println("AudioBridgeTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
