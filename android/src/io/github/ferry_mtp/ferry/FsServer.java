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
                    RandomAccessFile w = new RandomAccessFile(f, "rw");
                    long off = m.optLong("off");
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
                        scan(p);
                    }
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
                    if (!delete(f)) throw new Exception("could not delete");
                    scan(f.getPath());
                    break;
                }
                case "fs_rename": case "fs_move": {
                    File f = resolve(m.optString("path"));
                    File to = t.equals("fs_rename") ? new File(f.getParentFile(), new File(m.optString("name")).getName()) : resolve(m.optString("to"));
                    resolve(to.getPath().substring(root.getPath().length()));
                    if (to.exists()) throw new Exception("an item with that name already exists");
                    if (!f.renameTo(to)) throw new Exception("could not rename");
                    scan(f.getPath()); scan(to.getPath());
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
}
