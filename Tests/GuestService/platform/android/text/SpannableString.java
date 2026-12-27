package android.text;

public record SpannableString(String text) implements CharSequence {
    public int length() { return text.length(); }
    public char charAt(int index) { return text.charAt(index); }
    public CharSequence subSequence(int start, int end) { return text.substring(start, end); }
    public void setSpan(Object span, int start, int end, int flags) { throw new AssertionError(); }
}
