package android.content;

import android.net.Uri;

import java.util.ArrayList;

public final class ClipData {
    public static final class Item {
        private final CharSequence text;
        private final Uri uri;
        Item(CharSequence text) { this.text = text; uri = null; }
        public Item(Uri uri) { this.uri = uri; text = null; }
        public CharSequence getText() { return text; }
        public String getHtmlText() { return null; }
        public Uri getUri() { return uri; }
        public Object getIntent() { return null; }
        public Object getIntentSender() { return null; }
    }

    private final ClipDescription description = new ClipDescription();
    private final ArrayList<Item> items = new ArrayList<>();

    private ClipData(Item item) { items.add(item); }
    public static ClipData newPlainText(CharSequence label, CharSequence text) {
        return new ClipData(new Item(text));
    }
    public static ClipData newRawUri(CharSequence label, Uri uri) { return new ClipData(new Item(uri)); }
    public void addItem(Item item) { items.add(item); }
    public ClipDescription getDescription() { return description; }
    public int getItemCount() { return items.size(); }
    public Item getItemAt(int index) { return items.get(index); }
}
