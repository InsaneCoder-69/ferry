package io.github.ferry_mtp.ferry;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;

/**
 * Opt-in Folder Sync helper with strict RAM guarantees: concurrency = 1, streams files in 64 KB chunks to disk,
 * commits via atomic temp+rename, and protects simultaneous edits with `.conflict-<ts>` names.
 * Matches `Sources/LinkCore/FolderSync.swift`.
 */
final class FolderSync {
    static final int STREAM_CHUNK_BYTES = 64 * 1024;
    private FolderSync() {}

    static boolean shouldRun(String transportKind, boolean allowRelay, boolean allowCellular, boolean cellular) {
        if ("relay".equals(transportKind) && !allowRelay) return false;
        if (cellular && !allowCellular) return false;
        return true;
    }

    static boolean isSafeRelativePath(String path) {
        if (path == null || path.isEmpty() || path.startsWith("/") || path.indexOf('\0') >= 0 || path.indexOf('\\') >= 0) {
            return false;
        }
        String[] parts = path.split("/", -1);
        for (String p : parts) {
            if (p.isEmpty() || ".".equals(p) || "..".equals(p)) return false;
        }
        return true;
    }

    static String conflictName(String path, long timestamp) {
        int slash = path.lastIndexOf('/');
        int dot = path.lastIndexOf('.');
        if (dot > slash) {
            return path.substring(0, dot) + ".conflict-" + timestamp + path.substring(dot);
        }
        return path + ".conflict-" + timestamp;
    }

    /** Streams a file through SHA-256 in 64 KB chunks so heap stays flat on multi-GB files. */
    static String sha256File(File f) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        byte[] buf = new byte[STREAM_CHUNK_BYTES];
        try (FileInputStream in = new FileInputStream(f)) {
            int n;
            while ((n = in.read(buf)) > 0) md.update(buf, 0, n);
        }
        byte[] digest = md.digest();
        StringBuilder sb = new StringBuilder(digest.length * 2);
        for (byte b : digest) sb.append(String.format(java.util.Locale.US, "%02x", b & 0xFF));
        return sb.toString();
    }

    /** Atomically replaces target with temp file contents (zero delete-before-rename data loss). */
    static void atomicWrite(File target, byte[] firstChunk, FileInputStream stream) throws IOException {
        File parent = target.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        File tmp = new File(parent, "." + target.getName() + ".ferrytmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            if (firstChunk != null && firstChunk.length > 0) out.write(firstChunk);
            if (stream != null) {
                byte[] buf = new byte[STREAM_CHUNK_BYTES];
                int n;
                while ((n = stream.read(buf)) > 0) out.write(buf, 0, n);
            }
            out.getFD().sync();
        } catch (IOException e) {
            tmp.delete();
            throw e;
        }
        try {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception e) {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
    }
}
