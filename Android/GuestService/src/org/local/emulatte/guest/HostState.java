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

import java.util.ArrayList;
import java.util.List;

/**
 * Makes Android's appearance, time format, font scale and languages match the Mac, until the user
 * changes one of them in Android. {@link HostStateRules} decides; this class reads and writes.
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
                list(json.opt("languages")), list(json.opt("resume")));
        String languages = request.wanted().get(HostStateRules.Item.LANGUAGES);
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
        for (HostStateRules.Item item : HostStateRules.Item.values()) {
            try {
                HostStateRules.Memory memory = update(item, load(store, item),
                        request.wanted().get(item), request.resume().contains(item));
                save(store, item, memory);
                if (!memory.held()) {
                    following.put(item.field);
                }
            } catch (RequestException | RemoteException | RuntimeException e) {
                // One refusal should not leave the other items unapplied.
                Log.e(TAG, "host.state " + item.field + " failed: " + e.getClass().getSimpleName());
                refused.add(item.field);
            }
        }
        if (!refused.isEmpty()) {
            throw new RequestException("Android refused " + String.join(", ", refused));
        }
        reply.put("following", following);
    }

    private HostStateRules.Memory update(HostStateRules.Item item, HostStateRules.Memory memory,
            String wanted, boolean resume) throws RequestException, RemoteException {
        String current = read(item);
        HostStateRules.Decision decision =
                HostStateRules.decide(memory, current, factory(item), wanted, resume);
        if (!decision.write()) {
            return decision.memory();
        }
        write(item, wanted);
        String applied = read(item);
        // Some setters refuse by doing nothing.
        if (!applied.equals(wanted) && applied.equals(current)) {
            throw new RequestException("Android refused " + item.field);
        }
        return new HostStateRules.Memory(false, wanted, applied);
    }

    private String read(HostStateRules.Item item) {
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
            case FONT_SCALE -> Float.toString(fontScale());
            case LANGUAGES -> mLocales.getSystemLocales().toLanguageTags();
        };
    }

    private String factory(HostStateRules.Item item) {
        return switch (item) {
            // config_defaultNightMode is "no" in AOSP and the image does not change it.
            case APPEARANCE -> "light";
            case HOUR24 -> "";
            case FONT_SCALE -> Float.toString(defaultFontScale());
            // AOSP's product locale. This domain cannot read ro.product.locale.
            case LANGUAGES -> "en-US";
        };
    }

    private void write(HostStateRules.Item item, String value)
            throws RequestException, RemoteException {
        switch (item) {
            case APPEARANCE -> mUiMode.setNightMode(value.equals("dark")
                    ? UiModeManager.MODE_NIGHT_YES : UiModeManager.MODE_NIGHT_NO);
            case HOUR24 -> {
                require(Settings.System.putString(mResolver, Settings.System.TIME_12_24, value),
                        item);
                announceTimeFormat(value.equals("24"));
            }
            case FONT_SCALE -> require(Settings.System.putFloat(
                    mResolver, Settings.System.FONT_SCALE, Float.parseFloat(value)), item);
            case LANGUAGES -> setSystemLocales(LocaleList.forLanguageTags(value));
        }
    }

    /**
     * The update that Settings makes through LocalePicker. It also carries the font scale, because
     * Android writes the whole configuration back to the settings and could otherwise restore the
     * old scale while its observer for a new one is still pending.
     */
    private void setSystemLocales(LocaleList locales) throws RemoteException {
        Configuration change = new Configuration();
        change.setLocales(locales);
        change.userSetLocale = true;
        change.fontScale = fontScale();
        ActivityManager.getService().updatePersistentConfigurationWithAttribution(
                change, mContext.getOpPackageName(), null);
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

    private float fontScale() {
        return Settings.System.getFloat(mResolver, Settings.System.FONT_SCALE, defaultFontScale());
    }

    private float defaultFontScale() {
        return Settings.System.getFloat(
                mResolver, Settings.System.DEFAULT_DEVICE_FONT_SCALE, 1.0f);
    }

    private static void require(boolean written, HostStateRules.Item item)
            throws RequestException {
        if (!written) {
            throw new RequestException("Android refused " + item.field);
        }
    }

    private static HostStateRules.Memory load(SharedPreferences store, HostStateRules.Item item) {
        return new HostStateRules.Memory(
                store.getBoolean(item.field + ".held", false),
                store.getString(item.field + ".requested", null),
                store.getString(item.field + ".applied", null));
    }

    private static void save(SharedPreferences store, HostStateRules.Item item,
            HostStateRules.Memory memory) throws RequestException {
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
