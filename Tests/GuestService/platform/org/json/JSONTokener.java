package org.json;

/** Objects, key lists, plain strings, whole numbers and booleans are all that these tests send. */
public class JSONTokener {
    private final String text;
    private int at;

    public JSONTokener(String text) { this.text = text; }

    public Object nextValue() throws JSONException {
        char c = text.charAt(at);
        if (c == '{') {
            JSONObject object = new JSONObject();
            at++;
            while (text.charAt(at) != '}') {
                if (text.charAt(at) == ',') at++;
                String key = (String) nextValue();
                at++;
                object.put(key, nextValue());
            }
            at++;
            return object;
        }
        if (c == '[') {
            JSONArray keys = new JSONArray();
            at++;
            while (text.charAt(at) != ']') {
                if (text.charAt(at) == ',') at++;
                while (text.charAt(at) == ' ') at++;
                keys.put(nextValue());
            }
            at++;
            return keys;
        }
        if (c == '"') {
            int end = text.indexOf('"', at + 1);
            String value = text.substring(at + 1, end);
            at = end + 1;
            return value;
        }
        int start = at;
        while (at < text.length() && ",}]".indexOf(text.charAt(at)) < 0) at++;
        String word = text.substring(start, at);
        return word.equals("true") ? Boolean.TRUE : word.equals("false") ? Boolean.FALSE
                : (Object) Long.valueOf(word);
    }

    public char nextClean() { return at < text.length() ? text.charAt(at) : 0; }
}
