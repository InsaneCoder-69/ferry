package io.github.ferry_mtp.ferry;

import java.util.ArrayList;
import java.util.Collection;
import java.util.List;

/**
 * 12-13 (owner: "let Ferry automatically choose the best, highest quality, yet fastest-FPS encoder itself, for every
 * phone"): which video encoder Phone Screen uses, from what each encoder says it can do. No device lists: the same rule
 * runs on every Android. Pure logic (no android.* types) so build.sh checks it on the host with made-up encoder tables
 * (EncoderPickTest); MirrorService fills {@link Enc} from MediaCodecList.
 *
 * <p>Order, best first:
 * <ol>
 *   <li>hardware before software (MediaCodecInfo.isHardwareAccelerated; Google's own OMX.google.* / c2.android.* are
 *       software whatever they say). Software encoders run a 1920-tall screen at a few fps;</li>
 *   <li>a codec the Mac said it decodes in hardware (mirror_start "codecs"; an old Mac: H.264 only);</li>
 *   <li>the largest picture at 60 fps or more: the wanted size, else a smaller one the encoder says it can run at 60,
 *       else the wanted size at the encoder's own lower rate. Speed first: a sharp picture at 20 fps feels broken;</li>
 *   <li>at the same tier, H.265 (HEVC) before H.264 (AVC), hardware only: about the same picture at ~60% of the bits,
 *       which matters on a 1-2 Mbit/s mobile uplink. Software HEVC never beats hardware AVC (rule 1);</li>
 *   <li>then the phone's own order (MediaCodecList lists the maker's preferred encoder first).</li>
 * </ol>
 * The caller tries them in order (a configure or start that throws moves to the next) and ends at plain H.264 by type,
 * exactly as before 12-13.
 */
final class EncoderPick {
    static final String AVC = "video/avc", HEVC = "video/hevc";

    /** What one encoder says about itself (a MediaCodecInfo for one mime). */
    static final class Enc {
        final String name, mime;
        final boolean hardware;          // isHardwareAccelerated && !isSoftwareOnly
        boolean cbr, vbr, lowLatency;    // isBitrateModeSupported(CBR / VBR), FEATURE_LowLatency
        Caps caps = (w, h, fps) -> true;
        Enc(String name, String mime, boolean hardware) { this.name = name; this.mime = mime; this.hardware = hardware; }
        Enc modes(boolean cbr, boolean vbr, boolean lowLatency) { this.cbr = cbr; this.vbr = vbr; this.lowLatency = lowLatency; return this; }
        Enc caps(Caps c) { caps = c; return this; }
    }

    /** VideoCapabilities: fps <= 0 asks only whether the size is supported (isSizeSupported), otherwise
     *  areSizeAndRateSupported(w, h, fps); maxFps is getSupportedFramesRatesFor(w, h).getUpper() (0 if unknown). */
    interface Caps {
        boolean ok(int w, int h, double fps);
        default double maxFps(int w, int h) { return ok(w, h, 120) ? 120 : ok(w, h, 90) ? 90 : ok(w, h, 60) ? 60 : ok(w, h, 30) ? 30 : 0; }
    }

    /** One way to run the encoder: which, at what size and rate, in which bitrate mode. */
    static final class Choice {
        final Enc enc; final int w, h, fps, tier; final String mode; final boolean lowLatency; final String why;
        Choice(Enc enc, int w, int h, int fps, int tier, String mode, boolean lowLatency, String why) {
            this.enc = enc; this.w = w; this.h = h; this.fps = fps; this.tier = tier; this.mode = mode; this.lowLatency = lowLatency; this.why = why;
        }
        String codec() { return HEVC.equals(enc.mime) ? "hevc" : "avc"; }
        @Override public String toString() {
            return enc.name + " (" + codec() + ", " + (enc.hardware ? "hardware" : "software") + ") " + w + "x" + h + " @" + fps
                    + " fps, " + mode + (lowLatency ? ", low latency" : "") + ": " + why;
        }
    }

    /** Software encoders whatever the flags say: Google's own (c2.android.*, the old OMX.google.*). */
    static boolean softwareName(String name) {
        String n = name.toLowerCase(java.util.Locale.ROOT);
        return n.startsWith("omx.google.") || n.startsWith("c2.android.");
    }

    /** Mac's mirror_start "codecs" → the set it decodes; missing or empty (an old Mac) means H.264 only. */
    static java.util.Set<String> macCodecs(Collection<String> said) {
        java.util.Set<String> s = new java.util.HashSet<>();
        s.add("avc");                    // every Mac decodes H.264, and it is the stream every phone can make
        if (said != null) for (String c : said) if ("hevc".equals(c)) s.add("hevc");
        return s;
    }

    /**
     * Every usable way to run the encoders, best first (rules above). {@code wantW x wantH} is the picture the phone
     * would like (already scaled to its max side, multiples of 8); {@code target} the frame rate it aims at (the Mac's
     * screen, the phone's, capped at 120); {@code far}: direct/relay (CBR there, VBR nearby).
     */
    static List<Choice> rank(List<Enc> encs, Collection<String> mac, int wantW, int wantH, int target, boolean far) {
        java.util.Set<String> ok = macCodecs(mac);
        List<Choice> out = new ArrayList<>();
        List<Integer> order = new ArrayList<>();
        for (int i = 0; i < encs.size(); i++) {
            Enc e = encs.get(i);
            String codec = HEVC.equals(e.mime) ? "hevc" : AVC.equals(e.mime) ? "avc" : null;
            if (codec == null || !ok.contains(codec)) continue;
            Choice c = fit(e, wantW, wantH, target, far);
            if (c != null) { out.add(c); order.add(i); }
        }
        Integer[] idx = new Integer[out.size()];
        for (int i = 0; i < idx.length; i++) idx[i] = i;
        java.util.Arrays.sort(idx, (a, b) -> {
            Choice x = out.get(a), y = out.get(b);
            boolean hx = x.enc.hardware && !softwareName(x.enc.name), hy = y.enc.hardware && !softwareName(y.enc.name);
            if (hx != hy) return hx ? -1 : 1;
            if (x.tier != y.tier) return Integer.compare(x.tier, y.tier);
            boolean vx = hx && HEVC.equals(x.enc.mime), vy = hy && HEVC.equals(y.enc.mime);
            if (vx != vy) return vx ? -1 : 1;
            // Both software (an emulator, a phone with no video hardware): H.264, the lighter of the two to run.
            if (!hx && !hy && !x.enc.mime.equals(y.enc.mime)) return AVC.equals(x.enc.mime) ? -1 : 1;
            return Integer.compare(order.get(a), order.get(b));      // stable: the phone's own order
        });
        List<Choice> sorted = new ArrayList<>();
        for (Integer i : idx) sorted.add(out.get(i));
        return sorted;
    }

    /** Sizes tried, largest first: the wanted one, then it on a 16 grid (some encoders want macroblock multiples),
     *  then 5/6, 2/3 and 1/2 of it. */
    static int[][] sizes(int w, int h) {
        double[] f = {1, 1, 5 / 6.0, 2 / 3.0, 0.5};
        int[][] s = new int[f.length][];
        for (int i = 0; i < f.length; i++) {
            if (i == 0) { s[i] = new int[]{w, h}; continue; }
            s[i] = new int[]{Math.max(16, (int) (w * f[i]) / 16 * 16), Math.max(16, (int) (h * f[i]) / 16 * 16)};
        }
        return s;
    }

    /**
     * The best size and rate for one encoder, or null if it can't run any. Tier 0: the wanted size at 60+ fps; 1: a
     * smaller size at 60+; 2: the wanted (or largest supported) size at whatever rate the encoder gives (at least 30).
     */
    static Choice fit(Enc e, int wantW, int wantH, int target, boolean far) {
        String mode = far ? (e.cbr ? "CBR" : "default mode") : (e.vbr ? "VBR" : "default mode");
        boolean hw = e.hardware && !softwareName(e.name);
        String kind = (hw ? "hardware " : "software ") + (HEVC.equals(e.mime) ? "HEVC" : "AVC");
        int[][] s = sizes(wantW, wantH);
        for (int i = 0; i < s.length; i++) {
            int w = s[i][0], h = s[i][1];
            if (i == 1 && w == wantW && h == wantH) continue;          // already on the grid
            if (!e.caps.ok(w, h, 0) || !e.caps.ok(w, h, 60)) continue;
            int fps = rate(e.caps, w, h, target);
            String why = i == 0 ? kind + ", " + w + "x" + h + " at " + fps + " fps"
                    : kind + ", " + wantW + "x" + wantH + " not at 60 fps by its own table, so " + w + "x" + h;
            return new Choice(e, w, h, fps, i == 0 ? 0 : 1, mode, e.lowLatency, why);
        }
        for (int[] z : s) {
            int w = z[0], h = z[1];
            if (!e.caps.ok(w, h, 0)) continue;
            double m = e.caps.maxFps(w, h);
            int fps = (int) Math.max(30, Math.min(target, Math.floor(m)));
            return new Choice(e, w, h, fps, 2, mode, e.lowLatency, kind + ", no size at 60 fps by its own table: " + w + "x" + h + " at " + fps);
        }
        return null;
    }

    /** The rate to configure at a size the encoder runs at 60: the target, as far as its table goes, never under 60
     *  (tables are often modest; the drain loop lowers the feed if frames queue). Same rule as before 12-13. */
    static int rate(Caps c, int w, int h, int target) {
        if (target <= 60) return Math.max(30, target);
        double up = c.maxFps(w, h);
        return (int) Math.max(60, Math.min(target, Math.floor(up)));
    }
}
