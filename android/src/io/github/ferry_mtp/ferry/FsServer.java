package io.github.ferry_mtp.ferry;

import android.content.Context;
import android.content.Intent;
import android.media.MediaScannerConnection;
import android.net.Uri;
import android.os.Environment;
import android.os.StatFs;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.RandomAccessFile;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Phone Files over the link (cable or Wi-Fi): the Mac's file browser lists, reads and writes the phone's shared
 * storage through these requests. Every path stays inside shared storage. Needs "All files access".
 * Requests carry "req"; answers are {"t":"fs_r","req":…,"ok":…}. File bytes travel as link chunks with id = req.
 */
final class FsServer {
    private static final String TAG = "FerryFs";
    static final int CHUNK = 1024 * 1024;
    private final LinkService link;
    private final ExecutorService ops = Executors.newSingleThreadExecutor();
    private final Map<Integer, RandomAccessFile> writes = new HashMap<>();
    private final Map<Integer, String> writePaths = new HashMap<>();
    private final File root = Environment.getExternalStorageDirectory();

    FsServer(LinkService l) { link = l; }
    /** From the service's onCreate (its context is ready then): no upload survives a restart. */
    void start() { ops.execute(() -> dropStaleParts(0)); }

    // ---- uploads under a hidden name until the Mac says they are complete (3.24) ----
    // A new upload is written to ".ferry-part-<name>" next to its real place and renamed by fs_commit, so a Mac app that
    // dies mid-upload never leaves a half file under the real name. Parts are remembered with their start time and
    // removed when Ferry starts (no upload survives a restart) or once they are 6 hours old.
    private static File partFile(File f) { return new File(f.getParentFile(), ".ferry-part-" + f.getName()); }
    private android.content.SharedPreferences parts() { return link.getSharedPreferences("ferry_parts", Context.MODE_PRIVATE); }
    private void dropStaleParts(long maxAgeMs) { dropStaleParts(maxAgeMs, null); }
    private void dropStaleParts(long maxAgeMs, String keep) {
        long now = System.currentTimeMillis();
        for (Map.Entry<String, ?> e : parts().getAll().entrySet()) {
            if (e.getKey().equals(keep)) continue;
            long at = e.getValue() instanceof Long ? (Long) e.getValue() : 0;
            if (maxAgeMs > 0 && now - at < maxAgeMs) continue;
            if (writePaths.containsValue(e.getKey())) continue;
            File p = new File(e.getKey());
            if (!p.getName().startsWith(".ferry-part-")) continue;
            boolean was = p.exists();
            if (!was || p.delete()) {
                parts().edit().remove(e.getKey()).apply();
                if (was) FerryInput.log("files: removed an upload the Mac never finished: " + p.getName().substring(12));
            }
        }
    }

    static boolean allowed() { return Environment.isExternalStorageManager(); }

    static Intent permissionPage(Context c) {
        return new Intent(android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:" + c.getPackageName()))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
    }

    /** Messages starting with "fs_". Runs them in order on one thread (chunks too), so writes stay ordered. */
    void message(JSONObject m) { ops.execute(() -> handle(m)); }

    void chunk(int id, byte[] d, int off, int len) {
        byte[] copy = java.util.Arrays.copyOfRange(d, off, off + len);
        ops.execute(() -> {
            RandomAccessFile f = writes.get(id);
            if (f == null) return;
            try { f.write(copy); } catch (Exception e) { Log.w(TAG, "write: " + e); closeWrite(id); }
        });
    }

    private File resolve(String path) throws Exception {
        File f = new File(root, path == null ? "" : path);
        String c = f.getCanonicalPath(), r = root.getCanonicalPath();
        if (!c.equals(r) && !c.startsWith(r + "/")) throw new Exception("outside shared storage");
        return f;
    }

    private void handle(JSONObject m) {
        int req = m.optInt("req");
        LinkService.JSONX out = LinkService.json("fs_r").put2("req", req);
        try {
            if (!allowed()) throw new Exception("needs_permission");
            String t = m.optString("t");
            switch (t) {
                case "fs_stat": {
                    StatFs s = new StatFs(root.getPath());
                    out.put2("total", s.getTotalBytes()).put2("free", s.getAvailableBytes());
                    break;
                }
                case "fs_list": {
                    File dir = resolve(m.optString("path"));
                    File[] kids = dir.listFiles();
                    if (kids == null) throw new Exception("not a folder");
                    JSONArray a = new JSONArray();
                    for (File k : kids) {
                        if (k.getName().startsWith(".") && !m.optBoolean("hidden")) continue;
                        a.put(new JSONObject().put("n", k.getName()).put("d", k.isDirectory()).put("s", k.isDirectory() ? 0 : k.length()).put("m", k.lastModified()));
                    }
                    out.put2("items", a);
                    break;
                }
                case "fs_read": {                  // bytes [off, off+len) as chunks with id = req, then the answer
                    File f = resolve(m.optString("path"));
                    long off = m.optLong("off"), len = m.optLong("len");
                    long sent = 0;
                    try (FileInputStream in = new FileInputStream(f)) {
                        in.getChannel().position(off);
                        byte[] b = new byte[CHUNK];
                        while (sent < len) {
                            int n = in.read(b, 0, (int) Math.min(b.length, len - sent));
                            if (n <= 0) break;
                            if (!link.sendChunkNow(req, b, n)) throw new Exception("link gone");
                            sent += n;
                        }
                    }
                    out.put2("n", sent);
                    break;
                }
                case "fs_w": {                     // open for writing at off (trunc: cut the file there first)
                    File f = resolve(m.optString("path"));
                    File parent = f.getParentFile();
                    if (parent != null && !parent.isDirectory()) throw new Exception("no such folder");
                    long off = m.optLong("off");
                    if (m.optBoolean("part")) {
                        f = partFile(f);
                        // A later piece whose earlier ones are gone (the phone app restarted): fail the upload cleanly
                        // rather than writing a file with a hole in it.
                        // "6 hours" means 6 hours without a piece: each piece refreshes the time, and the sweep never
                        // touches the part being written (a long upload must not delete its own first pieces).
                        parts().edit().putLong(f.getPath(), System.currentTimeMillis()).apply();
                        dropStaleParts(6 * 3600_000L, f.getPath());
                        if (off > 0 && (!f.exists() || f.length() < off)) throw new Exception("the upload was interrupted; send the file again");
                    }
                    RandomAccessFile w = new RandomAccessFile(f, "rw");
                    if (m.optBoolean("trunc")) w.setLength(off);
                    w.seek(off);
                    closeWrite(req);
                    // A write re-sent after a cable ↔ Wi-Fi hand-over: the old session's handle to the same file never
                    // got its end. Close it (its bytes are written again by this one).
                    for (Integer id : new java.util.ArrayList<>(writePaths.keySet())) if (f.getPath().equals(writePaths.get(id))) closeWrite(id);
                    writes.put(req, w); writePaths.put(req, f.getPath());
                    break;
                }
                case "fs_wend": {
                    int id = m.optInt("id");
                    String p = writePaths.get(id);
                    if (!closeWrite(id)) throw new Exception("write failed");
                    if (p != null) {
                        if (m.has("mtime")) new File(p).setLastModified(m.optLong("mtime"));
                        if (!new File(p).getName().startsWith(".ferry-part-")) scan(p);      // a part is scanned at fs_commit
                    }
                    break;
                }
                case "fs_commit": {               // the Mac's upload is complete: show it under its real name atomically
                    File f = resolve(m.optString("path")), p = partFile(f);
                    for (Integer id : new java.util.ArrayList<>(writePaths.keySet())) if (p.getPath().equals(writePaths.get(id))) closeWrite(id);
                    if (!p.exists()) throw new Exception("the upload is missing on the phone");
                    if (f.isDirectory()) throw new Exception("a folder with that name already exists");
                    if (m.has("mtime")) p.setLastModified(m.optLong("mtime"));
                    try {
                        java.nio.file.Files.move(p.toPath(), f.toPath(),
                                java.nio.file.StandardCopyOption.REPLACE_EXISTING, java.nio.file.StandardCopyOption.ATOMIC_MOVE);
                    } catch (java.nio.file.AtomicMoveNotSupportedException e) {
                        java.nio.file.Files.move(p.toPath(), f.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                    }
                    parts().edit().remove(p.getPath()).apply();
                    scan(f.getPath());
                    break;
                }
                case "fs_mkdir": {
                    File f = resolve(m.optString("path"));
                    if (!f.isDirectory() && !f.mkdirs()) throw new Exception("could not create the folder");
                    break;
                }
                case "fs_delete": {
                    File f = resolve(m.optString("path"));
                    if (f.getCanonicalPath().equals(root.getCanonicalPath())) throw new Exception("refused");
                    File pf = partFile(f);
                    if (pf.exists()) { pf.delete(); parts().edit().remove(pf.getPath()).apply(); }
                    if (!delete(f)) throw new Exception("could not delete");
                    scan(f.getPath());
                    break;
                }
                case "fs_rename": case "fs_move": {
                    File f = resolve(m.optString("path"));
                    File to;
                    if (t.equals("fs_rename")) {
                        String name = m.optString("name");
                        if (name.isEmpty() || ".".equals(name) || "..".equals(name)
                                || name.indexOf('/') >= 0 || name.indexOf('\0') >= 0) {
                            throw new Exception("invalid name");
                        }
                        File parent = f.getParentFile();
                        if (parent == null) throw new Exception("outside shared storage");
                        to = new File(parent, name);
                        String rc = root.getCanonicalPath(), tc = to.getCanonicalPath();
                        if (!tc.startsWith(rc + File.separator)) throw new Exception("outside shared storage");
                    } else {
                        to = resolve(m.optString("to"));
                    }
                    if (to.exists()) throw new Exception("an item with that name already exists");
                    if (!f.renameTo(to)) throw new Exception("could not rename");
                    scan(f.getPath()); scan(to.getPath());
                    break;
                }
                case "fs_sha": {
                    File f = resolve(m.optString("path"));
                    if (!f.isFile()) throw new Exception("not a file");
                    out.put2("sha256", FolderSync.sha256File(f));
                    break;
                }
                default: throw new Exception("unknown request");
            }
            out.put2("ok", true);
        } catch (Exception e) {
            out.put2("ok", false).put2("err", String.valueOf(e.getMessage()));
        }
        link.send(out);
    }

    private boolean closeWrite(int id) {
        RandomAccessFile f = writes.remove(id);
        writePaths.remove(id);
        if (f == null) return false;
        try { f.close(); return true; } catch (Exception e) { return false; }
    }

    private static boolean delete(File f) {
        if (f.isDirectory()) { File[] k = f.listFiles(); if (k != null) for (File c : k) delete(c); }
        return f.delete() || !f.exists();
    }

    private void scan(String path) {
        try { MediaScannerConnection.scanFile(link, new String[]{path}, null, null); } catch (Exception ignored) { }
    }

    /** The link dropped: open writes are abandoned. */
    void reset() { ops.execute(() -> { for (Integer id : new java.util.ArrayList<>(writes.keySet())) closeWrite(id); }); }

    /** Service shutting down: close open handles and stop executor. */
    void shutdown() {
        try { reset(); } catch (Exception ignored) { }
        ops.shutdown();
    }
}
