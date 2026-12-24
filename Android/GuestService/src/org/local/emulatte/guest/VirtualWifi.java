package org.local.emulatte.guest;

import android.content.Context;
import android.net.wifi.SupplicantState;
import android.net.wifi.WifiConfiguration;
import android.net.wifi.WifiManager;
import android.os.SystemClock;
import android.provider.Settings;

/**
 * Turns Wi-Fi on and joins the access point that Cuttlefish's setup_wifi creates over eth2.
 *
 * <p>AOSP ships with Wi-Fi off and nothing saved. It also stops rejoining a saved network that has
 * failed an internet check, for example because the Mac was offline, and remembers that across
 * restarts. An explicit connect clears it, so this runs at every start.
 */
final class VirtualWifi implements Runnable {
    // WifiConfiguration expects the quotes.
    private static final String SSID = "\"VirtWifi\"";

    private final Context mContext;
    private final WifiManager mWifi;

    VirtualWifi(Context context) {
        mContext = context;
        mWifi = context.getSystemService(WifiManager.class);
    }

    @Override
    public void run() {
        if (mWifi != null) {
            WifiRetry.run(this::isSettled, SystemClock::sleep);
        }
    }

    /** Takes the next step towards a connection. Returns true once there is nothing left to do. */
    @SuppressWarnings("deprecation") // The replacements need the user's approval in Android.
    private boolean isSettled(boolean mayConnect) {
        if (Settings.Global.getInt(mContext.getContentResolver(),
                Settings.Global.AIRPLANE_MODE_ON, 0) != 0) {
            return true;
        }
        int state = mWifi.getWifiState();
        if (state != WifiManager.WIFI_STATE_ENABLED) {
            if (state == WifiManager.WIFI_STATE_DISABLED) {
                mWifi.setWifiEnabled(true);
            }
            return false;
        }
        if (mWifi.getConnectionInfo().getSupplicantState() == SupplicantState.COMPLETED) {
            return true;
        }
        if (!mayConnect) {
            // Android usually rejoins by itself. Saving the network again would reset choices the
            // user made for it in Settings, such as treating it as metered.
            return false;
        }
        WifiConfiguration network = new WifiConfiguration();
        network.SSID = SSID;
        network.setSecurityParams(WifiConfiguration.SECURITY_TYPE_OPEN);
        // This saves the network the first time and updates the same entry after that. Android
        // ignores the call if it is already connecting.
        mWifi.connect(network, null);
        return false;
    }
}
