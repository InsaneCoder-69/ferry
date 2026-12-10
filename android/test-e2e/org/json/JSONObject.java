package org.json;
import java.util.*;
/** Host stand-in for Android's org.json, flat objects of strings, numbers and booleans only (enough for Link.java). */
public class JSONObject {
  private final LinkedHashMap<String,Object> m = new LinkedHashMap<>();
  public JSONObject() {}
  public JSONObject(String s) throws Exception {
    int[] i = {0}; ws(s,i); expect(s,i,'{'); ws(s,i);
    if (s.charAt(i[0]) == '}') return;
    while (true) { ws(s,i); String k = str(s,i); ws(s,i); expect(s,i,':'); ws(s,i); m.put(k, val(s,i)); ws(s,i);
      char c = s.charAt(i[0]++); if (c == '}') break; if (c != ',') throw new Exception("bad json at " + i[0]); }
  }
  static void ws(String s,int[] i){ while (i[0]<s.length() && Character.isWhitespace(s.charAt(i[0]))) i[0]++; }
  static void expect(String s,int[] i,char c) throws Exception { if (s.charAt(i[0]++) != c) throw new Exception("expected " + c); }
  static String str(String s,int[] i) throws Exception { expect(s,i,'"'); StringBuilder b = new StringBuilder();
    while (true) { char c = s.charAt(i[0]++); if (c == '"') return b.toString();
      if (c == '\\') { char e = s.charAt(i[0]++); switch (e) { case 'n': b.append('\n'); break; case 't': b.append('\t'); break; case 'r': b.append('\r'); break;
        case 'u': b.append((char) Integer.parseInt(s.substring(i[0], i[0]+4), 16)); i[0]+=4; break; default: b.append(e); } }
      else b.append(c); } }
  static Object val(String s,int[] i) throws Exception { char c = s.charAt(i[0]);
    if (c == '"') return str(s,i);
    if (s.startsWith("true", i[0])) { i[0]+=4; return true; } if (s.startsWith("false", i[0])) { i[0]+=5; return false; }
    int j = i[0]; while (j < s.length() && "-+.eE0123456789".indexOf(s.charAt(j)) >= 0) j++;
    String n = s.substring(i[0], j); i[0] = j; if (n.isEmpty()) throw new Exception("unsupported json value at " + j);
    return n.contains(".") ? (Object) Double.parseDouble(n) : (Object) Long.parseLong(n); }
  public JSONObject put(String k, Object v) { m.put(k, v); return this; }
  public JSONObject put(String k, long v) { m.put(k, v); return this; }
  public JSONObject put(String k, int v) { m.put(k, (long) v); return this; }
  public JSONObject put(String k, boolean v) { m.put(k, v); return this; }
  public boolean has(String k) { return m.containsKey(k); }
  public String getString(String k) throws Exception { Object v = m.get(k); if (v == null) throw new Exception("no " + k); return v.toString(); }
  public String optString(String k) { return optString(k, ""); }
  public String optString(String k, String d) { Object v = m.get(k); return v == null ? d : v.toString(); }
  public long optLong(String k) { Object v = m.get(k); return v instanceof Number ? ((Number) v).longValue() : 0; }
  public Object opt(String k) { return m.get(k); }
  public Iterator<String> keys() { return m.keySet().iterator(); }
  @Override public String toString() { StringBuilder b = new StringBuilder("{"); boolean first = true;
    for (Map.Entry<String,Object> e : m.entrySet()) { if (!first) b.append(','); first = false; b.append(q(e.getKey())).append(':');
      Object v = e.getValue(); b.append(v instanceof String ? q((String) v) : String.valueOf(v)); }
    return b.append('}').toString(); }
  static String q(String s) { StringBuilder b = new StringBuilder("\""); for (char c : s.toCharArray()) {
      if (c == '"' || c == '\\') b.append('\\').append(c); else if (c == '\n') b.append("\\n"); else if (c < 0x20) b.append(String.format("\\u%04x", (int) c)); else b.append(c); }
    return b.append('"').toString(); }
}