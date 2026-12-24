package io.github.ferry_mtp.ferry;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.regex.Pattern;

/**
 * The log a person shares for a bug report (P6.7), with personal fields removed. Same rules, same order and same test
 * vectors as the Mac's LogRedact.swift: names this device knows, anything in quotes, e-mail, hardware and IP addresses,
 * phone numbers, home folders, the phone's own hotspot names. Times, versions, states and reasons stay.
 */
final class LogRedact {
    private static final String[][] RULES = {
        {"[\\w.+-]+@[\\w-]+(?:\\.[\\w-]+)+", "<email>"},
        {"-?\\d+\\|[\\w.]+\\|-?\\d+\\|[^|\\s]*(?:\\|\\d+)?", "<notification>"},
        {"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}", "<id>"},
        {"notification from [^(\\n]*\\(", "notification from <app> ("},
        {"live: [^\\n]*? (started|ended)", "live: <app> $1"},
        {"(code found in) [\\w.]+", "$1 <app>"},
        {"(handoff: phone is on) [^\\s;]+", "$1 <site>"},
        {"(clip to phone: file|half-received file left from before:) [^\\n]*", "$1 <file>"},
        {"(file sent:|file received:|file saved:|can't save|can't keep clip|file DISCARDED:|file send: the phone couldn't keep|file send: resuming|file send gave up: the link changed 6 times:|file send[^:\\n]{0,40}:|file: could not name|file: no half of|file: resuming|file to Mac failed:|file to Mac: gave up on|file to Mac: resuming|file to Mac: can't skip ahead in|file to Mac: the Mac couldn't (?:continue|keep)|files: couldn't resume|files: resuming|partial file kept for a resume:|half file kept for a resume:|clip from phone: file) (?:[^\\n]+?)(?= \\d+(?:\\.\\d+)? [KMG]?B in| \\(\\d| got \\d| at \\d|; |\\n|$)", "$1 <file>"},
        {"(fs (?:get|put|deleted|delete|list|read|mkdir|rename)) [^\\n]+?(?=: [0-9A-Za-z]|; |\\n|$)", "$1 <file>"},
        {"(fs list <file>:) [^\\n]*", "$1 <entries>"},
        {"(usb seen: [0-9A-Fa-f]{4}:[0-9A-Fa-f]{4} )[^\\s\\[]+", "$1<serial>"},
        {"(serial=)(?!-)[^\\s,;]+", "$1<serial>"},
        {"/(?:storage/emulated/\\d+|sdcard)(?:/[^\\s:;]+)+", "<path>"},
        {"(?<![\\w/])/(?:DCIM|Download|Downloads|Pictures|Movies|Documents|Music|Android/media)(?:/[^\\s:;]+)+", "<path>"},
        {"(?<![\\w/])(?:Download|Downloads)/[^\\s:;]+", "<path>"},
        {"(?<![\\w:])(?:[0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}(?![\\w:])", "<hw>"},
        {"(?<![\\w:])(?:[0-9A-Fa-f]{1,4}:){1,6}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?(?:%\\w+)?", "<ip6>"},
        {"(?<![\\w:])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?:%\\w+)?", "<ip6>"},
        {"(?<![\\w.])(?:\\d{1,3}\\.){3}\\d{1,3}(?![\\w.])", "<ip>"},
        {"(?<![\\w.:-])\\+\\d{1,3}[ -]?\\d{3,5}[ -]?\\d{3,5}(?:[ -]?\\d{1,5})?(?![\\w.])", "<number>"},
        {"(?<![\\w.:-])\\d{10,13}(?![\\w.])", "<number>"},
        {"\u201C[^\u201D\\n]{0,80}\u201D", "\u201C<text>\u201D"},
        {"\u2018[^\u2019\\n]{0,80}\u2019", "\u2018<text>\u2019"},
        {"\"[^\"\\n]{0,80}\"", "\"<text>\""},
        {"/Users/[^/\\s]+", "/Users/<user>"},
        {"(?:AndroidShare|DIRECT)[-_][\\w-]+", "<net>"},
        {"(Could not find network|Connected to|Couldn['\u2019]t join|Joined|back on(?! the Mac's own network)|near match:|saved name as code:) [^(\\n]*", "$1 <net> "},
        {"leaving [^\\n]* for the phone's network", "leaving <home> for the phone's network"},
    };
    private static final Pattern[] PATTERNS = new Pattern[RULES.length];
    // No UNICODE_CHARACTER_CLASS: Android's regex engine (ICU) refuses the flag (crash seen 12-11 on Android 14) and
    // already treats \w and \d as Unicode, like the Mac's.
    static { for (int i = 0; i < RULES.length; i++) PATTERNS[i] = Pattern.compile(RULES[i][0]); }

    static String clean(String text, String... names) {
        String s = text;
        List<String> ns = new ArrayList<>();
        for (String n : names) if (n != null && n.trim().length() >= 3 && !ns.contains(n.trim())) ns.add(n.trim());
        ns.sort((a, b) -> b.length() - a.length());
        for (String n : ns) s = Pattern.compile("(?<!\\w)" + Pattern.quote(n) + "(?!\\w)",
                Pattern.CASE_INSENSITIVE | Pattern.UNICODE_CASE).matcher(s).replaceAll("<name>");
        for (int i = 0; i < RULES.length; i++) s = PATTERNS[i].matcher(s).replaceAll(RULES[i][1]);
        return s;
    }

    /** This app's own log lines, newest last: without READ_LOGS, logcat shows an app only its own UID's lines, so no
     *  --pid filter (that would drop the lines from before a crash or an update restart). At most 100,000 characters:
     *  the share sheet carries it as text (UTF-16 in the Binder parcel), and Android refuses intents near 1 MB. */
    static String ownLog() {
        StringBuilder b = new StringBuilder();
        try {
            Process p = new ProcessBuilder("logcat", "-d", "-v", "time").redirectErrorStream(true).start();
            try (java.io.BufferedReader r = new java.io.BufferedReader(new java.io.InputStreamReader(p.getInputStream()))) {
                String l;
                while ((l = r.readLine()) != null) { b.append(l).append('\n'); if (b.length() > 200_000) b.delete(0, b.length() - 100_000); }
            }
        } catch (Exception e) { b.append("(could not read this phone's log: ").append(e.getClass().getSimpleName()).append(")\n"); }
        return b.length() > 100_000 ? b.substring(b.length() - 100_000) : b.toString();
    }

    static String header(String version) {
        return String.format(Locale.US, "Ferry phone log, version %s, Android %s (API %d), %s\n", version,
                android.os.Build.VERSION.RELEASE, android.os.Build.VERSION.SDK_INT, android.os.Build.MANUFACTURER);
    }
}
