package android.os;
/**
 * Bench stand-in for the accessory's file descriptor (one fd for both directions, as on Android). "fd:N" is a
 * SOCK_SEQPACKET socket the bench's cable bridge passed in: one write() is one USB transfer, as on the real pipe.
 */
public class ParcelFileDescriptor {
    private final java.io.FileDescriptor fd;
    private java.io.RandomAccessFile f;
    public ParcelFileDescriptor(String path) throws java.io.IOException {
        if (path.startsWith("fd:")) {
            fd = new java.io.FileDescriptor();
            try { java.lang.reflect.Field x = java.io.FileDescriptor.class.getDeclaredField("fd"); x.setAccessible(true); x.setInt(fd, Integer.parseInt(path.substring(3))); }
            catch (ReflectiveOperationException e) { throw new java.io.IOException(e); }
        } else { f = new java.io.RandomAccessFile(path, "rw"); fd = f.getFD(); }
    }
    public java.io.FileDescriptor getFileDescriptor() { return fd; }
    public void close() throws java.io.IOException {
        if (f != null) { f.close(); return; }
        // Closing the accessory fd, as the app does when the link ends.
        new java.io.FileOutputStream(fd).close();
    }
}
