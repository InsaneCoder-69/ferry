package io.github.ferry_mtp.ferry;

import java.io.File;
import java.io.FileInputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

public class FolderSyncTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("FolderSyncTest FAIL " + what); } }

    public static void main(String[] a) throws Exception {
        check(FolderSync.isSafeRelativePath("docs/notes.md"), "safe relative path");
        check(!FolderSync.isSafeRelativePath("../evil"), "traversal blocked");
        check(!FolderSync.isSafeRelativePath("/etc/passwd"), "absolute blocked");
        check(!FolderSync.isSafeRelativePath("a\\b"), "backslash blocked");
        check(FolderSync.conflictName("docs/plan.md", 123).equals("docs/plan.conflict-123.md"), "conflict ext");
        check(!FolderSync.shouldRun("relay", false, false, false), "relay paused by default");
        check(!FolderSync.shouldRun("wifi", false, false, true), "cellular paused by default");
        check(FolderSync.shouldRun("wifi", false, false, false), "wifi allowed");

        File tmpDir = Files.createTempDirectory("ferry-fsync-test").toFile();
        try {
            File target = new File(tmpDir, "a.txt");
            FolderSync.atomicWrite(target, "hello".getBytes(StandardCharsets.UTF_8), null);
            check(Files.readString(target.toPath()).equals("hello"), "atomicWrite creates file");
            File src = new File(tmpDir, "src.txt");
            Files.writeString(src.toPath(), "world");
            try (FileInputStream in = new FileInputStream(src)) {
                FolderSync.atomicWrite(target, null, in);
            }
            check(Files.readString(target.toPath()).equals("world"), "atomicWrite replaces safely");
            check(FolderSync.sha256File(target).length() == 64, "streaming SHA-256 64 hex");
        } finally {
            for (File f : tmpDir.listFiles() == null ? new File[0] : tmpDir.listFiles()) f.delete();
            tmpDir.delete();
        }
        System.out.println("FolderSyncTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
