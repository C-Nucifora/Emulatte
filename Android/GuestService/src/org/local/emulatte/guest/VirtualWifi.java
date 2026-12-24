package org.local.emulatte.guest;

import android.content.Context;
import android.net.wifi.SupplicantState;
import android.net.wifi.WifiConfiguration;
import android.net.wifi.WifiManager;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;

/**
 * Turns Wi-Fi on and joins the access point that Cuttlefish's setup_wifi creates over eth2.
 *
 * <p>AOSP ships with Wi-Fi off and nothing saved. It also stops rejoining a saved network that has
 * failed an internet check, for example because the Mac was offline, and remembers that across
 * restarts. An explicit connect clears it, so this runs at every start.
 */
final class VirtualWifi implements Runnable {
    private static final String TAG = "EmulatteGuestService";
    // WifiConfiguration expects the quotes.
    private static final String SSID = "\"VirtWifi\"";
    private static final long RETRY_DELAY_MS = 5_000;
    private static final int PASSES = 60;
    private static final int GRACE_PASSES = 2;

    private final Context mContext;
    private final WifiManager mWifi;

    VirtualWifi(Context context) {
        mContext = context;
        mWifi = context.getSystemService(WifiManager.class);
    }

    // As in VsockServer, nothing may escape this thread.
    @Override
    public void run() {
        for (int pass = 0; pass < PASSES; pass++) {
            try {
                if (isSettled(pass)) {
                    return;
                }
            } catch (Throwable t) {
                Log.w(TAG, "could not join Wi-Fi, retrying", t);
            }
            SystemClock.sleep(RETRY_DELAY_MS);
        }
        Log.e(TAG, "gave up joining Wi-Fi until the next start");
    }

    /** Takes the next step towards a connection. Returns true once there is nothing left to do. */
    @SuppressWarnings("deprecation") // The replacements need the user's approval in Android.
    private boolean isSettled(int pass) {
        if (Settings.Global.getInt(mContext.getContentResolver(),
                Settings.Global.AIRPLANE_MODE_ON, 0) != 0) {
            return true;
        }
        if (!mWifi.isWifiEnabled()) {
            mWifi.setWifiEnabled(true);
            return false;
        }
        if (mWifi.getConnectionInfo().getSupplicantState() == SupplicantState.COMPLETED) {
            return true;
        }
        if (pass < GRACE_PASSES) {
            // Android usually rejoins by itself. Saving the network again would reset choices the
            // user made for it in Settings, such as treating it as metered.
            return false;
        }
        WifiConfiguration network = new WifiConfiguration();
        network.SSID = SSID;
        network.setSecurityParams(WifiConfiguration.SECURITY_TYPE_OPEN);
        // This saves the network the first time and updates the same entry after that. Android
        // ignores the call if it is already connecting. The next pass checks the outcome.
        mWifi.connect(network, null);
        return false;
    }
}
