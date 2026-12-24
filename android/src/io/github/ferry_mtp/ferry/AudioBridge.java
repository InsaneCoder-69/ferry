package io.github.ferry_mtp.ferry;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioPlaybackCaptureConfiguration;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.media.projection.MediaProjection;
import android.util.Log;
import java.util.Arrays;

/**
 * Compact zero-dependency Audio Bridge using 4-bit IMA-ADPCM (4:1 compression vs PCM16).
 * Matches `Sources/LinkCore/AudioBridgeProto.swift` bit-for-bit (tested by AudioBridgeTest).
 * - Phone -> Mac speaker sink uses AudioPlaybackCapture (Android 10+ via user MediaProjection consent).
 * - Wireless Phone Mic uses AudioRecord (RECORD_AUDIO requested ONLY when user enables Wireless Mic).
 * Strictly lazy: zero AudioRecord buffers allocated when off; full teardown on stop().
 */
final class AudioBridge {
    private static final String TAG = "FerryAudio";
    static final int VERSION = 1;
    static final int DIR_PHONE_TO_MAC = 1;
    static final int DIR_MAC_TO_PHONE = 2;
    static final int CODEC_IMA_ADPCM = 1;
    static final int CODEC_PCM16_MONO = 2;
    static final int HEADER_BYTES = 12;

    private static final int[] STEP_TABLE = {
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    };
    private static final int[] INDEX_TABLE = {-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8};

    static final class State {
        int predictor;
        int index;
        State(int predictor, int index) {
            this.predictor = Math.max(-32768, Math.min(32767, predictor));
            this.index = Math.max(0, Math.min(88, index));
        }
    }

    static byte[] encodeAdpcm(short[] samples, State st) {
        byte[] out = new byte[(samples.length + 1) / 2];
        int oi = 0;
        boolean low = true;
        int cur = 0;
        for (short s : samples) {
            int nib = encodeSample(s, st);
            if (low) {
                cur = nib & 0x0F;
                low = false;
            } else {
                cur |= (nib & 0x0F) << 4;
                out[oi++] = (byte) cur;
                low = true;
            }
        }
        if (!low) out[oi] = (byte) cur;
        return out;
    }

    static short[] decodeAdpcm(byte[] data, int sampleCount, State st) {
        short[] out = new short[sampleCount];
        int n = 0;
        for (byte b : data) {
            if (n >= sampleCount) break;
            out[n++] = decodeSample(b & 0x0F, st);
            if (n >= sampleCount) break;
            out[n++] = decodeSample((b >> 4) & 0x0F, st);
        }
        return out;
    }

    private static int encodeSample(int sample, State st) {
        int step = STEP_TABLE[st.index];
        int diff = sample - st.predictor;
        int code = 0;
        if (diff < 0) { code = 8; diff = -diff; }
        int vpdiff = step >> 3;
        if (diff >= step) { code |= 4; diff -= step; vpdiff += step; }
        if (diff >= (step >> 1)) { code |= 2; diff -= (step >> 1); vpdiff += (step >> 1); }
        if (diff >= (step >> 2)) { code |= 1; vpdiff += (step >> 2); }
        if ((code & 8) != 0) st.predictor -= vpdiff; else st.predictor += vpdiff;
        st.predictor = Math.max(-32768, Math.min(32767, st.predictor));
        st.index = Math.max(0, Math.min(88, st.index + INDEX_TABLE[code]));
        return code;
    }

    private static short decodeSample(int code, State st) {
        int step = STEP_TABLE[st.index];
        int vpdiff = step >> 3;
        if ((code & 4) != 0) vpdiff += step;
        if ((code & 2) != 0) vpdiff += step >> 1;
        if ((code & 1) != 0) vpdiff += step >> 2;
        if ((code & 8) != 0) st.predictor -= vpdiff; else st.predictor += vpdiff;
        st.predictor = Math.max(-32768, Math.min(32767, st.predictor));
        st.index = Math.max(0, Math.min(88, st.index + INDEX_TABLE[code & 0x0F]));
        return (short) st.predictor;
    }

    static byte[] encodePcm16(short[] samples) {
        byte[] out = new byte[samples.length * 2];
        for (int i = 0; i < samples.length; i++) {
            out[i * 2] = (byte) (samples[i] & 0xFF);
            out[i * 2 + 1] = (byte) ((samples[i] >> 8) & 0xFF);
        }
        return out;
    }

    static short[] decodePcm16(byte[] data) {
        int n = data.length / 2;
        short[] out = new short[n];
        for (int i = 0; i < n; i++) {
            out[i] = (short) ((data[i * 2] & 0xFF) | ((data[i * 2 + 1] & 0xFF) << 8));
        }
        return out;
    }

    static byte[] packPacket(int dir, int sampleRate, int seq, int predictor, int stepIndex, byte[] payload) {
        return packPacket(dir, CODEC_IMA_ADPCM, sampleRate, seq, predictor, stepIndex, payload);
    }

    static byte[] packPacket(int dir, int codec, int sampleRate, int seq, int predictor, int stepIndex, byte[] payload) {
        byte[] out = new byte[HEADER_BYTES + payload.length];
        out[0] = (byte) VERSION;
        out[1] = (byte) dir;
        out[2] = (byte) codec;
        out[3] = (byte) stepIndex;
        out[4] = (byte) (sampleRate >> 8);
        out[5] = (byte) sampleRate;
        out[6] = (byte) (seq >> 8);
        out[7] = (byte) seq;
        out[8] = (byte) (predictor >> 8);
        out[9] = (byte) predictor;
        out[10] = (byte) (payload.length >> 8);
        out[11] = (byte) payload.length;
        System.arraycopy(payload, 0, out, HEADER_BYTES, payload.length);
        return out;
    }

    /** Bounded 20-60 ms jitter ring buffer. Strictly drops oldest samples on overflow. */
    static final class JitterBuffer {
        final int maxSamples;
        private short[] buf;
        private int head, count;
        int dropped;

        JitterBuffer(int sampleRate, int maxMs) {
            int clamped = Math.max(20, Math.min(maxMs, 60));
            this.maxSamples = Math.max(160, (sampleRate * clamped) / 1000);
            this.buf = new short[this.maxSamples];
        }

        int available() { return count; }

        void push(short[] samples) {
            for (short s : samples) {
                if (count == maxSamples) {
                    head = (head + 1) % maxSamples;
                    count--;
                    dropped++;
                }
                buf[(head + count) % maxSamples] = s;
                count++;
            }
        }

        short[] pop(int want) {
            int n = Math.min(want, count);
            short[] out = new short[n];
            for (int i = 0; i < n; i++) {
                out[i] = buf[(head + i) % maxSamples];
            }
            head = (head + n) % maxSamples;
            count -= n;
            return out;
        }

        void clear() {
            head = 0;
            count = 0;
            Arrays.fill(buf, (short) 0);
        }
    }

    interface PacketSink {
        void onPacket(byte[] packet);
    }

    private AudioRecord recorder;
    private Thread thread;
    private volatile boolean running;

    synchronized boolean startMic(int sampleRate, int codec, PacketSink sink) {
        stop();
        int sr = (sampleRate == 16000 || sampleRate == 24000 || sampleRate == 48000) ? sampleRate : 48000;
        int useCodec = (codec == CODEC_PCM16_MONO) ? CODEC_PCM16_MONO : CODEC_IMA_ADPCM;
        int frameSamples = sr / 50; // 20 ms frames
        int minBuf = AudioRecord.getMinBufferSize(sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
        int bufBytes = Math.max(minBuf, frameSamples * 2 * 4);
        try {
            int source = (useCodec == CODEC_PCM16_MONO)
                    ? MediaRecorder.AudioSource.MIC
                    : MediaRecorder.AudioSource.VOICE_COMMUNICATION;
            recorder = new AudioRecord(source, sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, bufBytes);
            if (recorder.getState() != AudioRecord.STATE_INITIALIZED) {
                stop();
                return false;
            }
            recorder.startRecording();
            startLoop(sr, useCodec, frameSamples, sink);
            Log.i(TAG, "audio: mic started at " + sr + " Hz codec=" + useCodec);
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "audio: mic failed (" + t.getClass().getSimpleName() + ")");
            stop();
            return false;
        }
    }

    synchronized boolean startPlaybackCapture(MediaProjection projection, int sampleRate, int codec, PacketSink sink) {
        stop();
        if (projection == null) return false;
        int sr = (sampleRate == 16000 || sampleRate == 24000 || sampleRate == 48000) ? sampleRate : 48000;
        int useCodec = (codec == CODEC_PCM16_MONO) ? CODEC_PCM16_MONO : CODEC_IMA_ADPCM;
        int frameSamples = sr / 50;
        try {
            AudioPlaybackCaptureConfiguration cfg = new AudioPlaybackCaptureConfiguration.Builder(projection)
                    .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                    .addMatchingUsage(AudioAttributes.USAGE_GAME)
                    .build();
            AudioFormat fmt = new AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sr)
                    .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                    .build();
            int minBuf = AudioRecord.getMinBufferSize(sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
            recorder = new AudioRecord.Builder()
                    .setAudioFormat(fmt)
                    .setBufferSizeInBytes(Math.max(minBuf, frameSamples * 2 * 4))
                    .setAudioPlaybackCaptureConfig(cfg)
                    .build();
            if (recorder.getState() != AudioRecord.STATE_INITIALIZED) {
                stop();
                return false;
            }
            recorder.startRecording();
            startLoop(sr, useCodec, frameSamples, sink);
            Log.i(TAG, "audio: playback capture started at " + sr + " Hz codec=" + useCodec);
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "audio: playback capture failed (" + t.getClass().getSimpleName() + ")");
            stop();
            return false;
        }
    }

    private void startLoop(int sr, int codec, int frameSamples, PacketSink sink) {
        running = true;
        final AudioRecord rec = recorder;
        thread = new Thread(() -> {
            short[] pcm = new short[frameSamples];
            State st = new State(0, 0);
            int seq = 0;
            while (running && rec != null) {
                int got = rec.read(pcm, 0, frameSamples);
                if (got <= 0) continue;
                short[] slice = got == frameSamples ? pcm : Arrays.copyOf(pcm, got);
                if (codec == CODEC_PCM16_MONO) {
                    byte[] raw = encodePcm16(slice);
                    sink.onPacket(packPacket(DIR_PHONE_TO_MAC, CODEC_PCM16_MONO, sr, seq++ & 0xFFFF, 0, 0, raw));
                } else {
                    int pred = st.predictor;
                    int idx = st.index;
                    byte[] adpcm = encodeAdpcm(slice, st);
                    sink.onPacket(packPacket(DIR_PHONE_TO_MAC, CODEC_IMA_ADPCM, sr, seq++ & 0xFFFF, pred, idx, adpcm));
                }
            }
        }, "ferry-audio-tx");
        thread.setDaemon(true);
        thread.start();
    }

    synchronized void stop() {
        running = false;
        AudioRecord rec = recorder;
        Thread th = thread;
        recorder = null;
        thread = null;
        if (rec != null) {
            try { rec.stop(); } catch (Throwable ignored) {}
        }
        if (th != null && th != Thread.currentThread()) {
            th.interrupt();
            // Wait for rec.read() to return before calling rec.release() to prevent native crashes.
            try { th.join(500); } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
        }
        if (rec != null) {
            try { rec.release(); } catch (Throwable ignored) {}
        }
    }
}
