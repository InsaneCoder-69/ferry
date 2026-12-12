package io.github.ferry_mtp.ferry;

import java.net.InetSocketAddress;
import java.util.ArrayList;
import java.util.List;

/**
 * P3.5: the phone's side of one try at a direct path (the Mac's is Sources/LinkCore/DirectAttempt.swift). Given the
 * Mac's offer note from the relay link: open a socket, ask STUN, send the answer note, punch for the budget; on a win
 * the {@link DirectStream} the phone dials over ({@link Link#openDirect}), else null and nothing changes. Blocking:
 * run it on a worker thread, never the main one. Plain java.* only (the build machine's JVM runs its test).
 */
final class DirectAttempt {
    interface NoteSender { void send(byte[] note) throws Exception; }

    private final byte[] pairSecret, noteTx, noteRx;
    private final NoteSender sender;
    private final String stunHost;
    private final int stunPort;
    private final List<String> candidates;
    private final long budgetMs;
    /** Why there is no path (for the log; never an address). */
    String why;

    /**
     * noteTx / noteRx: the relay link's DirectNote keys (Link.noteTx, Link.noteRx). stunHost null = no STUN (tests).
     * candidates: replaces the gathered addresses (tests on loopback); the port is this attempt's socket port.
     */
    DirectAttempt(byte[] pairSecret, byte[] noteTx, byte[] noteRx, NoteSender sender, String stunHost, int stunPort,
                  List<String> candidates, long budgetMs) {
        this.pairSecret = pairSecret; this.noteTx = noteTx; this.noteRx = noteRx; this.sender = sender;
        this.stunHost = stunHost; this.stunPort = stunPort; this.candidates = candidates; this.budgetMs = budgetMs;
    }

    /** The stream once this side won, or null (see {@link #why}). */
    DirectStream answer(byte[] offerNote) throws Exception {
        byte[] json = DirectNote.open(offerNote, DirectNote.OFFER, noteRx);
        Object[] o = json == null ? null : DirectNote.parse(json);
        if (o == null) { why = "the offer did not open"; return null; }
        DirectPath.Candidates theirs = (DirectPath.Candidates) o[0];
        DirectPath path = new DirectPath(DirectPath.ROLE_PHONE, 0);
        boolean keep = false;
        try {
            InetSocketAddress stun = stunHost == null ? null : DirectPath.resolveStun(stunHost, stunPort, 1000);
            DirectPath.Candidates mine = path.gather(stun, 1000);
            if (candidates != null) {
                List<DirectPath.Candidate> l = new ArrayList<>();
                for (String ip : candidates) {
                    InetSocketAddress a = DirectPath.socketAddress(DirectPath.parseIp(ip), path.localPort());
                    if (a != null) l.add(new DirectPath.Candidate('h', a));
                }
                mine = new DirectPath.Candidates(mine.nonce, l);
            }
            byte[] reply = DirectNote.seal(DirectNote.json(mine, theirs.nonce), DirectNote.ANSWER, noteTx, null);
            if (reply == null) { why = "the answer did not fit"; return null; }
            sender.send(reply);
            byte[] ps = DirectPath.Probe.punchSecret(pairSecret, theirs.nonce, mine.nonce);
            DirectPath.Win w = path.punch(theirs.addresses(), ps, budgetMs, 100);
            if (w == null) { why = "no direct path"; return null; }
            keep = true;
            return new DirectStream(path, ps, DirectPath.ROLE_PHONE, w.address, w.rttMs);
        } finally {
            if (!keep) path.close();
        }
    }
}
