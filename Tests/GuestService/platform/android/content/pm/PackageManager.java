package android.content.pm;

import android.content.Intent;

public class PackageManager {
    public static final int MATCH_DEFAULT_ONLY = 0x10000, MATCH_SYSTEM_ONLY = 0x100000;
    public record ResolveInfoFlags(long value) {
        public static ResolveInfoFlags of(long value) { return new ResolveInfoFlags(value); }
    }
    public ResolveInfo resolveActivity(Intent intent, ResolveInfoFlags flags) {
        return new ResolveInfo();
    }
}
