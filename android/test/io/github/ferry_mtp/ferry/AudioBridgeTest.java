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

        byte[] pcmBytes = AudioBridge.encodePcm16(vec);
        check(pcmBytes.length == vec.length * 2, "pcm16 2 bytes per sample");
        byte[] pcmPkt = AudioBridge.packPacket(AudioBridge.DIR_PHONE_TO_MAC, AudioBridge.CODEC_PCM16_MONO, 48000, 9, 0, 0, pcmBytes);
        check(pcmPkt[2] == AudioBridge.CODEC_PCM16_MONO && pcmPkt.length == AudioBridge.HEADER_BYTES + pcmBytes.length, "pcm16 packet header valid");
        short[] pcmBack = AudioBridge.decodePcm16(pcmBytes);
        boolean exact = pcmBack.length == vec.length;
        for (int i = 0; exact && i < vec.length; i++) if (pcmBack[i] != vec[i]) exact = false;
        check(exact, "pcm16 lossless round-trip");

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
