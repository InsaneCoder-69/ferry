package org.json;
import java.util.*;
public class JSONArray {
  final List<Object> l = new ArrayList<>();
  public JSONArray() {}
  public JSONArray(Collection<?> c) { for (Object o : c) l.add(JSONObject.wrap(o)); }
  public JSONArray(String s) throws JSONException { int[] i = {0}; Object o = JSONObject.P.val(s, i); if (!(o instanceof JSONArray)) throw new JSONException("not an array"); l.addAll(((JSONArray) o).l); }
  public int length() { return l.size(); }
  public JSONArray put(Object v) { l.add(JSONObject.wrap(v)); return this; }
  public JSONArray put(long v) { l.add(v); return this; }
  public JSONArray put(int v) { l.add((long) v); return this; }
  public JSONArray put(boolean v) { l.add(v); return this; }
  public Object opt(int i) { return i >= 0 && i < l.size() ? l.get(i) : null; }
  public Object get(int i) throws JSONException { Object v = opt(i); if (v == null) throw new JSONException("Index " + i + " out of range"); return v; }
  public String getString(int i) throws JSONException { return get(i).toString(); }
  public String optString(int i) { Object v = opt(i); return v == null || v == JSONObject.NULL ? "" : v.toString(); }
  public long optLong(int i) { Object v = opt(i); return v instanceof Number ? ((Number) v).longValue() : 0; }
  public long getLong(int i) throws JSONException { Object v = get(i); if (v instanceof Number) return ((Number) v).longValue(); throw new JSONException("not a number"); }
  public int getInt(int i) throws JSONException { return (int) getLong(i); }
  public int optInt(int i) { return (int) optLong(i); }
  public JSONObject getJSONObject(int i) throws JSONException { Object v = get(i); if (v instanceof JSONObject) return (JSONObject) v; throw new JSONException("not an object"); }
  public JSONObject optJSONObject(int i) { Object v = opt(i); return v instanceof JSONObject ? (JSONObject) v : null; }
  public JSONArray optJSONArray(int i) { Object v = opt(i); return v instanceof JSONArray ? (JSONArray) v : null; }
  @Override public String toString() { StringBuilder b = new StringBuilder(); JSONObject.P.write(b, this); return b.toString(); }
}
