package io.github.ferry_mtp.ferry;

import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/** Host-side check of EncoderPick (run by build.sh, not packed): made-up encoder tables, the order Phone Screen tries. */
public final class EncoderPickTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("EncoderPickTest FAIL " + what); } }

    static final List<String> MAC_HEVC = Arrays.asList("hevc", "avc"), MAC_AVC = Collections.singletonList("avc");
    /** Up to maxW x maxH (either way round) at up to maxFps; a rough macroblock-rate limit like real tables. */
    static EncoderPick.Caps table(int maxSide, double maxFps, long maxPixelsPerSec) {
        return new EncoderPick.Caps() {
            public boolean ok(int w, int h, double fps) {
                if (Math.max(w, h) > maxSide || w % 2 != 0 || h % 2 != 0) return false;
                return fps <= 0 || (fps <= maxFps && (long) w * h * fps <= maxPixelsPerSec);
            }
            public double maxFps(int w, int h) { return ok(w, h, 0) ? Math.min(maxFps, maxPixelsPerSec / ((double) w * h)) : 0; }
        };
    }
    static EncoderPick.Enc hw(String name, String mime) {
        return new EncoderPick.Enc(name, mime, true).modes(true, true, false).caps(table(4096, 120, 4096L * 2176 * 60));
    }
    static EncoderPick.Enc sw(String name, String mime) {
        return new EncoderPick.Enc(name, mime, false).modes(false, true, false).caps(table(1920, 30, 1920L * 1080 * 30));
    }

    public static void main(String[] a) {
        int W = 872, H = 1920;
        // A phone with only software HEVC: hardware AVC wins, the software HEVC is never above it.
        List<EncoderPick.Enc> p1 = Arrays.asList(sw("c2.android.hevc.encoder", EncoderPick.HEVC), hw("c2.qti.avc.encoder", EncoderPick.AVC),
                sw("c2.android.avc.encoder", EncoderPick.AVC));
        List<EncoderPick.Choice> r = EncoderPick.rank(p1, MAC_HEVC, W, H, 60, false);
        check(r.get(0).enc.name.equals("c2.qti.avc.encoder") && r.get(0).w == W && r.get(0).h == H && r.get(0).fps == 60, "software HEVC only: hardware AVC first (" + r.get(0) + ")");
        check(r.get(1).enc.name.equals("c2.android.avc.encoder"), "then software AVC before software HEVC (" + r.get(1) + ")");
        // Name says software even if the flag says hardware (an odd vendor table).
        List<EncoderPick.Enc> p1b = Arrays.asList(new EncoderPick.Enc("OMX.google.h264.encoder", EncoderPick.AVC, true).caps(table(4096, 120, Long.MAX_VALUE)),
                hw("OMX.qcom.video.encoder.avc", EncoderPick.AVC));
        check(EncoderPick.rank(p1b, MAC_AVC, W, H, 60, false).get(0).enc.name.equals("OMX.qcom.video.encoder.avc"), "OMX.google.* is software whatever its flag");

        // Hardware HEVC and a Mac that decodes it: HEVC.
        List<EncoderPick.Enc> p2 = Arrays.asList(hw("c2.mtk.avc.encoder", EncoderPick.AVC), hw("c2.mtk.hevc.encoder", EncoderPick.HEVC),
                sw("c2.android.avc.encoder", EncoderPick.AVC));
        r = EncoderPick.rank(p2, MAC_HEVC, W, H, 60, false);
        check(r.get(0).enc.name.equals("c2.mtk.hevc.encoder") && r.get(0).codec().equals("hevc"), "hardware HEVC + Mac hevc: HEVC (" + r.get(0) + ")");
        check(r.get(1).enc.name.equals("c2.mtk.avc.encoder"), "then hardware AVC as the fallback");
        check(r.get(r.size() - 1).enc.name.equals("c2.android.avc.encoder"), "software last");
        // Same phone, a Mac without HEVC (or an old Mac with no "codecs"): AVC, and HEVC is not tried at all.
        for (List<String> mac : Arrays.asList(MAC_AVC, null, Collections.<String>emptyList())) {
            r = EncoderPick.rank(p2, mac, W, H, 60, false);
            check(r.get(0).enc.name.equals("c2.mtk.avc.encoder"), "Mac " + mac + ": AVC (" + r.get(0) + ")");
            boolean anyHevc = false; for (EncoderPick.Choice c : r) anyHevc |= c.codec().equals("hevc");
            check(!anyHevc, "Mac " + mac + ": no HEVC candidate");
        }
        check(EncoderPick.macCodecs(Arrays.asList("hevc")).contains("avc"), "AVC always allowed");

        // Wanted size not supported at 60: a smaller size at 60, never a slower full size first.
        EncoderPick.Enc slow = new EncoderPick.Enc("c2.exynos.h264.encoder", EncoderPick.AVC, true).modes(true, true, true)
                .caps(table(1920, 60, 1280L * 720 * 60));      // a 720p60-class encoder
        r = EncoderPick.rank(Collections.singletonList(slow), MAC_AVC, W, H, 60, false);
        EncoderPick.Choice c = r.get(0);
        check(c.tier == 1 && c.fps == 60 && (long) c.w * c.h * 60 <= 1280L * 720 * 60 && c.w < W && c.h < H && c.w % 16 == 0 && c.h % 16 == 0,
                "unsupported at 60: smaller size at 60 (" + c + ")");
        check(c.lowLatency, "low latency where the encoder has it");
        // Another hardware encoder that runs the full size at 60 beats shrinking.
        r = EncoderPick.rank(Arrays.asList(slow, hw("c2.exynos.hevc.encoder", EncoderPick.HEVC)), MAC_AVC, W, H, 60, false);
        check(r.get(0).enc.name.equals("c2.exynos.h264.encoder") && r.get(0).tier == 1, "Mac avc only: the shrunk AVC (HEVC not allowed)");
        r = EncoderPick.rank(Arrays.asList(slow, hw("c2.exynos.hevc.encoder", EncoderPick.HEVC)), MAC_HEVC, W, H, 60, false);
        check(r.get(0).enc.name.equals("c2.exynos.hevc.encoder") && r.get(0).w == W, "full size at 60 on HEVC beats a shrunk AVC");
        // Full-size hardware AVC at 60 beats a hardware HEVC that can only shrink (speed and size before codec).
        EncoderPick.Enc slowHevc = new EncoderPick.Enc("c2.x.hevc.encoder", EncoderPick.HEVC, true).caps(table(1920, 60, 1280L * 720 * 60));
        r = EncoderPick.rank(Arrays.asList(slowHevc, hw("c2.x.avc.encoder", EncoderPick.AVC)), MAC_HEVC, W, H, 60, false);
        check(r.get(0).enc.name.equals("c2.x.avc.encoder") && r.get(1).enc.name.equals("c2.x.hevc.encoder"), "full-size AVC over shrunk HEVC");
        // Nothing at 60 at any size: the wanted size at the encoder's own rate (at least 30).
        EncoderPick.Enc crawl = new EncoderPick.Enc("c2.y.avc.encoder", EncoderPick.AVC, true).caps(table(1920, 30, Long.MAX_VALUE));
        c = EncoderPick.rank(Collections.singletonList(crawl), MAC_AVC, W, H, 60, false).get(0);
        check(c.tier == 2 && c.w == W && c.h == H && c.fps == 30, "no size at 60: full size at 30 (" + c + ")");
        // Too big outright (max side 1280): the first size that fits.
        EncoderPick.Enc small = new EncoderPick.Enc("c2.z.avc.encoder", EncoderPick.AVC, true).caps(table(1280, 60, Long.MAX_VALUE));
        c = EncoderPick.rank(Collections.singletonList(small), MAC_AVC, W, H, 60, false).get(0);
        check(c.h <= 1280 && c.fps == 60 && c.tier == 1, "size over the encoder's limit: shrinks (" + c + ")");
        // Wanted size not on a 16 grid but the encoder needs it: the 16-grid size, same tier as a shrink.
        EncoderPick.Enc grid = new EncoderPick.Enc("c2.g.hevc.encoder", EncoderPick.HEVC, true).caps(new EncoderPick.Caps() {
            public boolean ok(int w, int h, double fps) { return w % 16 == 0 && h % 16 == 0 && fps <= 60; }
        });
        c = EncoderPick.rank(Collections.singletonList(grid), MAC_HEVC, 1080, 1928, 60, false).get(0);
        check(c.w == 1072 && c.h == 1920, "16 grid: 1080x1928 → 1072x1920 (" + c + ")");

        // ProMotion Mac, 120 Hz phone: 120 where the table allows, never under 60.
        c = EncoderPick.rank(Collections.singletonList(hw("c2.qti.avc.encoder", EncoderPick.AVC)), MAC_AVC, W, H, 120, false).get(0);
        check(c.fps == 120, "120 Hz both ends, table allows: 120 (" + c + ")");
        EncoderPick.Enc modest = new EncoderPick.Enc("c2.m.avc.encoder", EncoderPick.AVC, true).caps(table(4096, 90, Long.MAX_VALUE));
        check(EncoderPick.rank(Collections.singletonList(modest), MAC_AVC, W, H, 120, false).get(0).fps == 90, "table says 90: 90");

        // Bitrate mode: CBR far apart where supported, VBR nearby; default where the encoder has neither.
        check(EncoderPick.rank(p2, MAC_HEVC, W, H, 60, true).get(0).mode.equals("CBR"), "far: CBR");
        check(EncoderPick.rank(p2, MAC_HEVC, W, H, 60, false).get(0).mode.equals("VBR"), "nearby: VBR");
        EncoderPick.Enc noModes = new EncoderPick.Enc("c2.n.avc.encoder", EncoderPick.AVC, true).modes(false, false, false);
        check(EncoderPick.rank(Collections.singletonList(noModes), MAC_AVC, W, H, 60, true).get(0).mode.equals("default mode"), "no CBR: Android's default");

        // The phone's own order breaks ties; no encoders at all: an empty list (MirrorService then uses AVC by type).
        r = EncoderPick.rank(Arrays.asList(hw("b.avc", EncoderPick.AVC), hw("a.avc", EncoderPick.AVC)), MAC_AVC, W, H, 60, false);
        check(r.get(0).enc.name.equals("b.avc") && r.get(1).enc.name.equals("a.avc"), "ties keep the phone's order");
        check(EncoderPick.rank(Collections.<EncoderPick.Enc>emptyList(), MAC_HEVC, W, H, 60, false).isEmpty(), "no encoders: empty");
        check(EncoderPick.rank(Collections.singletonList(new EncoderPick.Enc("c2.vp9", "video/x-vnd.on2.vp9", true)), MAC_HEVC, W, H, 60, false).isEmpty(), "other mimes ignored");

        System.out.println("EncoderPickTest: " + (n - failed) + "/" + n + " checks passed");
        if (failed > 0) System.exit(1);
    }
}
