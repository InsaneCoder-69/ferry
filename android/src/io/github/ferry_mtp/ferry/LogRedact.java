package io.github.ferry_mtp.ferry;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The log a person shares for a bug report (P6.7), with personal fields removed. Same rules, same order and same test
 * vectors as the Mac's LogRedact.swift: names this device knows, anything in quotes, e-mail, hardware and IP addresses,
 * phone numbers, home folders, the phone's own hotspot names. Times, versions, states and reasons stay.
 */
final class LogRedact {
    private static final String[][] RULES = {
        {"[\\w.+-]+@[\\w-]+(?:\\.[\\w-]+)+", "<email>"},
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
    };
    private static final Pattern[] PATTERNS = new Pattern[RULES.length];
    static { for (int i = 0; i < RULES.length; i++) PATTERNS[i] = Pattern.compile(RULES[i][0], Pattern.UNICODE_CHARACTER_CLASS); }

    static String clean(String text, String... names) {
        String s = text;
        List<String> ns = new ArrayList<>();
        for (String n : names) if (n != null && n.trim().length() >= 3 && !ns.contains(n.trim())) ns.add(n.trim());
        ns.sort((a, b) -> b.length() - a.length());
        for (String n : ns) s = Pattern.compile(Pattern.quote(n), Pattern.CASE_INSENSITIVE | Pattern.UNICODE_CASE).matcher(s).replaceAll("<name>");
        for (int i = 0; i < RULES.length; i++) s = PATTERNS[i].matcher(s).replaceAll(Matcher.quoteReplacement(RULES[i][1]));
        return s;
    }

    /** This process's own log lines (an app may read its own; no permission), newest last, at most ~200 KB (the share
     *  sheet carries it as text, and Android refuses intents near 1 MB). */
    static String ownLog() {
        StringBuilder b = new StringBuilder();
        try {
            Process p = new ProcessBuilder("logcat", "-d", "-v", "time", "--pid=" + android.os.Process.myPid()).redirectErrorStream(true).start();
            try (java.io.BufferedReader r = new java.io.BufferedReader(new java.io.InputStreamReader(p.getInputStream()))) {
                String l;
                while ((l = r.readLine()) != null) { b.append(l).append('\n'); if (b.length() > 400_000) b.delete(0, b.length() - 200_000); }
            }
        } catch (Exception e) { b.append("(could not read this phone's log: ").append(e.getClass().getSimpleName()).append(")\n"); }
        return b.length() > 200_000 ? b.substring(b.length() - 200_000) : b.toString();
    }

    static String header(String version) {
        return String.format(Locale.US, "Ferry phone log, version %s, Android %s (API %d), %s\n", version,
                android.os.Build.VERSION.RELEASE, android.os.Build.VERSION.SDK_INT, android.os.Build.MANUFACTURER);
    }
}
