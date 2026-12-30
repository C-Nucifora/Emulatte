package android.content;

public final class ClipData {
    public static final class Item {
        private final CharSequence text;
        Item(CharSequence text) { this.text = text; }
        public CharSequence getText() { return text; }
        public String getHtmlText() { return null; }
        public Object getUri() { return null; }
        public Object getIntent() { return null; }
        public Object getIntentSender() { return null; }
    }

    private final ClipDescription description = new ClipDescription();
    private final Item item;

    private ClipData(CharSequence text) { item = new Item(text); }
    public static ClipData newPlainText(CharSequence label, CharSequence text) { return new ClipData(text); }
    public ClipDescription getDescription() { return description; }
    public int getItemCount() { return 1; }
    public Item getItemAt(int index) {
        if (index != 0) throw new AssertionError();
        return item;
    }
}
