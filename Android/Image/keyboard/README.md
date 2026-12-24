# Keyboard and app window defaults

Two files make Emulatte Keyboard the input method on every display. It is part of the [guest service](../../GuestService/README.md#text-input) and types what the Mac sends. Neither file needs root, adb or a step at run time.

| File | Installed as | Effect |
| --- | --- | --- |
| `emulatte-keyboard.xml` | `/system_ext/etc/sysconfig/emulatte-keyboard.xml` | Turns off the input method in AOSP's keyboard package |
| `display_settings.xml` | `/product/etc/display_settings.xml` | Keeps input local and removes tasks when an app display closes |

[keyboard.mk](keyboard.mk) installs both in the product. [The repack payload](../remix/payload.json) installs the same two files in a stock image.

## Closing an app window

Android 17 [reads the product file first](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayWindowSettingsProvider.java#424). With [identifier 1](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayWindowSettingsProvider.java#293), it looks up each physical display by `port:N`. The [parser](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/DisplayWindowSettingsXmlHelper.java#276) reads both policies from the same entry.

On ports 1 to 15, [`removeContentMode="2"`](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/java/android/view/WindowManager.java#652) tells [TaskDisplayArea](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/core/java/com/android/server/wm/TaskDisplayArea.java#1790) to remove tasks when the display disappears. This keeps them off the primary display and prevents an old task from returning when the port is reused. Android can keep the process alive for a warm start. The display file has no setting for how long it retains foreground priority.

To check this default, use fresh userdata so a saved override cannot mask it. Close a window with an editor open. Check that its task disappears from `adb shell dumpsys activity activities`, that Android System stays on port 0 and that reconnecting the port without launching an app leaves it empty. Then check typing in the next app on that port.

## How Android comes to pick it

An image has no setting that names the input method. On first boot the input method manager turns on every preinstalled input method that is marked as default and has a keyboard subtype for the system language, or failing that for English. It then selects one of them. AOSP's keyboard, LatinIME, qualifies, so both would be on and either could win.

`emulatte-keyboard.xml` holds a `component-override` that disables `com.android.inputmethod.latin.LatinIME`. The package manager applies it whenever it scans a system package. The input method manager then finds one input method, Emulatte Keyboard, whose [metadata](../../GuestService/res/xml/text_input_method.xml) marks it as default with an `en_US` keyboard subtype. Android turns it on and selects it.

The rest of the LatinIME package stays installed. Its spell checker does not run while Emulatte Keyboard has input, because the metadata sets `suppressesSpellChecker`. The Mac may type any language and Android would check all of it as English.

The subtype also asks for the US QWERTY layout on the engine's raw keyboard. That is the layout [KeyMap.swift](../../../Runtime/Input/KeyMap.swift) assumes for keys that do not go through the input method.

## Why the input method has to follow the display

The guest service tells each Mac window about the editor on its own display. An input method learns which display that is in only one way: Android puts the input method itself there.

Android does that where the display's IME policy is `DISPLAY_IME_POLICY_LOCAL`. The default for a display other than the first is to keep the input method on the first one, which Android calls the fallback display. Every editor would then look as if it were on display 0.

The caret depends on it as well. An editor answers the input method's request for caret updates only when both are on the same display, so without the local policy the Mac's candidate windows could not follow the caret in an app window.

`display_settings.xml` sets the local policy for ports 1 to 15. `identifier="1"` names displays by physical port, which is the engine's scanout index and the same number the [touchscreen map](../input/README.md) uses. `imePolicy="0"` is the local policy. Port 0 is the default display, which always has it.

Android 17 already uses the local policy for an external display that it runs in desktop mode, depending on release flags. This file takes the flags out of it.

The window manager reads `/product/etc/display_settings.xml` and looks at `/vendor/etc/display_settings.xml` only if the first is missing. Among the pinned Cuttlefish products only the automotive one installs such a file, on `vendor`.

## What to expect

- When input moves to an editor on another display, Android unbinds the input method and binds it again there. The service is created anew each time. Keys typed in that moment travel as raw keys.
- The input method service is not direct boot aware. Until user 0 unlocks after a boot, Android has no input method and the raw keyboard does the typing. That includes a screen lock password.
- A setting that Android saves for a display in `/data/system/display_settings.xml` overrides this file for that display.
- Someone can still install another input method and select it in Android's settings. The Mac then goes back to raw keys.

## Sources

`frameworks/base` at `android-17.0.0_r2`.

- `InputMethodInfoUtils.getDefaultEnabledImes` and `InputMethodManagerService.resetDefaultImeLocked` choose the default.
- `SystemConfig.readComponentOverrides` and `ScanPackageUtils.configurePackageComponents` apply the override.
- `InputMethodManagerService.computeImeDisplayIdForTarget` and `startInputUncheckedLocked` choose the input method's display and bind again when it changes.
- `DisplayWindowSettings.getImePolicyLocked`, `DisplayWindowSettingsProvider.getVendorSettingsFile` and `DisplayWindowSettingsXmlHelper` read the policy.
- `AbstractInputMethodService` is a `WindowProviderService`, which is why its context reports the display.
- `RemoteInputConnectionImpl.requestCursorUpdatesInternal` refuses caret updates across displays.

Check them again when the AOSP tag changes. A file that no longer applies gives no error. Typing just falls back to raw keys.

## Check a booted image

Run these on a development build. The first two should name `org.local.emulatte.guest/.TextInputService` and nothing else.

```sh
adb shell settings get secure default_input_method
adb shell ime list -s
```

Open an app in its own window, click a text field and look at where the input method is bound. Both lines should show that app's display ID, not 0.

```sh
adb shell dumpsys input_method | grep -E 'mCurImeId|mCurDisplayId|mSelectedDisplayId'
```

Android drops a saved choice whose input method it can no longer find, so an instance that booted before these files were added should switch by itself. If the first check still names another input method, select this one by hand.

```sh
adb shell ime enable org.local.emulatte.guest/.TextInputService
adb shell ime set org.local.emulatte.guest/.TextInputService
```
