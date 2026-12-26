# Show Android notifications on your Mac

Mirroring starts off. Start Android on this Mac and unlock it.

1. In the library open **Sharing > Notifications**. Beside **Show public Android notifications**, click **Turn On…**.
2. Allow notifications from Emulatte in macOS.
3. If **Android System** opens, grant notification access to Emulatte Guest Service there. Return to **Sharing** and click **Turn On…** again.

Android gives the service broad access. It filters notifications before sending them to the Mac. For new public alerts, Notification Center receives the app's name, its package identifier, the title and the text. Private, sensitive and local-only alerts stay in Android.

Click an alert to open it in its app. Clicking or dismissing a mirrored alert on the Mac sends that action to Android. A crash can leave alerts in Notification Center until you next open the main Emulatte app. Another open copy that manages Android keeps its alerts. Mirroring keeps Android from pausing automatically. Locking or pausing Android clears mirrored alerts.

Click **Turn Off** to stop mirroring. To revoke the permission inside Android too, open Android Settings and turn off notification access for Emulatte Guest Service. When Emulatte detects that Android has withdrawn it, it clears mirrored alerts and turns off mirroring. To resume, restore access and choose **Turn On…** again.

[Choose when Android runs](Background.md) · [User guide](README.md)
