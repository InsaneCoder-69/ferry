package org.json;
import java.util.*;
/** Bench stand-in for Android's org.json, with nested objects and arrays (the repo's test stub is flat only). */
public class JSONObject {
  final LinkedHashMap<String,Object> m = new LinkedHashMap<>();
  public static final Object NULL = new Object() { public String toString() { return "null"; } };
  public JSONObject() {}
  public JSONObject(Map<?,?> src) { for (Map.Entry<?,?> e : src.entrySet()) m.put(String.valueOf(e.getKey()), wrap(e.getValue())); }
  public JSONObject(String s) throws JSONException { int[] i = {0}; Object o = P.val(s, i); if (!(o instanceof JSONObject)) throw new JSONException("not an object"); m.putAll(((JSONObject) o).m); }
  static Object wrap(Object v) {
    if (v == null) return NULL;
    if (v instanceof Collection) return new JSONArray((Collection<?>) v);
    if (v instanceof Map) return new JSONObject((Map<?,?>) v);
    if (v instanceof Integer || v instanceof Short || v instanceof Byte) return ((Number) v).longValue();
    if (v instanceof Float) return ((Float) v).doubleValue();
    return v;
  }
  public JSONObject put(String k, Object v) throws JSONException { if (v == null) m.remove(k); else m.put(k, wrap(v)); return this; }
  public JSONObject put(String k, long v) throws JSONException { m.put(k, v); return this; }
  public JSONObject put(String k, int v) throws JSONException { m.put(k, (long) v); return this; }
  public JSONObject put(String k, double v) throws JSONException { m.put(k, v); return this; }
  public JSONObject put(String k, boolean v) throws JSONException { m.put(k, v); return this; }
  public JSONObject putOpt(String k, Object v) throws JSONException { if (k != null && v != null) put(k, v); return this; }
  public Object remove(String k) { return m.remove(k); }
  public boolean has(String k) { return m.containsKey(k); }
  public boolean isNull(String k) { Object v = m.get(k); return v == null || v == NULL; }
  public int length() { return m.size(); }
  public Iterator<String> keys() { return m.keySet().iterator(); }
  public Object opt(String k) { return m.get(k); }
  public Object get(String k) throws JSONException { Object v = m.get(k); if (v == null) throw new JSONException("No value for " + k); return v; }
  public String getString(String k) throws JSONException { return get(k).toString(); }
  public long getLong(String k) throws JSONException { Object v = get(k); if (v instanceof Number) return ((Number) v).longValue(); try { return (long) Double.parseDouble(v.toString()); } catch (NumberFormatException e) { throw new JSONException(k + " not a number"); } }
  public int getInt(String k) throws JSONException { return (int) getLong(k); }
  public double getDouble(String k) throws JSONException { Object v = get(k); if (v instanceof Number) return ((Number) v).doubleValue(); try { return Double.parseDouble(v.toString()); } catch (NumberFormatException e) { throw new JSONException(k + " not a number"); } }
  public boolean getBoolean(String k) throws JSONException { Object v = get(k); if (v instanceof Boolean) return (Boolean) v; if ("true".equalsIgnoreCase(v.toString())) return true; if ("false".equalsIgnoreCase(v.toString())) return false; throw new JSONException(k + " not a boolean"); }
  public JSONObject getJSONObject(String k) throws JSONException { Object v = get(k); if (v instanceof JSONObject) return (JSONObject) v; throw new JSONException(k + " not an object"); }
  public JSONArray getJSONArray(String k) throws JSONException { Object v = get(k); if (v instanceof JSONArray) return (JSONArray) v; throw new JSONException(k + " not an array"); }
  public String optString(String k) { return optString(k, ""); }
  public String optString(String k, String d) { Object v = m.get(k); return v == null || v == NULL ? d : v.toString(); }
  public long optLong(String k) { return optLong(k, 0); }
  public long optLong(String k, long d) { Object v = m.get(k); if (v instanceof Number) return ((Number) v).longValue(); if (v instanceof String) try { return (long) Double.parseDouble((String) v); } catch (NumberFormatException e) { } return d; }
  public int optInt(String k) { return (int) optLong(k, 0); }
  public int optInt(String k, int d) { return (int) optLong(k, d); }
  public double optDouble(String k) { return optDouble(k, Double.NaN); }
  public double optDouble(String k, double d) { Object v = m.get(k); if (v instanceof Number) return ((Number) v).doubleValue(); if (v instanceof String) try { return Double.parseDouble((String) v); } catch (NumberFormatException e) { } return d; }
  public boolean optBoolean(String k) { return optBoolean(k, false); }
  public boolean optBoolean(String k, boolean d) { Object v = m.get(k); if (v instanceof Boolean) return (Boolean) v; if (v instanceof String) { if ("true".equalsIgnoreCase((String) v)) return true; if ("false".equalsIgnoreCase((String) v)) return false; } return d; }
  public JSONObject optJSONObject(String k) { Object v = m.get(k); return v instanceof JSONObject ? (JSONObject) v : null; }
  public JSONArray optJSONArray(String k) { Object v = m.get(k); return v instanceof JSONArray ? (JSONArray) v : null; }
  @Override public String toString() { StringBuilder b = new StringBuilder(); P.write(b, this); return b.toString(); }
  public String toString(int indent) { return toString(); }
  public static String quote(String s) { StringBuilder b = new StringBuilder(); P.q(b, s); return b.toString(); }

  static final class P {
    static void ws(String s, int[] i) { while (i[0] < s.length() && Character.isWhitespace(s.charAt(i[0]))) i[0]++; }
    static char at(String s, int[] i) throws JSONException { if (i[0] >= s.length()) throw new JSONException("End of input"); return s.charAt(i[0]); }
    static Object val(String s, int[] i) throws JSONException {
      ws(s, i); char c = at(s, i);
      if (c == '{') { i[0]++; JSONObject o = new JSONObject(); ws(s, i); if (at(s, i) == '}') { i[0]++; return o; }
        while (true) { ws(s, i); if (at(s, i) != '"') throw new JSONException("Expected name at " + i[0]); String k = str(s, i); ws(s, i);
          if (at(s, i) != ':') throw new JSONException("Expected : at " + i[0]); i[0]++; o.m.put(k, val(s, i)); ws(s, i);
          char d = at(s, i); i[0]++; if (d == '}') return o; if (d != ',') throw new JSONException("Expected , at " + i[0]); } }
      if (c == '[') { i[0]++; JSONArray a = new JSONArray(); ws(s, i); if (at(s, i) == ']') { i[0]++; return a; }
        while (true) { a.l.add(val(s, i)); ws(s, i); char d = at(s, i); i[0]++; if (d == ']') return a; if (d != ',') throw new JSONException("Expected , at " + i[0]); } }
      if (c == '"') return str(s, i);
      if (s.startsWith("true", i[0])) { i[0] += 4; return true; }
      if (s.startsWith("false", i[0])) { i[0] += 5; return false; }
      if (s.startsWith("null", i[0])) { i[0] += 4; return NULL; }
      int j = i[0]; while (j < s.length() && "-+.eE0123456789".indexOf(s.charAt(j)) >= 0) j++;
      String n = s.substring(i[0], j); if (n.isEmpty()) throw new JSONException("Unexpected character at " + j); i[0] = j;
      try { if (n.contains(".") || n.contains("e") || n.contains("E")) return Double.parseDouble(n); return Long.parseLong(n); }
      catch (NumberFormatException e) { return Double.parseDouble(n); }
    }
    static String str(String s, int[] i) throws JSONException { i[0]++; StringBuilder b = new StringBuilder();
      while (true) { char c = at(s, i); i[0]++; if (c == '"') return b.toString();
        if (c == '\\') { char e = at(s, i); i[0]++; switch (e) { case 'n': b.append('\n'); break; case 't': b.append('\t'); break; case 'r': b.append('\r'); break;
          case 'b': b.append('\b'); break; case 'f': b.append('\f'); break;
          case 'u': b.append((char) Integer.parseInt(s.substring(i[0], i[0] + 4), 16)); i[0] += 4; break; default: b.append(e); } }
        else b.append(c); } }
    static void q(StringBuilder b, String s) { b.append('"'); for (char c : s.toCharArray()) {
        if (c == '"' || c == '\\') b.append('\\').append(c); else if (c == '\n') b.append("\\n"); else if (c == '\r') b.append("\\r"); else if (c == '\t') b.append("\\t");
        else if (c < 0x20 || c == ' ' || c == ' ') b.append(String.format("\\u%04x", (int) c)); else b.append(c); }
      b.append('"'); }
    static void write(StringBuilder b, Object v) {
      if (v instanceof JSONObject) { b.append('{'); boolean f = true; for (Map.Entry<String, Object> e : ((JSONObject) v).m.entrySet()) { if (!f) b.append(','); f = false; q(b, e.getKey()); b.append(':'); write(b, e.getValue()); } b.append('}'); }
      else if (v instanceof JSONArray) { b.append('['); boolean f = true; for (Object o : ((JSONArray) v).l) { if (!f) b.append(','); f = false; write(b, o); } b.append(']'); }
      else if (v instanceof String) q(b, (String) v);
      else if (v instanceof Double) { double d = (Double) v; if (d == Math.rint(d) && Math.abs(d) < 1e15) b.append((long) d); else b.append(d); }
      else b.append(String.valueOf(v));
    }
  }
}
