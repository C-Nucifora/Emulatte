package org.local.emulatte.guest;

import android.app.ActivityManager;
import android.app.LocaleManager;
import android.app.UiModeManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.os.LocaleList;
import android.os.RemoteException;
import android.os.SystemProperties;
import android.provider.Settings;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import org.local.emulatte.guest.HostStateRules.ConfigurationChange;
import org.local.emulatte.guest.HostStateRules.Item;
import org.local.emulatte.guest.HostStateRules.Write;

import java.util.ArrayList;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;

/**
 * Makes Android's appearance, time format, font scale, languages, motion and contrast match the
 * Mac, until the user changes one of them in Android. {@link HostStateRules} decides; this class
 * reads and writes.
 */
final class HostState {
    private static final String TAG = "EmulatteGuestService";

    private final Context mContext;
    private final ContentResolver mResolver;
    private final UiModeManager mUiMode;
    private final LocaleManager mLocales;

    HostState(Context context) {
        mContext = context;
        mResolver = context.getContentResolver();
        mUiMode = context.getSystemService(UiModeManager.class);
        mLocales = context.getSystemService(LocaleManager.class);
    }

    /** Synchronized because each item is read, compared and then written. */
    synchronized void apply(JSONObject json, JSONObject reply)
            throws RequestException, JSONException {
        HostStateRules.Request request = HostStateRules.parse(
                json.opt("appearance"), json.opt("hour24"), json.opt("fontScale"),
                list(json.opt("languages")), json.opt("reduceMotion"),
                json.opt("increaseContrast"), list(json.opt("resume")));
        String languages = request.wanted().get(Item.LANGUAGES);
        if (languages != null) {
            // Match ActivityTaskManagerService's choice for persist.sys.locale.
            LocaleList locales = LocaleList.forLanguageTags(languages);
            int best = locales.size() == 1 ? 0 : Math.max(0, locales.getFirstMatchIndex(
                    Resources.getSystem().getAssets().getLocales()));
            HostStateRules.checkSystemLocale(locales.get(best).toLanguageTag(),
                    SystemProperties.PROP_VALUE_MAX);
        }
        SharedPreferences store =
                mContext.getSharedPreferences("host_state", Context.MODE_PRIVATE);
        JSONArray following = new JSONArray();
        List<String> refused = new ArrayList<>();
        Map<Item, Write> configuration = new EnumMap<>(Item.class);
        for (Item item : Item.values()) {
            try {
                String current = read(item);
                String wanted = request.wanted().get(item);
                HostStateRules.Decision decision = HostStateRules.decide(load(store, item),
                        current, factory(item), wanted, request.resume().contains(item));
                HostStateRules.Memory memory = decision.memory();
                if (decision.write()) {
                    Write write = new Write(current, wanted);
                    switch (item) {
                        case APPEARANCE -> mUiMode.setNightMode(wanted.equals("dark")
                                ? UiModeManager.MODE_NIGHT_YES : UiModeManager.MODE_NIGHT_NO);
                        case HOUR24 -> {
                            require(Settings.System.putString(mResolver,
                                    Settings.System.TIME_12_24, wanted), item);
                            announceTimeFormat(wanted.equals("24"));
                        }
                        case FONT_SCALE, LANGUAGES -> {
                            configuration.put(item, write);
                            continue;
                        }
                        case REDUCE_MOTION -> writeMotion(wanted);
                        case INCREASE_CONTRAST -> writeContrast(wanted);
                    }
                    memory = write.confirm(read(item));
                }
                remember(store, following, item, memory);
            } catch (RequestException | RemoteException | RuntimeException e) {
                recordFailure(refused, item, e);
            }
        }
        if (!configuration.isEmpty()) {
            applyConfiguration(configuration, store, following, refused);
        }
        if (!refused.isEmpty()) {
            throw new RequestException("Android refused " + String.join(", ", refused));
        }
        reply.put("following", following);
        // Every item is in one of the two, so the Mac can tell a stopped item from one that this
        // guest does not know.
        JSONArray held = new JSONArray();
        for (Item item : Item.values()) {
            if (load(store, item).held()) {
                held.put(item.field);
            }
        }
        reply.put("held", held);
    }

    // Android posts a snapshot of both settings for persistence after updating the live
    // configuration. Mixing direct setting writes with these snapshots can lose a later write.
    private void applyConfiguration(Map<Item, Write> writes, SharedPreferences store,
            JSONArray following, List<String> refused) {
        try {
            ConfigurationChange delta = ConfigurationChange.from(writes);
            Configuration change = new Configuration();
            change.fontScale = delta.fontScale();
            if (delta.languages() != null) {
                change.setLocales(LocaleList.forLanguageTags(delta.languages()));
                change.userSetLocale = true;
            }
            ActivityManager.getService().updatePersistentConfigurationWithAttribution(
                    change, mContext.getOpPackageName(), null);
        } catch (RemoteException | RuntimeException e) {
            for (Item item : writes.keySet()) {
                recordFailure(refused, item, e);
            }
            return;
        }
        for (Item item : writes.keySet()) {
            try {
                remember(store, following, item, writes.get(item).confirm(read(item)));
            } catch (RequestException | RemoteException | RuntimeException e) {
                recordFailure(refused, item, e);
            }
        }
    }

    private static void recordFailure(List<String> refused, Item item, Exception e) {
        Log.e(TAG, "host.state " + item.field + " failed: " + e.getClass().getSimpleName());
        refused.add(item.field);
    }

    private String read(Item item) throws RemoteException {
        return switch (item) {
            case APPEARANCE -> switch (mUiMode.getNightMode()) {
                case UiModeManager.MODE_NIGHT_NO -> "light";
                case UiModeManager.MODE_NIGHT_YES -> "dark";
                // A schedule, which only the user can have chosen.
                default -> "scheduled";
            };
            case HOUR24 -> {
                String value = Settings.System.getString(mResolver, Settings.System.TIME_12_24);
                yield value == null ? "" : value;
            }
            case FONT_SCALE -> Float.toString(
                    ActivityManager.getService().getConfiguration().fontScale);
            case LANGUAGES -> mLocales.getSystemLocales().toLanguageTags();
            case REDUCE_MOTION -> HostStateRules.motion(
                    animationScale(Settings.Global.WINDOW_ANIMATION_SCALE),
                    animationScale(Settings.Global.TRANSITION_ANIMATION_SCALE),
                    animationScale(Settings.Global.ANIMATOR_DURATION_SCALE));
            case INCREASE_CONTRAST -> HostStateRules.contrast(
                    Settings.Secure.getFloat(mResolver, Settings.Secure.CONTRAST_LEVEL, 0),
                    Settings.Secure.getInt(mResolver,
                            Settings.Secure.ACCESSIBILITY_HIGH_TEXT_CONTRAST_ENABLED, 0));
        };
    }

    private float animationScale(String name) {
        return Settings.Global.getFloat(mResolver, name, 1);
    }

    /** What Settings' "Remove animations" switch writes. WindowManager watches all three. */
    private void writeMotion(String wanted) throws RequestException {
        float scale = wanted.equals(HostStateRules.REDUCED_MOTION) ? 0 : 1;
        for (String name : new String[] {Settings.Global.WINDOW_ANIMATION_SCALE,
                Settings.Global.TRANSITION_ANIMATION_SCALE,
                Settings.Global.ANIMATOR_DURATION_SCALE}) {
            require(Settings.Global.putFloat(mResolver, name, scale), Item.REDUCE_MOTION);
        }
    }

    /** What Settings' colour contrast and outline text controls write. */
    private void writeContrast(String wanted) throws RequestException {
        boolean on = wanted.equals(HostStateRules.INCREASED_CONTRAST);
        // As Settings does. Without PROMPT_UNNECESSARY, 2, Settings turns high contrast text off
        // after a system update and asks the user to choose again.
        require(Settings.Secure.putInt(mResolver,
                Settings.Secure.ACCESSIBILITY_HCT_RECT_PROMPT_STATUS, 2), Item.INCREASE_CONTRAST);
        require(Settings.Secure.putFloat(mResolver, Settings.Secure.CONTRAST_LEVEL, on ? 1 : 0),
                Item.INCREASE_CONTRAST);
        require(Settings.Secure.putInt(mResolver,
                        Settings.Secure.ACCESSIBILITY_HIGH_TEXT_CONTRAST_ENABLED, on ? 1 : 0),
                Item.INCREASE_CONTRAST);
    }

    private String factory(Item item) {
        return switch (item) {
            // config_defaultNightMode is "no" in AOSP and the image does not change it.
            case APPEARANCE -> "light";
            case HOUR24 -> "";
            case FONT_SCALE -> Float.toString(defaultFontScale());
            // AOSP's product locale. This domain cannot read ro.product.locale.
            case LANGUAGES -> "en-US";
            case REDUCE_MOTION -> HostStateRules.FULL_MOTION;
            case INCREASE_CONTRAST -> HostStateRules.STANDARD_CONTRAST;
        };
    }

    /**
     * Tells running apps about the new time format, as Settings does. TIME_SET is a protected
     * broadcast, which Android lets a persistent system app send.
     */
    private void announceTimeFormat(boolean use24Hour) {
        Intent changed = new Intent(Intent.ACTION_TIME_CHANGED)
                .addFlags(Intent.FLAG_RECEIVER_INCLUDE_BACKGROUND)
                .putExtra(Intent.EXTRA_TIME_PREF_24_HOUR_FORMAT, use24Hour
                        ? Intent.EXTRA_TIME_PREF_VALUE_USE_24_HOUR
                        : Intent.EXTRA_TIME_PREF_VALUE_USE_12_HOUR);
        mContext.sendBroadcast(changed);
    }

    private float defaultFontScale() {
        return Settings.System.getFloat(
                mResolver, Settings.System.DEFAULT_DEVICE_FONT_SCALE, 1.0f);
    }

    private static void require(boolean written, Item item) throws RequestException {
        if (!written) {
            throw new RequestException("Android refused " + item.field);
        }
    }

    private static HostStateRules.Memory load(SharedPreferences store, Item item) {
        return new HostStateRules.Memory(
                store.getBoolean(item.field + ".held", false),
                store.getString(item.field + ".requested", null),
                store.getString(item.field + ".applied", null));
    }

    private static void remember(SharedPreferences store, JSONArray following, Item item,
            HostStateRules.Memory memory) throws RequestException {
        if (!memory.held()) {
            following.put(item.field);
        }
        if (memory.equals(load(store, item))) {
            return;
        }
        require(store.edit()
                .putBoolean(item.field + ".held", memory.held())
                .putString(item.field + ".requested", memory.requested())
                .putString(item.field + ".applied", memory.applied())
                .commit(), item);
    }

    /** Turns a JSON array into a list. Other values pass through for the parser to reject. */
    private static Object list(Object value) {
        if (!(value instanceof JSONArray array)) {
            return value;
        }
        List<Object> list = new ArrayList<>();
        for (int i = 0; i < array.length(); i++) {
            list.add(array.opt(i));
        }
        return list;
    }
}
